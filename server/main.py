"""Web backend — wires the web/ frontend to the senior-main VGGT pipeline.

Serves the static site from web/, accepts image uploads at POST /api/jobs,
runs the pipeline in a background thread, and streams stage-by-stage
progress over SSE at GET /api/jobs/{job_id}/events.

Run from the project root:
    python -m uvicorn server.main:app --port 8000
"""
import asyncio
import json
import os
import shutil
import sys
import threading
import uuid
from dataclasses import dataclass, field
from pathlib import Path
from typing import List, Optional

from fastapi import FastAPI, File, Form, HTTPException, UploadFile
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, JSONResponse, StreamingResponse
from fastapi.staticfiles import StaticFiles

# The pipeline logs box-drawing / arrow characters (its prints are meant for a
# UTF-8 terminal). Windows' default console codepage can't encode those and
# raises UnicodeEncodeError mid-run, which then masks the real error. Force
# UTF-8 on stdout/stderr before any pipeline code runs.
for _stream in (sys.stdout, sys.stderr):
    if hasattr(_stream, "reconfigure"):
        _stream.reconfigure(encoding="utf-8", errors="replace")

_PROJECT_ROOT = Path(__file__).resolve().parent.parent
_SENIOR_DIR = _PROJECT_ROOT / "senior-main"
_WEB_DIR = _PROJECT_ROOT / "web"
_JOBS_ROOT = Path(__file__).resolve().parent / "jobs"

sys.path.insert(0, str(_SENIOR_DIR))

from pipeline.api import run_pipeline  # noqa: E402
from pipeline.config import IMAGE_EXTENSIONS  # noqa: E402

app = FastAPI(title="VGGT Reconstruction API")
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_methods=["*"],
    allow_headers=["*"],
)


@dataclass
class Job:
    id: str
    input_dir: Path
    output_dir: Path
    status: str = "queued"  # queued | running | done | error
    events: list = field(default_factory=list)
    result: Optional[dict] = None
    error: Optional[str] = None


JOBS: dict[str, Job] = {}


def _get_job(job_id: str) -> Job:
    job = JOBS.get(job_id)
    if job is None:
        raise HTTPException(404, "Job not found")
    return job


def _run_job(job_id: str, params: dict):
    job = JOBS[job_id]
    job.status = "running"

    def on_stage(stage_id, name, status, extra):
        job.events.append({"type": "stage", "stage_id": stage_id, "name": name,
                           "status": status, **extra})

    try:
        result = run_pipeline(
            str(job.input_dir), str(job.output_dir),
            conf_thres=params["conf_thres"],
            ref_size_cm=params["ref_size"],
            num_objects=params["num_objects"],
            on_stage=on_stage,
        )
        job.result = result
        job.status = "done"
        job.events.append({"type": "done", "result": result})
    except Exception as e:  # noqa: BLE001 - report any pipeline failure to the client
        job.error = str(e)
        job.status = "error"
        job.events.append({"type": "error", "message": str(e)})


@app.post("/api/jobs")
async def create_job(
    files: List[UploadFile] = File(...),
    ref_size: float = Form(14.0),
    conf_thres: float = Form(45.0),
    num_objects: int = Form(2),
):
    if not files:
        raise HTTPException(400, "No files uploaded")

    job_id = uuid.uuid4().hex[:12]
    job_dir = _JOBS_ROOT / job_id
    input_dir = job_dir / "input"
    output_dir = job_dir / "output"
    input_dir.mkdir(parents=True, exist_ok=True)
    output_dir.mkdir(parents=True, exist_ok=True)

    saved = 0
    for f in files:
        name = os.path.basename(f.filename or "")
        ext = os.path.splitext(name)[1].lower()
        if not name or ext not in IMAGE_EXTENSIONS:
            continue
        dest = input_dir / name
        with dest.open("wb") as out:
            shutil.copyfileobj(f.file, out)
        saved += 1

    if saved == 0:
        shutil.rmtree(job_dir, ignore_errors=True)
        raise HTTPException(400, "No valid image files (jpg/png/bmp/tiff/webp/heic)")

    job = Job(id=job_id, input_dir=input_dir, output_dir=output_dir)
    JOBS[job_id] = job

    params = {"ref_size": ref_size, "conf_thres": conf_thres, "num_objects": num_objects}
    threading.Thread(target=_run_job, args=(job_id, params), daemon=True).start()

    return {"job_id": job_id}


@app.get("/api/jobs/{job_id}/events")
async def job_events(job_id: str):
    job = _get_job(job_id)

    async def stream():
        sent = 0
        while True:
            pending = job.events[sent:]
            for ev in pending:
                yield f"data: {json.dumps(ev)}\n\n"
            sent += len(pending)
            if job.status in ("done", "error"):
                break
            await asyncio.sleep(0.3)

    return StreamingResponse(stream(), media_type="text/event-stream",
                             headers={"Cache-Control": "no-cache"})


@app.get("/api/jobs/{job_id}/result")
def job_result(job_id: str):
    job = _get_job(job_id)
    if job.status == "error":
        return JSONResponse(status_code=500, content={"status": "error", "message": job.error})
    if job.status != "done":
        return JSONResponse(status_code=202, content={"status": job.status})
    return JSONResponse(content={"status": "done", **job.result})


@app.get("/api/jobs/{job_id}/files/{file_path:path}")
def job_file(job_id: str, file_path: str):
    job = _get_job(job_id)
    target = (job.output_dir / file_path).resolve()
    if not str(target).startswith(str(job.output_dir.resolve())):
        raise HTTPException(400, "Invalid path")
    if not target.is_file():
        raise HTTPException(404, "File not found")
    return FileResponse(target)


@app.get("/api/jobs/{job_id}/download")
def job_download(job_id: str):
    job = _get_job(job_id)
    if job.status != "done":
        raise HTTPException(409, "Job not finished")
    archive_base = job.output_dir.parent / "output"
    zip_path = job.output_dir.parent / "output.zip"
    if not zip_path.exists():
        shutil.make_archive(str(archive_base), "zip", str(job.output_dir))
    return FileResponse(zip_path, filename=f"reconstruction_{job_id}.zip",
                        media_type="application/zip")


# Static site last so the /api/* routes above take precedence.
app.mount("/", StaticFiles(directory=str(_WEB_DIR), html=True), name="web")

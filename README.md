# ICT 3D Reconstruction

Turn a handful of multi-view photos of an object into a watertight 3D mesh
with a real-world volume measurement, scaled off a 14×14×14 cm ArUco
reference cube. The pipeline is built on Meta's [VGGT](https://github.com/facebookresearch/vggt)
(Visual Geometry Grounded Transformer) model.

The repo has four parts:

| Directory | What it is |
|---|---|
| [`senior-main/`](senior-main/) | The pipeline itself — images → point cloud → cleaned objects → watertight meshes → real-world volumes. Also runnable standalone from the CLI. |
| [`server/`](server/) | FastAPI backend that wraps the pipeline, accepts image uploads, and streams stage-by-stage progress over SSE. |
| [`web/`](web/) | Static frontend (served by `server/`) — upload images, watch processing, view/download results. |
| [`db/`](db/) | PostgreSQL schema for persisting jobs/runs/measurements, plus a script to import the pipeline's historical `log.csv`. |

## How it fits together

```
web/ (browser UI)
  → POST /api/jobs, GET /api/jobs/{id}/events (SSE)
    → server/main.py (FastAPI)
      → senior-main/pipeline/api.py  → pipeline/orchestrator.py (Stages 1-7)
                                          ↓
                                     output/ (points.ply, meshes, volumes)

db/  — separate persistence layer for jobs/runs (see db/README.md);
       not yet wired into server/main.py, which currently keeps job
       state in memory and files under server/jobs/
```

## Quick start (web UI)

```bash
python -m venv .venv
.venv\Scripts\activate          # Windows
pip install -r senior-main/requirements.txt

python -m uvicorn server.main:app --port 8000
```

Open `http://localhost:8000`, upload a set of images, watch it run.

## Quick start (CLI only)

```bash
cd senior-main
python -m venv .venv
.venv\Scripts\activate
pip install -r requirements.txt

python run.py --image_folder ./inputs/baam/ --evaluate
```

See [`senior-main/README.md`](senior-main/README.md) for all CLI flags and
output layout, and [`senior-main/pipeline.md`](senior-main/pipeline.md) for
a detailed breakdown of each of the 7 pipeline stages.

## Database (optional)

`db/` holds a Postgres schema (`recon`) for tracking jobs, runs, per-object
measurements, and artifacts — and a script to backfill it from
`senior-main/log.csv`. It's not currently wired into `server/main.py`
(which keeps job state in memory). See [`db/README.md`](db/README.md).

## Requirements

- Python 3.10+ (CUDA GPU recommended; falls back to Apple MPS or CPU)
- PostgreSQL 13+ (only if using `db/`)
- All Python dependencies are in [`senior-main/requirements.txt`](senior-main/requirements.txt),
  including the FastAPI/uvicorn packages needed by `server/`.

## Notes

- `server/jobs/` stores per-job uploads and pipeline output; it's gitignored.
- Stage 6 (multi-view evaluation) is not implemented in the web backend —
  jobs run through it report the stage as skipped even though the CLI
  supports `--evaluate`.

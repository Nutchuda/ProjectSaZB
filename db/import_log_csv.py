#!/usr/bin/env python3
"""
Import senior-main/log.csv into the PostgreSQL schema.

Why bother? Two reasons:

  1. You already have ~100 real runs of history. Throwing that away and
     starting the database empty would be a waste — those rows are the
     evidence for your report.
  2. Loading real data is the honest test of a schema. If every historical
     row fits without a fight, the design matches the problem.

Each CSV row becomes:
    one jobs row      (parameters, reverse-engineered from the "command" column)
  + one runs row      (all the machine metrics, verbatim)
  + one or two run_objects rows (from obj_vol_cm3 / box_vol_cm3)

What the CSV does NOT contain: per-stage timings, output file lists, the
uploaded images. Those columns stay NULL for imported rows. New runs going
forward will fill them in.

Usage
-----
    pip install psycopg[binary]

    python import_log_csv.py \
        --csv  ../senior-main/log.csv \
        --dsn  "postgresql://postgres:postgres@localhost:5432/ict_recon"

    # See what it would do without writing anything:
    python import_log_csv.py --csv ../senior-main/log.csv --dsn ... --dry-run
"""

from __future__ import annotations

import argparse
import csv
import shlex
import sys
from datetime import datetime
from pathlib import Path

try:
    import psycopg
except ImportError:
    sys.exit("psycopg is not installed.  Run:  pip install 'psycopg[binary]'")


RECON_METHODS = {"poisson", "ball_pivot", "alpha_shape", "poisson_omp1"}


# ---------------------------------------------------------------------------
#  Helpers
# ---------------------------------------------------------------------------
def num(value: str | None):
    """CSV empty string -> None, otherwise float. The CSV uses '' for missing."""
    if value is None:
        return None
    value = value.strip()
    if value == "":
        return None
    try:
        return float(value)
    except ValueError:
        return None


def integer(value: str | None):
    f = num(value)
    return int(f) if f is not None else None


def parse_command(command: str) -> dict:
    """
    Reverse-engineer the pipeline parameters from the logged argv.

    log.csv stores the whole command line, e.g.
        run.py -i inputs/est_325 --no-segment-leg --obj-recon-method ball_pivot

    We walk it the same way pipeline/cli.py would, so imported jobs carry the
    same parameters a new job would. Anything we do not recognise is kept in
    extra_params rather than silently dropped.
    """
    p = {
        "conf_thres": 45.0,
        "pred_mode": "pointmap",
        "num_objects": 2,
        "seed": 42,
        "recon_method": "poisson",
        "box_recon_method": None,
        "obj_recon_method": None,
        "watertight_enabled": True,
        "fill_enabled": True,
        "segment_leg": True,
        "segment_height_axis": "z",
        "voxel_res": 150,
        "auto_res": True,
        "mask_black_bg": False,
        "mask_white_bg": False,
        "skip_mesh": False,
        "max_frames": None,
        "input_dir": None,
        "output_dir": None,
    }
    unknown: list[str] = []

    try:
        tokens = shlex.split(command)
    except ValueError:
        tokens = command.split()

    i = 0
    while i < len(tokens):
        t = tokens[i]
        nxt = tokens[i + 1] if i + 1 < len(tokens) else None

        if t in ("-i", "--image_folder"):
            p["input_dir"] = nxt; i += 2; continue
        if t == "--output_dir":
            p["output_dir"] = nxt; i += 2; continue
        if t == "--conf_thres":
            p["conf_thres"] = float(nxt); i += 2; continue
        if t == "--prediction_mode":
            p["pred_mode"] = nxt; i += 2; continue
        if t == "--num_objects":
            p["num_objects"] = int(nxt); i += 2; continue
        if t == "--max_frames":
            p["max_frames"] = int(nxt); i += 2; continue
        if t == "--seed":
            p["seed"] = int(nxt); i += 2; continue
        if t == "--voxel-res":
            p["voxel_res"] = int(nxt); i += 2; continue
        if t == "--segment-height-axis":
            p["segment_height_axis"] = nxt; i += 2; continue
        if t == "--recon-method" and nxt in RECON_METHODS:
            p["recon_method"] = nxt; i += 2; continue
        if t == "--box-recon-method" and nxt in RECON_METHODS:
            p["box_recon_method"] = nxt; i += 2; continue
        if t == "--obj-recon-method" and nxt in RECON_METHODS:
            p["obj_recon_method"] = nxt; i += 2; continue

        # Boolean flags
        if t == "--no-watertight":
            p["watertight_enabled"] = False; i += 1; continue
        if t == "--no-fill":
            p["fill_enabled"] = False; i += 1; continue
        if t == "--no-segment-leg":
            p["segment_leg"] = False; i += 1; continue
        if t == "--no-auto-res":
            p["auto_res"] = False; i += 1; continue
        if t == "--mask_black_bg":
            p["mask_black_bg"] = True; i += 1; continue
        if t == "--mask_white_bg":
            p["mask_white_bg"] = True; i += 1; continue
        if t == "--skip_mesh":
            p["skip_mesh"] = True; i += 1; continue
        if t in ("--log", "--no-log", "-l") or t.endswith("run.py"):
            i += 1; continue

        unknown.append(t)
        i += 1

    p["_unknown"] = unknown
    return p


# ---------------------------------------------------------------------------
#  Import
# ---------------------------------------------------------------------------
INSERT_JOB = """
INSERT INTO recon.jobs (
    title, status, progress_pct, current_stage,
    input_dir, output_dir,
    ref_cube_size_cm, conf_thres, pred_mode, num_objects, max_frames, seed,
    mask_black_bg, mask_white_bg, skip_mesh,
    recon_method, box_recon_method, obj_recon_method,
    watertight_enabled, fill_enabled, segment_leg, segment_height_axis,
    voxel_res, auto_res, extra_params,
    attempt_count, created_at, started_at, finished_at
) VALUES (
    %(title)s, 'succeeded', 100, 7,
    %(input_dir)s, %(output_dir)s,
    %(ref_cube_size_cm)s, %(conf_thres)s, %(pred_mode)s, %(num_objects)s,
    %(max_frames)s, %(seed)s,
    %(mask_black_bg)s, %(mask_white_bg)s, %(skip_mesh)s,
    %(recon_method)s, %(box_recon_method)s, %(obj_recon_method)s,
    %(watertight_enabled)s, %(fill_enabled)s, %(segment_leg)s,
    %(segment_height_axis)s,
    %(voxel_res)s, %(auto_res)s, %(extra_params)s,
    1, %(created_at)s, %(created_at)s, %(finished_at)s
) RETURNING id;
"""

INSERT_RUN = """
INSERT INTO recon.runs (
    job_id, attempt, status, command, input_path, output_path,
    device, gpu_name, platform, cpu_count,
    cpu_load_pct, ram_used_gb, ram_peak_gb, vram_used_gb, vram_peak_gb,
    total_time_s, inference_time_s,
    notes, started_at, finished_at
) VALUES (
    %(job_id)s, 1, 'succeeded', %(command)s, %(input_path)s, %(output_path)s,
    %(device)s, %(gpu_name)s, %(platform)s, %(cpu_count)s,
    %(cpu_load_pct)s, %(ram_used_gb)s, %(ram_peak_gb)s,
    %(vram_used_gb)s, %(vram_peak_gb)s,
    %(total_time_s)s, %(inference_time_s)s,
    'imported from log.csv', %(started_at)s, %(finished_at)s
) RETURNING id;
"""

INSERT_OBJECT = """
INSERT INTO recon.run_objects (run_id, label, is_ref, real_vol_cm3, method)
VALUES (%(run_id)s, %(label)s, %(is_ref)s, %(real_vol_cm3)s, 'watertight');
"""


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--csv", required=True, type=Path, help="path to log.csv")
    ap.add_argument("--dsn", required=True, help="postgresql://user:pass@host:port/db")
    ap.add_argument("--ref-size-cm", type=float, default=14.0,
                    help="ArUco cube edge length used for these runs (default 14.0)")
    ap.add_argument("--dry-run", action="store_true",
                    help="parse and report, but write nothing")
    args = ap.parse_args()

    if not args.csv.exists():
        return f"CSV not found: {args.csv}"  # type: ignore[return-value]

    with args.csv.open(newline="", encoding="utf-8") as fh:
        rows = list(csv.DictReader(fh))

    print(f"Read {len(rows)} rows from {args.csv}")

    if args.dry_run:
        for r in rows[:5]:
            p = parse_command(r.get("command", ""))
            print(f"  {r['timestamp']}  input={p['input_dir']}  "
                  f"recon={p['recon_method']}/obj={p['obj_recon_method']}  "
                  f"obj_vol={r.get('obj_vol_cm3') or '-'}")
        unknown = {t for r in rows for t in parse_command(r.get('command', ''))['_unknown']}
        print(f"\nUnrecognised argv tokens across all rows: {sorted(unknown) or 'none'}")
        print("Dry run — nothing written.")
        return 0

    imported = skipped = 0

    with psycopg.connect(args.dsn) as conn:
        for r in rows:
            ts_raw = (r.get("timestamp") or "").strip()
            if not ts_raw:
                skipped += 1
                continue
            try:
                started = datetime.fromisoformat(ts_raw)
            except ValueError:
                skipped += 1
                continue

            command = (r.get("command") or "").strip()
            p = parse_command(command)
            total = num(r.get("total_time_s"))
            finished = started  # log.csv records the row AFTER the run completes

            # One transaction per row: a bad row cannot leave a half-imported job.
            with conn.transaction():
                with conn.cursor() as cur:
                    cur.execute(INSERT_JOB, {
                        "title": f"imported {p['input_dir'] or 'unknown'} @ {ts_raw}",
                        "input_dir": p["input_dir"],
                        "output_dir": p["output_dir"] or (r.get("output") or None),
                        "ref_cube_size_cm": args.ref_size_cm,
                        "conf_thres": p["conf_thres"],
                        "pred_mode": p["pred_mode"],
                        "num_objects": p["num_objects"],
                        "max_frames": p["max_frames"],
                        "seed": p["seed"],
                        "mask_black_bg": p["mask_black_bg"],
                        "mask_white_bg": p["mask_white_bg"],
                        "skip_mesh": p["skip_mesh"],
                        "recon_method": p["recon_method"],
                        "box_recon_method": p["box_recon_method"],
                        "obj_recon_method": p["obj_recon_method"],
                        "watertight_enabled": p["watertight_enabled"],
                        "fill_enabled": p["fill_enabled"],
                        "segment_leg": p["segment_leg"],
                        "segment_height_axis": p["segment_height_axis"],
                        "voxel_res": p["voxel_res"],
                        "auto_res": p["auto_res"],
                        "extra_params": psycopg.types.json.Jsonb(
                            {"argv": command, "unknown_tokens": p["_unknown"],
                             "source": "log.csv"}),
                        "created_at": started,
                        "finished_at": finished,
                    })
                    job_id = cur.fetchone()[0]

                    cur.execute(INSERT_RUN, {
                        "job_id": job_id,
                        "command": command,
                        "input_path": r.get("input") or None,
                        "output_path": r.get("output") or None,
                        "device": r.get("device") or None,
                        "gpu_name": r.get("gpu_name") or None,
                        "platform": r.get("platform") or None,
                        "cpu_count": integer(r.get("cpu_count")),
                        "cpu_load_pct": num(r.get("cpu_load_pct")),
                        "ram_used_gb": num(r.get("ram_used_gb")),
                        "ram_peak_gb": num(r.get("ram_peak_gb")),
                        "vram_used_gb": num(r.get("vram_used_gb")),
                        "vram_peak_gb": num(r.get("vram_peak_gb")),
                        "total_time_s": total,
                        "inference_time_s": num(r.get("inference_time_s")),
                        "started_at": started,
                        "finished_at": finished,
                    })
                    run_id = cur.fetchone()[0]

                    obj_vol = num(r.get("obj_vol_cm3"))
                    box_vol = num(r.get("box_vol_cm3"))
                    if obj_vol is not None:
                        cur.execute(INSERT_OBJECT, {
                            "run_id": run_id, "label": "obj",
                            "is_ref": False, "real_vol_cm3": obj_vol})
                    if box_vol is not None:
                        # "box" is the ArUco reference cube — see
                        # _is_ref_mesh() in pipeline/stages/volume.py
                        cur.execute(INSERT_OBJECT, {
                            "run_id": run_id, "label": "box",
                            "is_ref": True, "real_vol_cm3": box_vol})

            imported += 1

    print(f"Imported {imported} runs, skipped {skipped}.")
    print("Check it with:")
    print("  SELECT title, total_time_s, object_vol_cm3, ref_vol_cm3")
    print("  FROM recon.v_job_summary ORDER BY created_at DESC LIMIT 10;")
    return 0


if __name__ == "__main__":
    sys.exit(main())

# Database — ICT 3D Reconstruction

PostgreSQL backing store for the web front-end (`../web/`) that drives the
VGGT pipeline (`../senior-main/`).

Requires **PostgreSQL 13+**. Everything lives in a schema called `recon`.

## Files

| File | What it is |
|---|---|
| `schema.sql` | The complete schema. Run once against an empty database. |
| `sample_data.sql` | One realistic run, end to end, so there is something to look at. |
| `queries.sql` | Every query the API will need, grouped A–H by when it runs. |
| `import_log_csv.py` | Brings the 102 historical runs from `../senior-main/log.csv` into the tables. |
| `guide.html` | The long explanation — why each table exists, and what the data revealed. |

## Quick start (DataGrip)

```sql
CREATE DATABASE ict_recon;
```

Open `schema.sql`, **set the target database in the toolbar to `ict_recon`**,
then Execute script (not a single statement). Verify:

```sql
SELECT table_name FROM information_schema.tables
WHERE table_schema = 'recon' ORDER BY table_name;
```

You should see eight tables and two views:
`job_images`, `jobs`, `run_artifacts`, `run_logs`, `run_objects`, `run_stages`,
`runs`, `stage_catalog`, `v_job_summary`, `v_run_progress`.

Then run `sample_data.sql` to load one complete example run.
Remove it later with `DELETE FROM recon.jobs WHERE title LIKE 'SAMPLE %';`

## Import the existing history

```bash
pip install "psycopg[binary]"

python import_log_csv.py --csv ../senior-main/log.csv \
    --dsn "postgresql://postgres:postgres@localhost:5432/ict_recon" --dry-run

python import_log_csv.py --csv ../senior-main/log.csv \
    --dsn "postgresql://postgres:postgres@localhost:5432/ict_recon"
```

## The shape of it

```
jobs ──┬── job_images
       └── runs ──┬── run_stages
                  ├── run_logs
                  ├── run_objects ┄┄ run_artifacts
                  └── run_artifacts
stage_catalog (reference data, seeds run_stages)
```

- **jobs** — what the user asked for. Also the work queue: a worker claims the
  oldest `status = 'queued'` row using `FOR UPDATE SKIP LOCKED`, so no Redis or
  Celery is needed.
- **runs** — one execution attempt. Direct replacement for `log.csv`, plus the
  ArUco scale calibration (`ref_mesh_volume`, `scale_k`, `linear_scale_cm`).
- **run_objects** — the measurements. `is_ref = true` marks the ArUco cube;
  a partial unique index allows at most one per run.
- **run_artifacts** — pointers to output files on disk, never the bytes.
  `storage` + `storage_key` is the seam for moving to cloud storage later.

## Notes

- `owner_id` on `jobs` is reserved for future login. It is `NULL` today.
- Files stay on disk. `predictions.npz` alone is ~89 MB; the whole 102-run
  import is under 9 MB of database.
- `stage_catalog` marks stage 6 (Evaluation) as `implemented = false`:
  `pipeline/stages/evaluate.py` does not exist in the repo and `--evaluate`
  is not in `pipeline/cli.py`, even though the docs and the website show it.
- Do **not** sanity-check calibration using the reference cube's
  `real_vol_cm3` — it is always exactly `ref_cube_size_cm³` by construction.
  Check its bounding box sizes instead (query `G3`).

Full explanation in `guide.html`.

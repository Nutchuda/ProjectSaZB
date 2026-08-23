-- ============================================================================
--  ICT 3D Reconstruction — the queries your API will actually run
--  ------------------------------------------------------------------------
--  Every query the web backend needs, in the order the user experiences them.
--  $1, $2 ... are parameter placeholders (psycopg / asyncpg style).
--
--  Do NOT run this file top to bottom. It is a reference: copy the one you
--  need. To try them in DataGrip, replace $1 with a real value.
-- ============================================================================

SET search_path TO recon, public;


-- ============================================================================
--  A. INPUT SCREEN — the user clicks "Run Pipeline"
-- ============================================================================

-- A1. Create the job. Everything not passed falls back to the column default,
--     which is the same default as pipeline/cli.py.
INSERT INTO jobs (title, ref_cube_size_cm, conf_thres, recon_method, input_dir)
VALUES ($1, $2, $3, $4, $5)
RETURNING id, status, created_at;

-- A2. Register each uploaded photo (after writing the bytes to disk).
INSERT INTO job_images
    (job_id, position, original_filename, storage_key, bytes, mime_type, sha256)
VALUES ($1, $2, $3, $4, $5, $6, $7)
RETURNING id;


-- ============================================================================
--  B. THE WORKER — claiming and running a job
--  ------------------------------------------------------------------------
--  This is the heart of using PostgreSQL as the queue. FOR UPDATE SKIP LOCKED
--  means: lock the row I picked, and if another worker already locked it,
--  silently skip to the next one instead of waiting. That is what makes it
--  safe to run several workers at once with no Redis and no Celery.
-- ============================================================================

-- B1. Claim the oldest queued job. Returns 0 rows if the queue is empty.
UPDATE jobs
SET status           = 'running',
    started_at       = now(),
    worker_id        = $1,
    lease_expires_at = now() + interval '45 minutes',
    attempt_count    = attempt_count + 1,
    current_stage    = 1,
    progress_pct     = 0
WHERE id = (
    SELECT id FROM jobs
    WHERE status = 'queued'
    ORDER BY created_at, id   -- id breaks ties when two jobs share a timestamp
    FOR UPDATE SKIP LOCKED
    LIMIT 1
)
RETURNING *;

-- B2. Recover jobs from a worker that died mid-run (its lease expired).
--     Run this on a timer, e.g. once a minute.
UPDATE jobs
SET status = 'queued', worker_id = NULL, lease_expires_at = NULL
WHERE status = 'running'
  AND lease_expires_at < now()
  AND attempt_count < 3
RETURNING id;

-- B3. Long jobs must renew their lease, or B2 will steal them back.
UPDATE jobs
SET lease_expires_at = now() + interval '45 minutes'
WHERE id = $1 AND worker_id = $2;

-- B4. Fetch the job's parameters and image list, to build the CLI invocation.
SELECT j.*,
       (SELECT json_agg(i.* ORDER BY i.position)
          FROM job_images i WHERE i.job_id = j.id) AS images
FROM jobs j
WHERE j.id = $1;

-- B5. Open a run row for this attempt.
INSERT INTO runs (job_id, attempt, command, input_path, output_path,
                  device, gpu_name, platform, cpu_count, n_input_frames)
VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10)
RETURNING id;

-- B6. Create the seven stage rows from the catalog, all 'pending'.
INSERT INTO run_stages (run_id, stage_no, name, status)
SELECT $1, stage_no, name,
       CASE WHEN implemented THEN 'pending'::stage_status
            ELSE 'skipped'::stage_status END
FROM stage_catalog
ORDER BY stage_no;


-- ============================================================================
--  C. DURING THE RUN — progress updates
-- ============================================================================

-- C1. A stage starts.
UPDATE run_stages
SET status = 'running', started_at = now()
WHERE run_id = $1 AND stage_no = $2;

-- C2. A stage finishes. duration_s is computed from the timestamps so it can
--     never disagree with them.
UPDATE run_stages
SET status      = 'succeeded',
    finished_at = now(),
    duration_s  = EXTRACT(EPOCH FROM (now() - started_at)),
    message     = $3,
    metrics     = $4::jsonb
WHERE run_id = $1 AND stage_no = $2;

-- C3. Mirror progress onto the job so the Processing screen can poll ONE row.
--     Percentage = stages finished / stages that will actually run.
UPDATE jobs j
SET current_stage = $2,
    progress_pct  = sub.pct
FROM (
    SELECT round(
             100.0 * count(*) FILTER (WHERE status = 'succeeded')
             / NULLIF(count(*) FILTER (WHERE status <> 'skipped'), 0)
           , 2) AS pct
    FROM run_stages WHERE run_id = $1
) sub
WHERE j.id = (SELECT job_id FROM runs WHERE id = $1);

-- C4. Append a console line (only if you want the live terminal panel).
INSERT INTO run_logs (run_id, stage_no, level, message)
VALUES ($1, $2, $3, $4);

-- C5. Front-end polls for new log lines since the last id it saw.
SELECT id, stage_no, level, message, logged_at
FROM run_logs
WHERE run_id = $1 AND id > $2
ORDER BY id
LIMIT 500;


-- ============================================================================
--  D. RECORDING RESULTS
-- ============================================================================

-- D1. Stage 7 volume rows, straight from the volume.py DataFrame.
--     real_vol_l is NOT inserted — the database derives it from real_vol_cm3.
INSERT INTO run_objects
    (run_id, label, mesh_name, is_ref,
     size_x_cm, size_y_cm, size_z_cm,
     mesh_volume, real_vol_cm3, method, voxel_res,
     is_watertight, vertex_count, face_count)
VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14)
RETURNING id, real_vol_l;

-- D2. The scale calibration, once per run.
UPDATE runs
SET ref_mesh_volume  = $2,
    scale_k          = $3,
    linear_scale_cm  = $4,
    volume_voxel_res = $5
WHERE id = $1;

-- D3. Register an output file. Bytes stay on disk; this is only the pointer.
INSERT INTO run_artifacts
    (run_id, run_object_id, kind, storage, storage_key, filename, bytes, sha256)
VALUES ($1, $2, $3, 'local', $4, $5, $6, $7)
ON CONFLICT (run_id, storage_key) DO UPDATE
    SET bytes = EXCLUDED.bytes, sha256 = EXCLUDED.sha256
RETURNING id;

-- D4. Close the run out with its machine metrics (the old log.csv row).
UPDATE runs
SET status           = 'succeeded',
    finished_at      = now(),
    total_time_s     = $2,
    inference_time_s = $3,
    cpu_load_pct     = $4,
    ram_used_gb      = $5,
    ram_peak_gb      = $6,
    vram_used_gb     = $7,
    vram_peak_gb     = $8,
    point_count      = $9,
    face_count       = $10,
    is_watertight    = $11
WHERE id = $1;

-- D5. Close the job out.
UPDATE jobs
SET status = 'succeeded', finished_at = now(),
    progress_pct = 100, worker_id = NULL, lease_expires_at = NULL
WHERE id = $1;

-- D6. Or record a failure. Note both rows are updated — the job for the UI,
--     the run for the record. Wrap D6 in one transaction.
UPDATE runs SET status = 'failed', finished_at = now(), error_message = $2 WHERE id = $1;
UPDATE jobs SET status = 'failed', finished_at = now(),
                error_message = $2, error_stage = $3,
                worker_id = NULL, lease_expires_at = NULL
WHERE id = (SELECT job_id FROM runs WHERE id = $1);


-- ============================================================================
--  E. PROCESSING SCREEN — polling
-- ============================================================================

-- E1. One call, everything the screen needs.
SELECT * FROM v_run_progress
WHERE job_id = $1
ORDER BY stage_no;


-- ============================================================================
--  F. RESULT SCREEN
-- ============================================================================

-- F1. Summary cards + volume table + scale formula, in one row.
SELECT
    r.id                AS run_id,
    r.total_time_s,
    r.point_count,
    r.face_count,
    r.is_watertight,
    r.ref_mesh_volume,
    r.scale_k,
    r.linear_scale_cm,
    j.ref_cube_size_cm,
    (SELECT json_agg(o ORDER BY o.is_ref, o.label)
       FROM run_objects o WHERE o.run_id = r.id) AS objects
FROM runs r
JOIN jobs j ON j.id = r.job_id
WHERE r.job_id = $1
ORDER BY r.attempt DESC
LIMIT 1;

-- F2. The Output Files tree.
SELECT kind, filename, storage_key, bytes,
       pg_size_pretty(bytes) AS size_human,
       run_object_id
FROM run_artifacts
WHERE run_id = $1
ORDER BY kind, filename;

-- F3. Total download size, for the "Download All" button.
SELECT count(*) AS file_count,
       pg_size_pretty(sum(bytes)) AS total_size
FROM run_artifacts WHERE run_id = $1;


-- ============================================================================
--  G. HISTORY AND ANALYSIS
--  ------------------------------------------------------------------------
--  This is the payoff for having a database instead of a CSV: questions you
--  could not easily ask of log.csv.
-- ============================================================================

-- G1. Recent runs, newest first.
SELECT * FROM v_job_summary
ORDER BY created_at DESC
LIMIT 20;

-- G2. Which reconstruction method gives the most consistent volumes for the
--     same input folder? (The kind of table that goes in your report.)
SELECT j.recon_method,
       j.obj_recon_method,
       count(*)                          AS runs,
       round(avg(o.real_vol_cm3), 2)     AS mean_cm3,
       round(stddev(o.real_vol_cm3), 2)  AS stddev_cm3,
       round(avg(r.total_time_s), 1)     AS mean_seconds
FROM jobs j
JOIN runs r        ON r.job_id = j.id AND r.status = 'succeeded'
JOIN run_objects o ON o.run_id = r.id AND o.is_ref = false
WHERE r.input_path = $1
GROUP BY j.recon_method, j.obj_recon_method
ORDER BY stddev_cm3 NULLS LAST;

-- G3. Calibration sanity check.
--
--     CAREFUL: do NOT check the reference cube's real_vol_cm3 against
--     ref_cube_size_cm^3. That comparison always passes, by construction —
--     volume.py computes k = real_ref_vol / ref_mesh_vol and then multiplies
--     the reference back by k, so the answer is 14^3 = 2744 whatever the mesh
--     looked like. (Confirmed: all 17 volume-bearing rows in log.csv read
--     exactly 2744.0000.) It measures nothing.
--
--     What IS informative is the cube's bounding box. A well-reconstructed
--     14 cm cube should be ~14 cm on every axis. If it comes out 14 x 14 x 9,
--     the volume still "matches" but the reconstruction is clearly wrong, and
--     so is every measurement scaled from it.
SELECT r.id,
       r.started_at,
       j.ref_cube_size_cm         AS expected_cm,
       ref.size_x_cm, ref.size_y_cm, ref.size_z_cm,
       round(greatest(
           abs(ref.size_x_cm - j.ref_cube_size_cm),
           abs(ref.size_y_cm - j.ref_cube_size_cm),
           abs(ref.size_z_cm - j.ref_cube_size_cm)
       ), 3)                      AS worst_axis_error_cm
FROM runs r
JOIN jobs j          ON j.id = r.job_id
JOIN run_objects ref ON ref.run_id = r.id AND ref.is_ref
WHERE ref.size_x_cm IS NOT NULL
ORDER BY worst_axis_error_cm DESC
LIMIT 20;

-- G3b. Outlier detector: the same command, the same input, wildly different
--      answers. This is how you catch a run that silently went wrong.
SELECT r.input_path, r.command,
       count(*)                        AS runs,
       round(min(o.real_vol_cm3), 2)   AS min_cm3,
       round(max(o.real_vol_cm3), 2)   AS max_cm3,
       round(max(o.real_vol_cm3) / NULLIF(min(o.real_vol_cm3), 0), 1) AS spread_x
FROM runs r
JOIN run_objects o ON o.run_id = r.id AND o.is_ref = false
GROUP BY r.input_path, r.command
HAVING count(*) > 1
ORDER BY spread_x DESC NULLS LAST;

-- G4. Where does the time actually go? Average duration per stage.
SELECT s.stage_no, s.name,
       count(*)                       AS samples,
       round(avg(s.duration_s), 2)    AS avg_seconds,
       round(max(s.duration_s), 2)    AS worst_seconds
FROM run_stages s
WHERE s.status = 'succeeded'
GROUP BY s.stage_no, s.name
ORDER BY s.stage_no;

-- G5. Failure breakdown — which stage breaks most often?
SELECT error_stage, count(*) AS failures
FROM jobs
WHERE status = 'failed'
GROUP BY error_stage
ORDER BY failures DESC;

-- G6. Disk usage per run, to decide what to clean up.
SELECT r.id, r.started_at,
       pg_size_pretty(sum(a.bytes)) AS on_disk
FROM runs r
JOIN run_artifacts a ON a.run_id = r.id
GROUP BY r.id, r.started_at
ORDER BY sum(a.bytes) DESC
LIMIT 20;


-- ============================================================================
--  H. HOUSEKEEPING
-- ============================================================================

-- H1. Delete a job and EVERYTHING under it. ON DELETE CASCADE means the runs,
--     stages, logs, objects and artifact rows all go with it in one statement.
--     The files on disk are NOT deleted — do that in application code, using
--     H2 to find them first.
DELETE FROM jobs WHERE id = $1;

-- H2. List the files belonging to a job, so you can unlink them from disk
--     before deleting the rows.
SELECT a.storage, a.storage_key
FROM run_artifacts a
JOIN runs r ON r.id = a.run_id
WHERE r.job_id = $1
UNION ALL
SELECT i.storage, i.storage_key FROM job_images i WHERE i.job_id = $1;

-- H3. Trim old console logs but keep the results.
DELETE FROM run_logs
WHERE run_id IN (SELECT id FROM runs WHERE finished_at < now() - interval '30 days');

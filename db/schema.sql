-- ============================================================================
--  ICT 3D Reconstruction — PostgreSQL schema
--  ------------------------------------------------------------------------
--  Backing store for the web front-end (web/) that drives the VGGT pipeline
--  (senior-main/).
--
--  Requires PostgreSQL 13 or newer (gen_random_uuid() is built in from 13).
--  Run this whole file once against an empty database.
--
--  Reading order (each table is explained in db/GUIDE.md):
--      jobs          -> what the user asked for          ("Run Pipeline" click)
--      job_images    -> the photos they uploaded
--      runs          -> one execution attempt + machine metrics
--      run_stages    -> per-stage progress (the 7 cards)
--      run_logs      -> terminal output lines
--      run_objects   -> the volume measurements
--      run_artifacts -> the output files on disk
-- ============================================================================


-- ============================================================================
--  0. SCHEMA
-- ============================================================================
-- Everything lives in its own schema rather than "public" so the database can
-- later hold other things (auth tables, analytics) without name collisions.
CREATE SCHEMA IF NOT EXISTS recon;
SET search_path TO recon, public;


-- ============================================================================
--  1. ENUM TYPES
--  ------------------------------------------------------------------------
--  An ENUM is a column type that only accepts a fixed list of words. If the
--  API ever tries to write status = 'finshed' (typo), PostgreSQL rejects the
--  row instead of silently storing garbage. This is the cheapest data-quality
--  guarantee you can buy.
--
--  Trade-off: adding a value later needs ALTER TYPE ... ADD VALUE. That is
--  fine for lists that rarely change (statuses, methods). For lists that
--  change often, a TEXT column with a CHECK constraint is easier.
-- ============================================================================

-- Lifecycle of a job / run.
CREATE TYPE job_status AS ENUM (
    'queued',      -- accepted, waiting for a worker
    'running',     -- a worker has claimed it
    'succeeded',   -- finished, all stages OK
    'failed',      -- crashed or a stage errored
    'cancelled'    -- user or admin stopped it
);

-- Lifecycle of one stage inside a run.
CREATE TYPE stage_status AS ENUM (
    'pending',
    'running',
    'succeeded',
    'failed',
    'skipped'      -- e.g. watertight skipped via --no-watertight
);

-- Mirrors --prediction_mode in pipeline/cli.py
CREATE TYPE prediction_mode AS ENUM ('pointmap', 'depth');

-- Mirrors --recon-method / --box-recon-method / --obj-recon-method
CREATE TYPE recon_method AS ENUM (
    'poisson',
    'ball_pivot',
    'alpha_shape',
    'poisson_omp1'
);

-- How Stage 7 actually computed a volume (priority order in volume.py).
CREATE TYPE volume_method AS ENUM (
    'watertight',       -- exact signed volume, best
    'warp_floodfill',   -- GPU voxelisation
    'trimesh_voxel',    -- CPU voxelisation
    'convex_hull'       -- last resort, overestimates concave shapes
);

-- Where a file physically lives. Today everything is 'local'. When you move
-- to the cloud you insert new rows with 's3' and the old rows keep working —
-- no migration, no rewritten paths.
CREATE TYPE storage_backend AS ENUM ('local', 's3', 'gcs', 'azure');

-- What an output file IS, independent of its filename. Filenames in the
-- pipeline have changed before (object_0.ply vs obj.ply); this enum is the
-- stable thing the front-end switches on.
CREATE TYPE artifact_kind AS ENUM (
    'points_ply',           -- output/points.ply                (Stage 2)
    'predictions_npz',      -- output/predictions.npz           (Stage 1)
    'clean_object_ply',     -- output/clean_objects/obj.ply, box.ply
    'segmented_ply',        -- output/segmented/segmented_obj.ply
    'mesh_recon_ply',       -- output/mesh/object_N_recon.ply   (Stage 4)
    'mesh_recon_stl',
    'mesh_watertight_ply',  -- output/mesh/object_N.ply         (Stage 5)
    'mesh_watertight_stl',
    'scene_recon_ply',
    'scene_recon_stl',
    'scene_ply',
    'scene_stl',
    'scene_colour_ply',
    'scene_colour_stl',
    'screenshot',           -- output/evaluation/**
    'stdout_log',           -- captured console output of the run
    'other'
);

-- Severity of a captured log line.
CREATE TYPE log_level AS ENUM ('debug', 'info', 'warning', 'error');


-- ============================================================================
--  2. HELPER: automatic updated_at
--  ------------------------------------------------------------------------
--  A trigger function so you never have to remember to set updated_at in
--  application code. Attached to jobs below.
-- ============================================================================
CREATE OR REPLACE FUNCTION set_updated_at()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    NEW.updated_at := now();
    RETURN NEW;
END;
$$;


-- ============================================================================
--  3. jobs
--  ------------------------------------------------------------------------
--  ONE ROW PER "Run Pipeline" CLICK.
--
--  This is the table the Processing screen polls, and it doubles as the work
--  queue: a worker picks the oldest row with status='queued'. That means no
--  Redis, no Celery, no extra moving parts — see db/queries.sql for the
--  claim query.
--
--  Every CLI flag from pipeline/cli.py gets a real column. Why not just one
--  JSON blob? Because you will want to ask "show me every run where
--  recon_method = 'ball_pivot'", and real columns make that a fast, typed,
--  index-able query. extra_params is the escape hatch for flags added later.
-- ============================================================================
CREATE TABLE jobs (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),

    -- Reserved for when you add login. NULL today = "anonymous / single user".
    -- Adding the FK later is one ALTER TABLE; adding the column later would
    -- mean touching every query. Costs nothing to have it now.
    owner_id            uuid,

    -- Human-friendly label shown in the run history, e.g. "left leg, take 3".
    title               text,

    status              job_status  NOT NULL DEFAULT 'queued',

    -- Which of the 7 stages is running right now (NULL before it starts).
    current_stage       smallint    CHECK (current_stage BETWEEN 1 AND 7),
    -- 0.00 - 100.00, drives the big progress bar.
    progress_pct        numeric(5,2) NOT NULL DEFAULT 0
                        CHECK (progress_pct >= 0 AND progress_pct <= 100),

    error_message       text,
    error_stage         smallint    CHECK (error_stage BETWEEN 1 AND 7),

    -- ---- Where the files for this job live -------------------------------
    input_dir           text,    -- folder the uploaded images were written to
    output_dir          text,    -- folder the pipeline wrote results to

    -- ---- Pipeline parameters (mirror of pipeline/cli.py) -----------------
    ref_cube_size_cm    numeric(6,2)     NOT NULL DEFAULT 14.0
                        CHECK (ref_cube_size_cm > 0),
    conf_thres          numeric(5,2)     NOT NULL DEFAULT 45.0
                        CHECK (conf_thres >= 0 AND conf_thres <= 100),
    pred_mode           prediction_mode  NOT NULL DEFAULT 'pointmap',
    num_objects         smallint         NOT NULL DEFAULT 2
                        CHECK (num_objects > 0),
    max_frames          smallint         CHECK (max_frames IS NULL OR max_frames > 0),
    seed                integer          NOT NULL DEFAULT 42,

    mask_black_bg       boolean          NOT NULL DEFAULT false,
    mask_white_bg       boolean          NOT NULL DEFAULT false,
    skip_mesh           boolean          NOT NULL DEFAULT false,

    recon_method        recon_method     NOT NULL DEFAULT 'poisson',
    box_recon_method    recon_method,    -- NULL = use recon_method
    obj_recon_method    recon_method,    -- NULL = use recon_method

    watertight_enabled  boolean          NOT NULL DEFAULT true,
    fill_enabled        boolean          NOT NULL DEFAULT true,
    segment_leg         boolean          NOT NULL DEFAULT true,
    segment_height_axis char(1)          NOT NULL DEFAULT 'z'
                        CHECK (segment_height_axis IN ('x','y','z')),

    voxel_res           integer          NOT NULL DEFAULT 150 CHECK (voxel_res > 0),
    auto_res            boolean          NOT NULL DEFAULT true,

    -- Anything the CLI grows later, plus the exact argv for reproducibility.
    extra_params        jsonb            NOT NULL DEFAULT '{}'::jsonb,

    -- ---- Queue bookkeeping ----------------------------------------------
    attempt_count       smallint         NOT NULL DEFAULT 0,
    -- Which worker process holds this job, and until when. If a worker dies,
    -- the lease expires and another worker can safely pick the job back up.
    worker_id           text,
    lease_expires_at    timestamptz,

    -- ---- Timestamps ------------------------------------------------------
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now(),
    started_at          timestamptz,
    finished_at         timestamptz,

    -- A finished job must have a finish time, and it can't finish before it
    -- started. Constraints like this catch API bugs at 3am.
    CONSTRAINT jobs_finished_consistent CHECK (
        (status IN ('succeeded','failed','cancelled') AND finished_at IS NOT NULL)
        OR (status IN ('queued','running'))
    ),
    CONSTRAINT jobs_time_order CHECK (
        finished_at IS NULL OR started_at IS NULL OR finished_at >= started_at
    )
);

COMMENT ON TABLE  jobs IS 'One row per pipeline request from the web UI; also acts as the work queue.';
COMMENT ON COLUMN jobs.owner_id IS 'Reserved for future authentication. NULL = anonymous.';
COMMENT ON COLUMN jobs.extra_params IS 'Future CLI flags and the raw argv, so a run stays reproducible.';
COMMENT ON COLUMN jobs.lease_expires_at IS 'Crash safety: an expired lease lets another worker re-claim the job.';

CREATE TRIGGER jobs_set_updated_at
    BEFORE UPDATE ON jobs
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- The queue lookup: "oldest queued job". A partial index (WHERE status=...)
-- only indexes the handful of pending rows, so it stays tiny and fast even
-- after 100,000 finished jobs.
CREATE INDEX jobs_queue_idx        ON jobs (created_at) WHERE status = 'queued';
CREATE INDEX jobs_status_idx       ON jobs (status, created_at DESC);
CREATE INDEX jobs_owner_idx        ON jobs (owner_id, created_at DESC);
CREATE INDEX jobs_stale_lease_idx  ON jobs (lease_expires_at) WHERE status = 'running';


-- ============================================================================
--  4. job_images
--  ------------------------------------------------------------------------
--  The multi-view photographs the user dropped on the Input screen.
--  The image bytes go on disk; only the pointer and metadata go here.
-- ============================================================================
CREATE TABLE job_images (
    id                  bigserial PRIMARY KEY,
    job_id              uuid NOT NULL
                        REFERENCES jobs(id) ON DELETE CASCADE,

    -- Display order in the preview grid; also the order fed to the model.
    position            smallint NOT NULL CHECK (position >= 0),

    original_filename   text NOT NULL,

    storage             storage_backend NOT NULL DEFAULT 'local',
    -- Path RELATIVE to the storage root (configured in the app, not here).
    -- Keeping it relative is what makes the local -> cloud move painless.
    storage_key         text NOT NULL,

    bytes               bigint  CHECK (bytes IS NULL OR bytes >= 0),
    mime_type           text,
    width_px            integer,
    height_px           integer,
    -- Lets you detect duplicate uploads and verify a file wasn't corrupted.
    sha256              char(64),

    created_at          timestamptz NOT NULL DEFAULT now(),

    UNIQUE (job_id, position)
);

COMMENT ON TABLE  job_images IS 'Input photographs for a job. Bytes live on disk; this row is the pointer.';
COMMENT ON COLUMN job_images.storage_key IS 'Path relative to the configured storage root, never an absolute path.';

CREATE INDEX job_images_job_idx ON job_images (job_id, position);


-- ============================================================================
--  5. runs
--  ------------------------------------------------------------------------
--  ONE ROW PER EXECUTION ATTEMPT.
--
--  Why is this separate from jobs? Because a job can be retried. Job = "what
--  the user wanted". Run = "the time we actually tried it". If attempt 1
--  crashes on a CUDA OOM and attempt 2 succeeds, you keep both records and
--  can see what changed.
--
--  This table is the direct replacement for senior-main/log.csv — the columns
--  match LOG_COLUMNS in pipeline/utils/runlog.py, plus the scale calibration.
-- ============================================================================
CREATE TABLE runs (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    job_id              uuid NOT NULL
                        REFERENCES jobs(id) ON DELETE CASCADE,

    attempt             smallint NOT NULL DEFAULT 1 CHECK (attempt >= 1),
    status              job_status NOT NULL DEFAULT 'running',

    -- ---- Exactly what was executed --------------------------------------
    command             text,    -- log.csv "command": the full argv
    input_path          text,    -- log.csv "input"
    output_path         text,    -- log.csv "output"
    pipeline_version    text,    -- git commit / tag of senior-main
    n_input_frames      smallint,

    -- ---- Machine it ran on (log.csv) ------------------------------------
    device              text,    -- 'cuda', 'cuda:0', 'mps', 'cpu'
    gpu_name            text,    -- 'NVIDIA GeForce RTX 5070'
    platform            text,    -- 'Linux-7.0.0-15-generic-x86_64-...'
    cpu_count           smallint,

    -- ---- Resource usage (log.csv) ---------------------------------------
    cpu_load_pct        numeric(6,1),
    ram_used_gb         numeric(8,3),
    ram_peak_gb         numeric(8,3),
    vram_used_gb        numeric(8,3),
    vram_peak_gb        numeric(8,3),

    -- ---- Timing (log.csv) ------------------------------------------------
    total_time_s        numeric(10,3) CHECK (total_time_s IS NULL OR total_time_s >= 0),
    inference_time_s    numeric(10,3) CHECK (inference_time_s IS NULL OR inference_time_s >= 0),

    -- ---- Headline numbers for the Result summary cards -------------------
    point_count         integer,   -- points retained after Stage 2
    face_count          integer,   -- faces in the target object mesh
    is_watertight       boolean,   -- did Stage 5 close the target mesh?

    -- ---- ArUco scale calibration (Stage 7) -------------------------------
    -- ref_mesh_volume is the reference cube measured in the model's own
    -- arbitrary units. scale_k converts mesh-units^3 -> cm^3.
    -- linear_scale_cm = scale_k^(1/3), i.e. cm per mesh-unit.
    ref_mesh_volume     double precision,
    scale_k             double precision,
    linear_scale_cm     double precision,
    volume_voxel_res    integer,   -- resolution auto-tuning settled on

    error_message       text,
    notes               text,

    started_at          timestamptz NOT NULL DEFAULT now(),
    finished_at         timestamptz,

    -- You cannot record attempt 2 of a job twice.
    UNIQUE (job_id, attempt),
    CONSTRAINT runs_time_order CHECK (
        finished_at IS NULL OR finished_at >= started_at
    )
);

COMMENT ON TABLE  runs IS 'One execution attempt of a job. Replaces senior-main/log.csv.';
COMMENT ON COLUMN runs.scale_k IS 'cm^3 per mesh-unit^3: real_ref_volume / ref_mesh_volume.';
COMMENT ON COLUMN runs.linear_scale_cm IS 'cm per mesh-unit: cube root of scale_k.';

CREATE INDEX runs_job_idx     ON runs (job_id, attempt);
CREATE INDEX runs_started_idx ON runs (started_at DESC);
CREATE INDEX runs_device_idx  ON runs (device);


-- ============================================================================
--  6. run_stages
--  ------------------------------------------------------------------------
--  ONE ROW PER STAGE PER RUN — this is what turns the seven animated cards on
--  the Processing screen into something truthful. Right now app.js fakes them
--  with setTimeout; with this table the front-end just polls and renders.
--
--  metrics is JSONB because every stage reports different numbers (Stage 2
--  reports points kept, Stage 4 reports Poisson depth). Forcing them into
--  shared columns would leave most of them NULL.
-- ============================================================================
CREATE TABLE run_stages (
    id                  bigserial PRIMARY KEY,
    run_id              uuid NOT NULL
                        REFERENCES runs(id) ON DELETE CASCADE,

    stage_no            smallint NOT NULL CHECK (stage_no BETWEEN 1 AND 7),
    name                text NOT NULL,   -- 'Model Inference', 'PLY Export', ...
    status              stage_status NOT NULL DEFAULT 'pending',

    started_at          timestamptz,
    finished_at         timestamptz,
    duration_s          numeric(10,3) CHECK (duration_s IS NULL OR duration_s >= 0),

    message             text,            -- short human summary or error
    metrics             jsonb NOT NULL DEFAULT '{}'::jsonb,

    UNIQUE (run_id, stage_no)
);

COMMENT ON TABLE  run_stages IS 'Per-stage progress; drives the seven stage cards on the Processing screen.';
COMMENT ON COLUMN run_stages.metrics IS 'Free-form per-stage numbers, e.g. {"points_in":134400,"points_out":84231}.';

CREATE INDEX run_stages_run_idx ON run_stages (run_id, stage_no);


-- ============================================================================
--  7. run_logs
--  ------------------------------------------------------------------------
--  Captured console output, one row per line. This is what would feed a live
--  terminal panel on the Processing screen. (app.js still has the code for
--  one — it queries #terminal-body, which no longer exists in index.html.)
--
--  Note: this table grows fastest of all. If it ever gets heavy, drop the
--  rows and keep only the 'stdout_log' artifact file instead.
-- ============================================================================
CREATE TABLE run_logs (
    id                  bigserial PRIMARY KEY,
    run_id              uuid NOT NULL
                        REFERENCES runs(id) ON DELETE CASCADE,

    stage_no            smallint CHECK (stage_no BETWEEN 1 AND 7),
    level               log_level NOT NULL DEFAULT 'info',
    message             text NOT NULL,
    logged_at           timestamptz NOT NULL DEFAULT now()
);

COMMENT ON TABLE run_logs IS 'Console output line by line, for a live terminal view. Optional but cheap.';

-- The front-end asks "give me everything after line N" while polling.
CREATE INDEX run_logs_run_idx ON run_logs (run_id, id);


-- ============================================================================
--  8. run_objects
--  ------------------------------------------------------------------------
--  THE ACTUAL ANSWER. One row per reconstructed object, holding the numbers
--  the Volume Measurements table on the Result screen displays.
--
--  Columns mirror the DataFrame produced by pipeline/stages/volume.py:
--      name, size_x_cm, size_y_cm, size_z_cm, real_vol_cm3, real_vol_L, method
--  plus is_ref, which volume.py derives from the filename containing "box".
--  Storing it as a real boolean means a future filename change cannot break
--  which object is the ruler and which is the measurement.
-- ============================================================================
CREATE TABLE run_objects (
    id                  bigserial PRIMARY KEY,
    run_id              uuid NOT NULL
                        REFERENCES runs(id) ON DELETE CASCADE,

    -- 'obj' / 'box' today; 'object_0' / 'object_1' in the mesh filenames.
    label               text NOT NULL,
    mesh_name           text,

    -- TRUE for the ArUco cube (the known-size reference used for scaling).
    -- FALSE for the thing being measured.
    is_ref              boolean NOT NULL DEFAULT false,

    -- ---- Real-world bounding box ----------------------------------------
    size_x_cm           numeric(12,4) CHECK (size_x_cm IS NULL OR size_x_cm >= 0),
    size_y_cm           numeric(12,4) CHECK (size_y_cm IS NULL OR size_y_cm >= 0),
    size_z_cm           numeric(12,4) CHECK (size_z_cm IS NULL OR size_z_cm >= 0),

    -- ---- Volume ----------------------------------------------------------
    mesh_volume         double precision,          -- raw, in mesh-units^3
    real_vol_cm3        numeric(16,4)
                        CHECK (real_vol_cm3 IS NULL OR real_vol_cm3 >= 0),
    -- Litres are just cm3/1000, so PostgreSQL computes it for you. A
    -- GENERATED column can never drift out of sync with its source.
    real_vol_l          numeric(16,7)
                        GENERATED ALWAYS AS (real_vol_cm3 / 1000.0) STORED,

    method              volume_method,
    voxel_res           integer,
    is_watertight       boolean,

    vertex_count        integer,
    face_count          integer,

    created_at          timestamptz NOT NULL DEFAULT now(),

    UNIQUE (run_id, label)
);

COMMENT ON TABLE  run_objects IS 'Per-object real-world measurements from Stage 7.';
COMMENT ON COLUMN run_objects.is_ref IS 'TRUE = the ArUco cube of known size used to scale everything else.';
COMMENT ON COLUMN run_objects.real_vol_l IS 'Derived automatically from real_vol_cm3; never written by hand.';

CREATE INDEX run_objects_run_idx ON run_objects (run_id);

-- A run can have at most ONE reference cube. Without this, a clustering bug
-- could label two objects as the reference and the scale factor would be
-- ambiguous. A partial unique index enforces "at most one TRUE per run".
CREATE UNIQUE INDEX run_objects_one_ref_idx
    ON run_objects (run_id)
    WHERE is_ref;


-- ============================================================================
--  9. run_artifacts
--  ------------------------------------------------------------------------
--  Every file the pipeline produced: PLY, STL, NPZ, screenshots, logs.
--
--  The bytes stay on disk (predictions.npz alone is ~89 MB — you do not want
--  that inside the database). What lives here is the pointer plus enough
--  metadata to render the Output Files tree and serve downloads.
--
--  storage + storage_key is the seam for going to the cloud later: same rows,
--  different backend value, no schema change.
-- ============================================================================
CREATE TABLE run_artifacts (
    id                  bigserial PRIMARY KEY,
    run_id              uuid NOT NULL
                        REFERENCES runs(id) ON DELETE CASCADE,
    -- Set when the file belongs to one specific object (a per-object mesh).
    -- NULL for whole-run files like points.ply or predictions.npz.
    run_object_id       bigint
                        REFERENCES run_objects(id) ON DELETE SET NULL,

    kind                artifact_kind NOT NULL,

    storage             storage_backend NOT NULL DEFAULT 'local',
    -- Relative to the storage root, e.g. 'mesh/object_0.ply'.
    storage_key         text NOT NULL,
    -- Original name for display in the file tree, e.g. 'object_0.ply'.
    filename            text,

    bytes               bigint CHECK (bytes IS NULL OR bytes >= 0),
    content_type        text,
    sha256              char(64),

    created_at          timestamptz NOT NULL DEFAULT now(),

    -- The same file cannot be registered twice for one run.
    UNIQUE (run_id, storage_key)
);

COMMENT ON TABLE  run_artifacts IS 'Output files on disk. The database stores pointers, never the bytes.';
COMMENT ON COLUMN run_artifacts.kind IS 'Stable type of the file; the front-end switches on this, not on the filename.';

CREATE INDEX run_artifacts_run_idx    ON run_artifacts (run_id, kind);
CREATE INDEX run_artifacts_object_idx ON run_artifacts (run_object_id);


-- ============================================================================
--  10. VIEWS
--  ------------------------------------------------------------------------
--  A view is a saved query that behaves like a table. These exist so the API
--  can ask one simple question instead of writing the same four-way join in
--  three different places.
-- ============================================================================

-- One row per job with its latest attempt and headline results.
-- This is the Run History page.
CREATE VIEW v_job_summary AS
SELECT
    j.id                    AS job_id,
    j.title,
    j.status,
    j.progress_pct,
    j.current_stage,
    j.created_at,
    j.finished_at,
    j.ref_cube_size_cm,
    j.recon_method,
    r.id                    AS run_id,
    r.attempt,
    r.device,
    r.gpu_name,
    r.total_time_s,
    r.inference_time_s,
    r.point_count,
    r.is_watertight,
    obj.real_vol_cm3        AS object_vol_cm3,
    obj.size_x_cm           AS object_size_x_cm,
    obj.size_y_cm           AS object_size_y_cm,
    obj.size_z_cm           AS object_size_z_cm,
    obj.method              AS object_volume_method,
    ref.real_vol_cm3        AS ref_vol_cm3
FROM jobs j
-- LATERAL lets the subquery reference j.id: "the newest run for THIS job".
LEFT JOIN LATERAL (
    SELECT * FROM runs
    WHERE runs.job_id = j.id
    ORDER BY attempt DESC
    LIMIT 1
) r ON true
LEFT JOIN run_objects obj ON obj.run_id = r.id AND obj.is_ref = false
LEFT JOIN run_objects ref ON ref.run_id = r.id AND ref.is_ref = true;

COMMENT ON VIEW v_job_summary IS 'One row per job with its newest attempt and headline numbers. Powers the history page.';


-- Live progress for the Processing screen: job + its stage checklist.
CREATE VIEW v_run_progress AS
SELECT
    j.id            AS job_id,
    j.status        AS job_status,
    j.progress_pct,
    j.current_stage,
    j.error_message,
    r.id            AS run_id,
    s.stage_no,
    s.name          AS stage_name,
    s.status        AS stage_status,
    s.duration_s,
    s.message       AS stage_message,
    s.metrics
FROM jobs j
LEFT JOIN LATERAL (
    SELECT * FROM runs WHERE runs.job_id = j.id ORDER BY attempt DESC LIMIT 1
) r ON true
LEFT JOIN run_stages s ON s.run_id = r.id;

COMMENT ON VIEW v_run_progress IS 'Job status joined to its stage checklist. Polled by the Processing screen.';


-- ============================================================================
--  11. SEED DATA
--  ------------------------------------------------------------------------
--  The canonical stage list, so the API can create the seven run_stages rows
--  without hardcoding names in Python.
--
--  NOTE: stage 6 ("Evaluation") is documented in README.md/pipeline.md and
--  shown on the website, but pipeline/stages/evaluate.py does not exist in
--  the repository and --evaluate is not in pipeline/cli.py. It is listed here
--  as not-implemented so the UI can grey it out honestly.
-- ============================================================================
CREATE TABLE stage_catalog (
    stage_no        smallint PRIMARY KEY CHECK (stage_no BETWEEN 1 AND 7),
    name            text NOT NULL,
    description     text,
    implemented     boolean NOT NULL DEFAULT true
);

COMMENT ON TABLE stage_catalog IS 'Canonical stage names, so stage lists are not hardcoded in application code.';

INSERT INTO stage_catalog (stage_no, name, description, implemented) VALUES
 (1, 'Model Inference',         'VGGT-1B forward pass over the input images',                    true),
 (2, 'PLY Export',              'Confidence filter and outlier removal into a point cloud',      true),
 (3, 'Clean & Extract',         'RANSAC levelling, floor removal, DBSCAN object extraction',     true),
 (4, 'Poisson Reconstruction',  'Surface reconstruction per object',                             true),
 (5, 'Watertight Repair',       'PyMeshFix hole filling with Open3D fallback',                   true),
 (6, 'Evaluation',              'Multi-view screenshots (documented but not present in code)',   false),
 (7, 'Volume Computation',      'ArUco-calibrated real-world dimensions and volume',             true);


-- ============================================================================
--  DONE
--  ------------------------------------------------------------------------
--  Verify with:
--      SELECT table_name FROM information_schema.tables
--      WHERE table_schema = 'recon' ORDER BY table_name;
-- ============================================================================

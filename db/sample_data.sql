-- ============================================================================
--  Sample data — one complete, realistic pipeline run
--  ------------------------------------------------------------------------
--  Run this after schema.sql to see the whole thing working end to end.
--  Numbers are taken from a real row of senior-main/log.csv (the est_325 run
--  on the RTX 5070) so the shapes are honest.
--
--  Safe to run more than once: it always creates a new job.
--  To wipe it later:  DELETE FROM recon.jobs WHERE title LIKE 'SAMPLE %';
-- ============================================================================

SET search_path TO recon, public;

DO $$
DECLARE
    v_job uuid;
    v_run uuid;
    v_obj bigint;
    v_box bigint;
BEGIN

    -- ---- 1. The user submits a job ------------------------------------
    INSERT INTO jobs (title, ref_cube_size_cm, conf_thres, recon_method,
                      obj_recon_method, segment_leg, input_dir, output_dir)
    VALUES ('SAMPLE est_325 ball_pivot', 14.0, 45.0, 'poisson',
            'ball_pivot', false, 'inputs/est_325', 'output')
    RETURNING id INTO v_job;

    -- ---- 2. Their uploaded photos -------------------------------------
    INSERT INTO job_images (job_id, position, original_filename, storage_key,
                            bytes, mime_type)
    SELECT v_job, n,
           format('IMG_%s.HEIC', 3697 + n),
           format('%s/inputs/IMG_%s.HEIC', v_job, 3697 + n),
           2_400_000 + n * 50_000,
           'image/heic'
    FROM generate_series(0, 7) AS n;

    -- ---- 3. A worker claims it ----------------------------------------
    UPDATE jobs
    SET status = 'running', started_at = now(), worker_id = 'worker-1',
        lease_expires_at = now() + interval '45 minutes',
        attempt_count = 1, current_stage = 1
    WHERE id = v_job;

    INSERT INTO runs (job_id, attempt, command, input_path, output_path,
                      device, gpu_name, platform, cpu_count, n_input_frames)
    VALUES (v_job, 1,
            'run.py -i inputs/est_325 --no-segment-leg --obj-recon-method ball_pivot',
            'inputs/est_325', 'output',
            'cuda', 'NVIDIA GeForce RTX 5070',
            'Linux-7.0.0-15-generic-x86_64-with-glibc2.43', 16, 8)
    RETURNING id INTO v_run;

    -- ---- 4. The seven stage rows, from the catalog ---------------------
    INSERT INTO run_stages (run_id, stage_no, name, status)
    SELECT v_run, stage_no, name,
           CASE WHEN implemented THEN 'pending'::stage_status
                ELSE 'skipped'::stage_status END
    FROM stage_catalog;

    -- ---- 5. Stages complete one by one ---------------------------------
    UPDATE run_stages SET status='succeeded', duration_s=2.01,
        message='VGGT-1B forward pass on 8 frames',
        metrics='{"frames":8,"model":"facebook/VGGT-1B"}'
        WHERE run_id=v_run AND stage_no=1;

    UPDATE run_stages SET status='succeeded', duration_s=1.87,
        message='84,231 of 134,400 points retained',
        metrics='{"points_in":134400,"points_after_conf":84231,"points_after_sor":81607}'
        WHERE run_id=v_run AND stage_no=2;

    UPDATE run_stages SET status='succeeded', duration_s=3.21,
        message='DBSCAN found 4 clusters; box and obj extracted',
        metrics='{"clusters":4,"eps":0.0127,"floor_z_cut":-0.0842}'
        WHERE run_id=v_run AND stage_no=3;

    UPDATE run_stages SET status='succeeded', duration_s=5.64,
        message='ball_pivot for obj, poisson for box',
        metrics='{"obj_faces":12448,"box_faces":8214}'
        WHERE run_id=v_run AND stage_no=4;

    UPDATE run_stages SET status='succeeded', duration_s=2.14,
        message='both meshes watertight',
        metrics='{"obj_retention_pct":104.2,"box_retention_pct":101.8}'
        WHERE run_id=v_run AND stage_no=5;

    UPDATE run_stages SET status='succeeded', duration_s=0.89,
        message='auto-resolution converged at 150',
        metrics='{"voxel_res":150}'
        WHERE run_id=v_run AND stage_no=7;

    INSERT INTO run_logs (run_id, stage_no, level, message) VALUES
        (v_run, 1, 'info',  '[Stage 1] Loading VGGT-1B model...'),
        (v_run, 1, 'info',  '  Model loaded: 1.2B parameters on cuda:0'),
        (v_run, 2, 'info',  '[Stage 2] Exporting PLY point cloud...'),
        (v_run, 3, 'info',  '[Stage 3] DBSCAN: eps=0.0127 -> 4 clusters'),
        (v_run, 7, 'info',  '[Stage 7] linear_scale = 89.434 cm/unit');

    -- ---- 6. Stage 7 results --------------------------------------------
    -- NOTE real_vol_l is never inserted; PostgreSQL derives it.
    INSERT INTO run_objects (run_id, label, mesh_name, is_ref,
                             size_x_cm, size_y_cm, size_z_cm,
                             mesh_volume, real_vol_cm3, method, voxel_res,
                             is_watertight, vertex_count, face_count)
    VALUES (v_run, 'obj', 'object_0', false,
            18.4200, 18.4200, 35.8700,
            0.000492, 351.4149, 'watertight', 150, true, 6289, 12448)
    RETURNING id INTO v_obj;

    INSERT INTO run_objects (run_id, label, mesh_name, is_ref,
                             size_x_cm, size_y_cm, size_z_cm,
                             mesh_volume, real_vol_cm3, method, voxel_res,
                             is_watertight, vertex_count, face_count)
    VALUES (v_run, 'box', 'object_1', true,
            14.0000, 14.0000, 14.0000,
            0.003841, 2744.0000, 'watertight', 150, true, 4172, 8214)
    RETURNING id INTO v_box;

    UPDATE runs
    SET ref_mesh_volume = 0.003841,
        scale_k         = 714397.81,
        linear_scale_cm = 89.434,
        volume_voxel_res = 150
    WHERE id = v_run;

    -- ---- 7. Output files ------------------------------------------------
    INSERT INTO run_artifacts (run_id, run_object_id, kind, storage_key,
                               filename, bytes) VALUES
      (v_run, NULL,  'points_ply',          'output/points.ply',                 'points.ply',          13_002_342),
      (v_run, NULL,  'predictions_npz',     'output/predictions.npz',            'predictions.npz',     93_549_772),
      (v_run, v_obj, 'clean_object_ply',    'output/clean_objects/obj.ply',      'obj.ply',              3_250_881),
      (v_run, v_box, 'clean_object_ply',    'output/clean_objects/box.ply',      'box.ply',              1_887_436),
      (v_run, v_obj, 'mesh_recon_ply',      'output/mesh/object_0_recon.ply',    'object_0_recon.ply',   2_516_582),
      (v_run, v_obj, 'mesh_watertight_ply', 'output/mesh/object_0.ply',          'object_0.ply',         2_726_297),
      (v_run, v_obj, 'mesh_watertight_stl', 'output/mesh/object_0.stl',          'object_0.stl',         4_299_161),
      (v_run, v_box, 'mesh_watertight_ply', 'output/mesh/object_1.ply',          'object_1.ply',         1_802_240),
      (v_run, NULL,  'scene_ply',           'output/mesh/scene.ply',             'scene.ply',            5_452_595),
      (v_run, NULL,  'scene_colour_ply',    'output/mesh/scene_colour.ply',      'scene_colour.ply',     8_178_892);

    -- ---- 8. Close out ---------------------------------------------------
    UPDATE runs
    SET status='succeeded', finished_at = now(),
        total_time_s = 59.64, inference_time_s = 2.01,
        cpu_load_pct = 94.4, ram_used_gb = 3.75, ram_peak_gb = 10.61,
        vram_used_gb = 0.03, vram_peak_gb = 7.53,
        point_count = 81607, face_count = 12448, is_watertight = true
    WHERE id = v_run;

    UPDATE jobs
    SET status='succeeded', finished_at = now(), progress_pct = 100,
        current_stage = 7, worker_id = NULL, lease_expires_at = NULL
    WHERE id = v_job;

    RAISE NOTICE 'Sample job % / run % created.', v_job, v_run;
END $$;


-- ---- Look at what you just made -------------------------------------------
SELECT title, status, total_time_s, object_vol_cm3, ref_vol_cm3, gpu_name
FROM v_job_summary
ORDER BY created_at DESC LIMIT 5;

SELECT label, is_ref, size_x_cm, size_y_cm, size_z_cm,
       real_vol_cm3, real_vol_l, method
FROM run_objects
ORDER BY run_id, is_ref;

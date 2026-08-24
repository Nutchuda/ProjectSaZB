"""Programmatic entry point for running the pipeline with progress callbacks.

Mirrors pipeline.orchestrator.main(), but takes explicit keyword arguments
instead of parsing argv, and reports stage progress via a callback so a
caller (e.g. the web backend in server/main.py) can stream it to a client.
"""
import glob
import os
import shutil
import time
from types import SimpleNamespace

import numpy as np
import trimesh

from vggt.utils.device import get_device

from pipeline.config import IMAGE_EXTENSIONS
from pipeline.utils.runlog import RunLogger
from pipeline.utils.seeding import seed_everything

from pipeline.stages.inference import run_inference
from pipeline.stages.pointcloud import export_ply
from pipeline.stages.volume import compute_volumes

# Stages 3-5 depend on open3d, which doesn't ship wheels for every Python
# version. Import them lazily so the API (and inference/PLY export, which
# don't need open3d) still works when it's missing — mesh stages just get
# reported as skipped instead of crashing the whole module.
try:
    from pipeline.stages.clean import clean_and_extract
    from pipeline.stages.reconstruct import reconstruct_mesh_stage
    from pipeline.stages.watertight import watertight_stage
    MESH_STAGES_AVAILABLE = True
    _mesh_import_error = None
except ImportError as _e:
    clean_and_extract = reconstruct_mesh_stage = watertight_stage = None
    MESH_STAGES_AVAILABLE = False
    _mesh_import_error = str(_e)


_PROJECT_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))

# (stage_id, display name) — stage_id 6 (Evaluation) has no implementation in
# this pipeline and is always reported as "skipped".
STAGES = [
    (1, "Model Inference"),
    (2, "PLY Export"),
    (3, "Clean & Extract"),
    (4, "Reconstruction"),
    (5, "Watertight Repair"),
    (6, "Evaluation"),
    (7, "Volume Computation"),
]


def _copy_images_to_target(image_folder, target_images_dir):
    image_files = sorted(glob.glob(os.path.join(image_folder, "*")))
    image_files = [p for p in image_files if p.lower().endswith(IMAGE_EXTENSIONS)]
    for src in image_files:
        dst = os.path.join(target_images_dir, os.path.basename(src))
        if not os.path.exists(dst):
            shutil.copy2(src, dst)


def _count_ply_points(ply_path):
    # points.ply holds a point cloud (no faces) — a plain load returns a
    # trimesh.PointCloud with the right vertex count. force="mesh" silently
    # drops all vertices for point-only data instead of raising, so it must
    # NOT be tried first.
    try:
        return int(len(trimesh.load(ply_path).vertices))
    except Exception:
        try:
            return int(len(trimesh.load(ply_path, force="mesh", process=False).vertices))
        except Exception:
            return None


def _sum_mesh_faces(mesh_paths):
    total = 0
    found = False
    for p in mesh_paths or []:
        try:
            mesh = trimesh.load(p, force="mesh", process=False)
            total += len(mesh.faces)
            found = True
        except Exception:
            continue
    return total if found else None


def _to_native(v):
    """Unwrap numpy/pandas scalars (float64, bool_, ...) to plain Python types
    so the result dict is JSON-serializable."""
    return v.item() if hasattr(v, "item") else v


def _df_to_records(df):
    return [{k: _to_native(v) for k, v in row.items()} for row in df.to_dict("records")]


def _collect_output_files(output_dir):
    files = []
    for root, _, names in os.walk(output_dir):
        for name in names:
            full = os.path.join(root, name)
            rel = os.path.relpath(full, output_dir).replace(os.sep, "/")
            try:
                size = os.path.getsize(full)
            except OSError:
                continue
            files.append({"path": rel, "size": size})
    files.sort(key=lambda f: f["path"])
    return files


def run_pipeline(image_folder, output_dir, *,
                  conf_thres=45.0,
                  ref_size_cm=14.0,
                  num_objects=2,
                  prediction_mode="pointmap",
                  mask_black_bg=False,
                  mask_white_bg=False,
                  skip_mesh=False,
                  recon_method="poisson",
                  no_watertight=False,
                  no_fill=False,
                  segment_leg=True,
                  segment_height_axis="z",
                  voxel_res=150,
                  auto_res=True,
                  max_frames=None,
                  seed=42,
                  log=True,
                  on_stage=None):
    """Run Stages 1-7 end to end, returning a JSON-serializable result dict.

    on_stage(stage_id, name, status, extra), if given, is called as each
    stage transitions. status is one of "start", "done", "skipped", "error".
    """

    def emit(stage_id, name, status, **extra):
        if on_stage:
            on_stage(stage_id, name, status, extra)

    device = get_device()
    total_t0 = time.time()
    seed_everything(seed)

    if not os.path.isdir(image_folder):
        raise FileNotFoundError(f"Input folder not found: {image_folder}")

    os.makedirs(output_dir, exist_ok=True)

    logger = None
    inference_time = None
    obj_vol_cm3 = None
    box_vol_cm3 = None
    if log:
        logger = RunLogger(os.path.join(_PROJECT_ROOT, "log.csv"), device)
        logger.start()

    try:
        target_dir = os.path.join(output_dir, "target")
        target_images_dir = os.path.join(target_dir, "images")
        os.makedirs(target_images_dir, exist_ok=True)
        _copy_images_to_target(image_folder, target_images_dir)

        # ── Stage 1: Inference ──
        emit(1, "Model Inference", "start")
        predictions, inference_time = run_inference(image_folder, device, max_frames)
        emit(1, "Model Inference", "done", duration=inference_time)

        npz_path = os.path.join(target_dir, "predictions.npz")
        save_dict = {k: v for k, v in predictions.items() if v is not None}
        np.savez_compressed(npz_path, **save_dict)
        npz_path2 = os.path.join(output_dir, "predictions.npz")
        shutil.copy2(npz_path, npz_path2)

        # ── Stage 2: Export PLY ──
        emit(2, "PLY Export", "start")
        _t = time.time()
        args_ns = SimpleNamespace(conf_thres=conf_thres, prediction_mode=prediction_mode,
                                   mask_black_bg=mask_black_bg, mask_white_bg=mask_white_bg)
        ply_path = export_ply(predictions, output_dir, args_ns)
        point_count = _count_ply_points(ply_path)
        emit(2, "PLY Export", "done", duration=time.time() - _t, point_count=point_count)

        # ── Stages 3-5: Clean + Reconstruct + Watertight ──
        recon_mesh_paths = []
        wt_mesh_paths = []

        if not MESH_STAGES_AVAILABLE:
            reason = f"mesh stages unavailable ({_mesh_import_error})"
            emit(3, "Clean & Extract", "skipped", reason=reason)
            emit(4, "Reconstruction", "skipped", reason=reason)
            emit(5, "Watertight Repair", "skipped", reason=reason)
        elif not skip_mesh:
            emit(3, "Clean & Extract", "start")
            _t = time.time()
            object_paths = clean_and_extract(
                ply_path, output_dir, num_objects, seed=seed,
                segment_leg=segment_leg,
                segment_height_axis=segment_height_axis,
                fill_enabled=not no_fill)
            emit(3, "Clean & Extract", "done", duration=time.time() - _t)

            if object_paths:
                emit(4, "Reconstruction", "start")
                _t = time.time()
                _, recon_mesh_paths = reconstruct_mesh_stage(
                    object_paths, output_dir, seed=seed, method=recon_method)
                emit(4, "Reconstruction", "done", duration=time.time() - _t)

                if recon_mesh_paths and not no_watertight:
                    emit(5, "Watertight Repair", "start")
                    _t = time.time()
                    _, wt_mesh_paths = watertight_stage(recon_mesh_paths, output_dir)
                    emit(5, "Watertight Repair", "done", duration=time.time() - _t)
                else:
                    emit(5, "Watertight Repair", "skipped")
            else:
                emit(4, "Reconstruction", "skipped")
                emit(5, "Watertight Repair", "skipped")
        else:
            emit(3, "Clean & Extract", "skipped")
            emit(4, "Reconstruction", "skipped")
            emit(5, "Watertight Repair", "skipped")

        # Stage 6 (multi-view evaluation screenshots) has no implementation
        # in this pipeline — always reported as skipped.
        emit(6, "Evaluation", "skipped")

        # ── Stage 7: Volumes ──
        vol_objects = wt_mesh_paths or recon_mesh_paths
        vol_rows = []
        scale = None
        if vol_objects:
            emit(7, "Volume Computation", "start")
            _t = time.time()
            vol_df = compute_volumes(vol_objects, voxel_res=voxel_res, auto_res=auto_res,
                                     ref_size_cm=ref_size_cm)
            if vol_df is not None:
                vol_rows = _df_to_records(vol_df)
                box_rows = vol_df[vol_df["is_ref"]]
                obj_rows = vol_df[~vol_df["is_ref"]]
                if not box_rows.empty:
                    box_vol_cm3 = float(box_rows.iloc[0]["real_vol_cm3"])
                    ref_mesh_vol = float(box_rows.iloc[0]["volume"])
                    if ref_mesh_vol > 0:
                        k = (ref_size_cm ** 3) / ref_mesh_vol
                        scale = {"k": k, "linear_scale": k ** (1.0 / 3.0),
                                 "ref_mesh_vol": ref_mesh_vol, "ref_real_vol_cm3": ref_size_cm ** 3}
                if not obj_rows.empty:
                    obj_vol_cm3 = float(obj_rows.iloc[0]["real_vol_cm3"])
            emit(7, "Volume Computation", "done", duration=time.time() - _t)
        else:
            emit(7, "Volume Computation", "skipped")

        total_time = time.time() - total_t0

        return {
            "device": str(device),
            "total_time": total_time,
            "inference_time": inference_time,
            "point_count": point_count,
            "mesh_faces": _sum_mesh_faces(wt_mesh_paths or recon_mesh_paths),
            "watertight": bool(wt_mesh_paths),
            "volumes": vol_rows,
            "scale": scale,
            "files": _collect_output_files(output_dir),
        }
    except Exception as e:
        emit(0, "Pipeline", "error", message=str(e))
        raise
    finally:
        if logger is not None:
            logger.stop_and_write(image_folder, output_dir, inference_time,
                                  obj_vol_cm3=obj_vol_cm3, box_vol_cm3=box_vol_cm3)

"""Runs every stage on a small synthetic dataset (moving storms), in a temporary folder.

Checks the installation, the GPU and the code end to end in a few minutes, without
downloading anything.
"""

from __future__ import annotations

import datetime as dt
import json
import shutil
import tempfile
from pathlib import Path

import numpy as np

from .config import Config
from .grid import BLOCK, block_stats, encode_dbz, threshold_code, to_blocks
from .ingest import day_paths


def make_day(cfg: Config, day: dt.date, rng: np.random.Generator, by: int = 4, bx: int = 8) -> None:
    spd = cfg.slots_per_day
    h, w = by * BLOCK, bx * BLOCK
    yy, xx = np.mgrid[0:h, 0:w].astype(np.float32)
    storms = [dict(y=rng.uniform(0, h), x=rng.uniform(-w / 2, w), vy=rng.uniform(-1, 1), vx=rng.uniform(1, 4),
                   r=rng.uniform(6, 25), a=rng.uniform(25, 55), grow=rng.uniform(-0.05, 0.05)) for _ in range(25)]
    frames = np.lib.format.open_memmap(day_paths(cfg, day)["frames"], mode="w+", dtype=np.uint8,
                                       shape=(spd, by, bx, BLOCK, BLOCK))
    stats = np.zeros((spd, 2, by, bx), np.float16)
    rain_code = threshold_code(cfg.thresholds[0])
    for k in range(spd):
        field = np.full((h, w), -99.0, np.float32)
        for s in storms:
            cy, cx = s["y"] + s["vy"] * k, (s["x"] + s["vx"] * k) % (w * 1.5) - w / 4
            amp = s["a"] * (1 + s["grow"] * np.sin(k / 9))
            field = np.maximum(field, amp * np.exp(-((yy - cy) ** 2 + (xx - cx) ** 2) / (2 * s["r"] ** 2)) - 3)
        field[field < 5] = -99
        field[: BLOCK // 2, : BLOCK // 2] = -999  # a corner outside coverage
        blocks = to_blocks(encode_dbz(field))
        frames[k] = blocks
        stats[k] = block_stats(blocks, rain_code)
    frames.flush()
    np.save(day_paths(cfg, day)["stats"], stats)
    day_paths(cfg, day)["meta"].write_text(json.dumps({"day": str(day), "valid": [True] * spd, "n_valid": spd}))


def run(base_config: Path, keep: bool = False) -> None:
    from . import evaluate, export, train

    tmp = Path(tempfile.mkdtemp(prefix="radarcast-selftest-"))
    try:
        cfg = Config.load(base_config, {
            "data_dir": str(tmp),
            # 2020-01-06/07 fall in ISO week 2, so they become the validation days.
            "periods": {"train": ["2020-01-01", "2020-01-07"], "test": ["2020-01-08", "2020-01-08"]},
            "val_every_nth_week": 2,
            "tile": 128,
            "train": {"batch_size": 4, "epochs": 2, "steps_per_epoch": 15, "warmup_steps": 5,
                      "widths": [8, 16, 32, 64], "val_samples": 16},
            "evaluate": {"samples": 16, "batch_size": 4, "center_crop": 64, "examples": 2},
        })
        cfg.frames_dir.mkdir(parents=True)
        rng = np.random.default_rng(0)
        for day in cfg.all_dates():
            make_day(cfg, day, rng)
        print("1/4 synthetic data written")
        train.run(cfg, "selftest", num_workers=2, compile_model=False)
        print("2/4 training ran")
        evaluate.run(cfg, "selftest", num_workers=0)
        print("3/4 evaluation ran")
        try:
            export.run(cfg, "selftest")
            print("4/4 Core ML export ran")
        except ImportError as e:
            print(f"4/4 export skipped: {e}")
        print(f"\nSelf-test passed. Output in {tmp}" if keep else "\nSelf-test passed.")
    finally:
        if not keep:
            shutil.rmtree(tmp, ignore_errors=True)

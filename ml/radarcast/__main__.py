"""Command line: python -m radarcast <stage> [options]. See ml/README.md."""

from __future__ import annotations

import argparse
import datetime as dt
import json
import shutil
import sys
from pathlib import Path

from .config import Config

HERE = Path(__file__).resolve().parent.parent


def status(cfg: Config) -> None:
    from .ingest import day_paths

    days = [d for d in cfg.all_dates() if cfg.split_of(d)]
    done = partial = frames = 0
    by_split: dict[str, int] = {}
    for d in days:
        p = day_paths(cfg, d)["meta"]
        if not p.exists():
            continue
        meta = json.loads(p.read_text())
        done += 1
        partial += meta["n_valid"] < len(meta["valid"])
        frames += meta["n_valid"]
        by_split[cfg.split_of(d)] = by_split.get(cfg.split_of(d), 0) + 1
    print(f"Data folder: {cfg.data_dir}")
    print(f"Days ingested: {done}/{len(days)} ({partial} with missing frames), {frames:,} frames")
    print("By split: " + ", ".join(f"{k} {v}" for k, v in sorted(by_split.items())))
    if cfg.data_dir.exists():
        du = shutil.disk_usage(cfg.data_dir)
        print(f"Disk: {du.free / 1e9:.0f} GB free of {du.total / 1e9:.0f} GB")
    if cfg.runs_dir.exists():
        for run in sorted(cfg.runs_dir.iterdir()):
            log = run / "metrics.csv"
            last = log.read_text().strip().splitlines()[-1] if log.exists() else "no epochs yet"
            print(f"Run {run.name}: {last}")


def main(argv=None) -> None:
    ap = argparse.ArgumentParser(prog="radarcast", description="Train a 0–2 h rain forecast on MRMS radar.")
    ap.add_argument("--config", default=str(HERE / "config.yaml"), help="config file (default: ml/config.yaml)")
    sub = ap.add_subparsers(dest="stage", required=True)

    p = sub.add_parser("ingest", help="download and prepare radar frames")
    p.add_argument("--max-slots", type=int, help="only the first N frames of each day (for testing)")
    p.add_argument("--redo-incomplete", action="store_true", help="retry missing frames of finished days")
    p.add_argument("--from", dest="date_from", help="only days from this date (YYYY-MM-DD)")
    p.add_argument("--to", dest="date_to", help="only days up to this date (YYYY-MM-DD)")

    p = sub.add_parser("train", help="train (resumes automatically)")
    p.add_argument("--name", default="main")
    p.add_argument("--max-steps", type=int)
    p.add_argument("--no-compile", action="store_true")
    p.add_argument("--workers", type=int)

    p = sub.add_parser("evaluate", help="score on the test year and write a report")
    p.add_argument("--name", default="main")
    p.add_argument("--samples", type=int)
    p.add_argument("--workers", type=int)

    p = sub.add_parser("export", help="convert to Core ML")
    p.add_argument("--name", default="main")

    p = sub.add_parser("wms-check", help="compare with live opengeo radar, as the phone sees it")
    p.add_argument("--name", help="run to test (optional)")
    p.add_argument("--boxes", type=int, default=4)

    p = sub.add_parser("all", help="ingest, train, evaluate, export")
    p.add_argument("--name", default="main")

    sub.add_parser("status", help="show download and training progress")
    p = sub.add_parser("selftest", help="run every stage on synthetic data")
    p.add_argument("--keep", action="store_true")

    a = ap.parse_args(argv)
    if a.stage == "selftest":
        from . import selftest
        selftest.run(Path(a.config), a.keep)
        return
    cfg = Config.load(a.config)

    if a.stage == "status":
        status(cfg)
    elif a.stage == "ingest":
        from . import ingest
        days = cfg.all_dates()
        if a.date_from:
            days = [d for d in days if d >= dt.date.fromisoformat(a.date_from)]
        if a.date_to:
            days = [d for d in days if d <= dt.date.fromisoformat(a.date_to)]
        ingest.run(cfg, max_slots=a.max_slots, redo_incomplete=a.redo_incomplete, days=days)
    elif a.stage == "train":
        from . import train
        train.run(cfg, a.name, a.max_steps, False if a.no_compile else None, a.workers)
    elif a.stage == "evaluate":
        from . import evaluate
        evaluate.run(cfg, a.name, a.samples, a.workers)
    elif a.stage == "export":
        from . import export
        export.run(cfg, a.name)
    elif a.stage == "wms-check":
        from . import wms_check
        wms_check.run(cfg, a.name, a.boxes)
    elif a.stage == "all":
        from . import evaluate, export, ingest, train
        ingest.run(cfg, redo_incomplete=True)  # also fills gaps left in finished days
        train.run(cfg, a.name)
        evaluate.run(cfg, a.name)
        export.run(cfg, a.name)


if __name__ == "__main__":
    sys.exit(main())

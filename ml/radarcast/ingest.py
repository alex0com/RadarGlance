"""Downloads MRMS frames from NOAA's AWS archive and stores them on the training grid.

For each day: list the day's files, pick the one nearest each 10-minute slot, download
and decode it, keep every second pixel, encode to bytes, and write it into
frames/YYYYMMDD.npy. A day is finished when frames/YYYYMMDD.json exists; rerunning
skips finished days, so an interrupted ingest just resumes.
"""

from __future__ import annotations

import concurrent.futures as cf
import datetime as dt
import gzip
import json
import multiprocessing as mp
import os
import re
import shutil
import threading
import time
from pathlib import Path

import numpy as np
import requests
from requests.adapters import HTTPAdapter
from urllib3.util.retry import Retry

from .config import Config
from .grid import BLOCK, MRMS_COLS, MRMS_ROWS, Grid, block_stats, threshold_code, to_blocks

BUCKET = "https://noaa-mrms-pds.s3.amazonaws.com"
_local = threading.local()


def session() -> requests.Session:
    s = getattr(_local, "session", None)
    if s is None:
        s = requests.Session()
        retry = Retry(total=6, backoff_factor=1.0, status_forcelist=(429, 500, 502, 503, 504))
        s.mount("https://", HTTPAdapter(max_retries=retry, pool_maxsize=32))
        s.headers["User-Agent"] = "radarcast-ingest"
        _local.session = s
    return s


def list_day(product: str, day: dt.date) -> list[tuple[dt.datetime, str]]:
    """Every file of `product` for `day`, as (UTC time, key), oldest first."""
    prefix = f"CONUS/{product}/{day:%Y%m%d}/"
    files, token = [], None
    while True:
        params = {"list-type": "2", "prefix": prefix}
        if token:
            params["continuation-token"] = token
        r = session().get(BUCKET + "/", params=params, timeout=60)
        r.raise_for_status()
        for key in re.findall(r"<Key>([^<]+)</Key>", r.text):
            m = re.search(r"_(\d{8}-\d{6})\.grib2\.gz$", key)
            if m:
                t = dt.datetime.strptime(m.group(1), "%Y%m%d-%H%M%S").replace(tzinfo=dt.timezone.utc)
                files.append((t, key))
        m = re.search(r"<NextContinuationToken>([^<]+)</NextContinuationToken>", r.text)
        if not m:
            break
        token = m.group(1)
    return sorted(files)


def file_candidates(files, day: dt.date, slots: int, slot_minutes: int, max_offset: float) -> list[list[str]]:
    """For each slot, the keys within `max_offset` seconds of it, nearest first."""
    start = dt.datetime.combine(day, dt.time(), dt.timezone.utc)
    times = np.array([t.timestamp() for t, _ in files]) if files else np.zeros(0)
    out: list[list[str]] = []
    for k in range(slots):
        target = (start + dt.timedelta(minutes=k * slot_minutes)).timestamp()
        d = np.abs(times - target)
        out.append([files[i][1] for i in np.argsort(d, kind="stable") if d[i] <= max_offset])
    return out


def choose_files(files, day: dt.date, slots: int, slot_minutes: int, max_offset: float) -> list[str | None]:
    """The key nearest each slot time, or None if none is within `max_offset` seconds."""
    return [c[0] if c else None for c in file_candidates(files, day, slots, slot_minutes, max_offset)]


class BadFile(ValueError):
    """A file in the archive that is cut short or not GRIB2."""


def check_grib(data: bytes) -> None:
    """Some archived files are truncated; catch that before ecCodes does (noisily)."""
    if len(data) < 16 or data[:4] != b"GRIB":
        raise BadFile("not a GRIB message")
    total = int.from_bytes(data[8:16], "big")
    if total != len(data) or data[-4:] != b"7777":
        raise BadFile(f"truncated GRIB in the archive ({len(data)} of {total} bytes)")


def decode_grib(data: bytes) -> np.ndarray:
    import eccodes  # imported here so each worker process loads its own copy

    if data[:2] == b"\x1f\x8b":
        try:
            data = gzip.decompress(data)
        except (EOFError, OSError) as e:
            raise BadFile(f"bad gzip: {e}") from e
    check_grib(data)
    h = eccodes.codes_new_from_message(data)
    try:
        ni, nj = eccodes.codes_get(h, "Ni"), eccodes.codes_get(h, "Nj")
        if (ni, nj) != (MRMS_COLS, MRMS_ROWS):
            raise ValueError(f"unexpected grid {ni}x{nj}")
        return eccodes.codes_get_values(h)
    finally:
        eccodes.codes_release(h)


def day_paths(cfg: Config, day: dt.date) -> dict[str, Path]:
    base = cfg.frames_dir / f"{day:%Y%m%d}"
    return {"frames": base.with_suffix(".npy"), "stats": Path(f"{base}.stats.npy"), "meta": base.with_suffix(".json")}


def bytes_per_day(cfg: Config) -> int:
    g = Grid(cfg["frames"]["stride"])
    return cfg.slots_per_day * g.blocks_y * g.blocks_x * BLOCK * BLOCK


def ingest_day(cfg: Config, day: dt.date, max_slots: int | None = None, redo_incomplete: bool = False) -> dict:
    paths = day_paths(cfg, day)
    old = json.loads(paths["meta"].read_text()) if paths["meta"].exists() else None
    if old and (old["n_valid"] == len(old["valid"]) or not redo_incomplete):
        return {"day": str(day), "skipped": True, "n_valid": old["n_valid"]}

    grid = Grid(cfg["frames"]["stride"])
    slots = cfg.slots_per_day
    shape = (slots, grid.blocks_y, grid.blocks_x, BLOCK, BLOCK)
    t0 = time.time()
    files = list_day(cfg["product"], day)
    cands = file_candidates(files, day, slots, cfg.slot_minutes, cfg["frames"]["max_offset_seconds"])
    keys: list[str | None] = [c[0] if c else None for c in cands]

    if old:  # fill in the slots that failed last time
        frames = np.load(paths["frames"], mmap_mode="r+")
        stats = np.load(paths["stats"])
        valid = np.array(old["valid"], bool)
        keys = [old["keys"][k] if valid[k] else keys[k] for k in range(slots)]  # keep what was used
    else:
        frames = np.lib.format.open_memmap(paths["frames"], mode="w+", dtype=np.uint8, shape=shape)
        frames[:] = 255
        stats = np.zeros((slots, 2, grid.blocks_y, grid.blocks_x), np.float16)
        valid = np.zeros(slots, bool)

    todo = [k for k in range(slots if max_slots is None else min(slots, max_slots)) if keys[k] and not valid[k]]
    rain_code = threshold_code(cfg.thresholds[0])
    downloaded = 0

    def work(k: int):
        # Nearest file first; if the archive's copy is corrupt, the next nearest in the window.
        bad = []
        for key in cands[k]:
            r = session().get(f"{BUCKET}/{key}", timeout=120)
            r.raise_for_status()
            try:
                return k, key, len(r.content), grid.from_mrms(decode_grib(r.content))
            except BadFile as e:
                bad.append(f"{key.rsplit('_', 1)[-1]}: {e}")
        raise BadFile("; ".join(bad) or "no file")

    errors = []
    with cf.ThreadPoolExecutor(cfg["ingest"]["download_threads"]) as pool:
        futures = [pool.submit(work, k) for k in todo]
        for f in cf.as_completed(futures):
            try:
                k, key, nbytes, frame = f.result()
            except Exception as e:  # leave the slot invalid; --redo-incomplete retries it
                errors.append(repr(e)[:200])
                continue
            blocks = to_blocks(frame)
            frames[k] = blocks
            stats[k] = block_stats(blocks, rain_code)
            valid[k] = True
            keys[k] = key
            downloaded += nbytes

    frames.flush()
    del frames
    np.save(paths["stats"], stats)
    meta = {
        "day": str(day),
        "product": cfg["product"],
        "valid": valid.tolist(),
        "n_valid": int(valid.sum()),
        "keys": keys,
        "downloaded_bytes": downloaded,
        "seconds": round(time.time() - t0, 1),
        "errors": errors[:20],
    }
    tmp = paths["meta"].with_suffix(".json.tmp")
    tmp.write_text(json.dumps(meta))
    os.replace(tmp, paths["meta"])
    return {"day": str(day), "skipped": False, "n_valid": meta["n_valid"], "bytes": downloaded,
            "seconds": meta["seconds"], "errors": len(errors)}


def _worker(args):
    cfg_path, overrides, day, max_slots, redo = args
    cfg = Config.load(cfg_path, overrides)
    try:
        return ingest_day(cfg, day, max_slots, redo)
    except Exception as e:
        return {"day": str(day), "failed": repr(e)[:300]}


def run(cfg: Config, overrides: dict | None = None, max_slots: int | None = None,
        redo_incomplete: bool = False, days: list[dt.date] | None = None) -> None:
    cfg.frames_dir.mkdir(parents=True, exist_ok=True)
    today = dt.datetime.now(dt.timezone.utc).date()
    days = [d for d in (days or cfg.all_dates()) if cfg.split_of(d) is not None]
    future = [d for d in days if d >= today]
    days = [d for d in days if d < today]
    if future:
        print(f"Skipping {len(future)} day(s) from today on: not complete in the archive yet.")

    pending = [d for d in days if not day_paths(cfg, d)["meta"].exists()]
    need = len(pending) * bytes_per_day(cfg)
    free = shutil.disk_usage(cfg.frames_dir).free
    print(f"{len(days)} days in range, {len(pending)} to download; "
          f"needs about {need / 1e9:.0f} GB on disk, {free / 1e9:.0f} GB free.")
    if need > free * 0.98:
        raise SystemExit("Not enough disk space for these dates. Shorten the periods in the config.")

    jobs = [(str(cfg.path), overrides, d, max_slots, redo_incomplete) for d in days]
    t0, done, total_bytes = time.time(), 0, 0
    failed = []
    ctx = mp.get_context("spawn")
    with cf.ProcessPoolExecutor(cfg["ingest"]["processes"], mp_context=ctx) as pool:
        for res in pool.map(_worker, jobs):
            done += 1
            if "failed" in res:
                failed.append(res)
                print(f"[{done}/{len(jobs)}] {res['day']} FAILED: {res['failed']}", flush=True)
                continue
            if res.get("skipped"):
                continue
            total_bytes += res.get("bytes", 0)
            rate = total_bytes / max(time.time() - t0, 1e-6)
            eta = (time.time() - t0) / done * (len(jobs) - done)
            print(f"[{done}/{len(jobs)}] {res['day']}: {res['n_valid']}/{cfg.slots_per_day} frames, "
                  f"{res['bytes'] / 1e6:.0f} MB in {res['seconds']:.0f} s"
                  f"{', ' + str(res['errors']) + ' errors' if res['errors'] else ''} | "
                  f"{rate / 1e6:.1f} MB/s, ETA {eta / 3600:.1f} h", flush=True)
    print(f"Ingest finished in {(time.time() - t0) / 3600:.2f} h, downloaded {total_bytes / 1e9:.1f} GB.")
    if failed:
        print(f"{len(failed)} day(s) failed; rerun ingest to retry them.")

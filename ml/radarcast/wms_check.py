"""Checks the model on radar as the phone gets it: opengeo PNGs turned back into dBZ.

Training uses MRMS values from the archive; the app reads opengeo's PNG colors. This
fetches the last hour from both for the rainiest places right now, then compares the
dBZ values and, if a trained run is given, the model's forecasts from each. opengeo only
keeps about 2 hours of frames, so this works on live radar only: run it while it's
raining somewhere in the US.
"""

from __future__ import annotations

import datetime as dt
import json
import re
from pathlib import Path

import cv2
import numpy as np
import torch

from .config import Config
from .data import _box_mean, time_features
from .grid import BLOCK, Grid, block_stats, decode_dbz, threshold_code, to_blocks
from .ingest import BUCKET, choose_files, decode_grib, list_day, session

WMS = "https://opengeo.ncep.noaa.gov/geoserver/conus/conus_bref_qcd/ows"
PALETTE_SWIFT = Path(__file__).resolve().parents[2] / "Shared" / "RadarPaletteTable.swift"


def palette(path: Path = PALETTE_SWIFT) -> np.ndarray:
    """The app's opengeo palette: rows of (r, g, b, dBZ)."""
    text = path.read_text()
    text = text[text.index("noaaTable"):]
    text = text[text.index("= ["):text.index("\n    ]")]
    rows = re.findall(r"\((\d+), (\d+), (\d+), (-?[\d.]+), \d+\)", text)
    return np.array(rows, np.float32)


def png_to_dbz(png: bytes, table: np.ndarray) -> np.ndarray:
    """Nearest palette color per pixel, like RadarPalette.dbz; transparent -> NaN."""
    img = cv2.imdecode(np.frombuffer(png, np.uint8), cv2.IMREAD_UNCHANGED)
    if img is None or img.ndim != 3 or img.shape[2] != 4:
        raise ValueError("not an RGBA PNG")
    rgb = img[..., 2::-1].reshape(-1, 3).astype(np.float32)
    alpha = img[..., 3].reshape(-1)
    out = np.full(rgb.shape[0], np.nan, np.float32)
    shown = alpha > 0
    if shown.any():
        d = ((rgb[shown, None, :] - table[None, :, :3]) ** 2).sum(-1)
        out[shown] = table[d.argmin(1), 3]
    return out.reshape(img.shape[:2])


def wms_times() -> list[tuple[dt.datetime, str]]:
    r = session().get(WMS, params={"SERVICE": "WMS", "VERSION": "1.3.0", "REQUEST": "GetCapabilities"}, timeout=60)
    r.raise_for_status()
    m = re.search(r'<Dimension name="time"[^>]*>([^<]+)<', r.text)
    raw = m.group(1).split(",") if m else []
    return [(dt.datetime.fromisoformat(t.replace("Z", "+00:00")), t) for t in raw]


def run(cfg: Config, name: str | None, boxes: int = 4) -> dict:
    grid = Grid(cfg["frames"]["stride"])
    T, I = cfg.tile, cfg.n_inputs
    nb = T // BLOCK
    step = cfg.slot_minutes
    table = palette()
    times = wms_times()
    if not times:
        raise SystemExit("opengeo returned no frame times")
    latest = max(t for t, _ in times)
    t0 = latest.replace(second=0, microsecond=0, minute=latest.minute - latest.minute % step)
    slots = [t0 - dt.timedelta(minutes=step * k) for k in range(I - 1, -1, -1)]

    def nearest_wms(t):
        d, raw = min((abs((wt - t).total_seconds()), raw) for wt, raw in times)
        return raw if d <= cfg["frames"]["max_offset_seconds"] else None
    wms_raw = [nearest_wms(t) for t in slots]
    if None in wms_raw:
        t0 -= dt.timedelta(minutes=step)  # the newest slot may not be published yet
        slots = [t0 - dt.timedelta(minutes=step * k) for k in range(I - 1, -1, -1)]
        wms_raw = [nearest_wms(t) for t in slots]
    if None in wms_raw:
        raise SystemExit("opengeo is missing frames for the last hour")

    print(f"t0 = {t0:%Y-%m-%d %H:%M} UTC; downloading {I} archive frames")
    frames = []
    for t in slots:
        files = list_day(cfg["product"], t.date())
        start = dt.datetime.combine(t.date(), dt.time(), dt.timezone.utc)
        k = int((t - start).total_seconds() // (step * 60))
        key = choose_files(files, t.date(), k + 1, step, cfg["frames"]["max_offset_seconds"])[k]
        if key is None:
            raise SystemExit(f"archive has no frame near {t}")
        r = session().get(f"{BUCKET}/{key}", timeout=120)
        r.raise_for_status()
        frames.append(grid.from_mrms(decode_grib(r.content)))
    archive = np.stack(frames)  # (I, H, W) codes

    rain, cov = block_stats(to_blocks(archive[-1]), threshold_code(cfg.thresholds[0])).astype(np.float32)
    score = _box_mean(rain, nb) * (_box_mean(cov, nb) >= 0.9)
    picks = []
    for _ in range(boxes):
        by, bx = np.unravel_index(np.argmax(score), score.shape)
        if score[by, bx] <= 0:
            break
        picks.append((int(by), int(bx)))
        score[max(0, by - nb + 1):by + nb, max(0, bx - nb + 1):bx + nb] = 0  # no overlap

    model = None
    if name:
        from .evaluate import load_model
        model = load_model(cfg, name, torch.device("cpu")).float()

    results = []
    for by, bx in picks:
        r0, c0 = by * BLOCK, bx * BLOCK
        north = grid.lat(r0) + grid.step / 2
        west = grid.lon(c0) - grid.step / 2
        south, east = north - grid.step * T, west + grid.step * T
        wms = []
        for raw in wms_raw:
            r = session().get(WMS, params={
                "SERVICE": "WMS", "VERSION": "1.3.0", "REQUEST": "GetMap", "LAYERS": "conus_bref_qcd", "STYLES": "",
                "CRS": "EPSG:4326", "BBOX": f"{south},{west},{north},{east}", "WIDTH": T, "HEIGHT": T,
                "FORMAT": "image/png", "TRANSPARENT": "true", "TIME": raw}, timeout=60)
            r.raise_for_status()
            wms.append(png_to_dbz(r.content, table))
        wms = np.stack(wms)
        arch = decode_dbz(archive[:, r0:r0 + T, c0:c0 + T])
        both = ~np.isnan(wms) & ~np.isnan(arch)
        diff = (wms - arch)[both]
        a20, w20 = arch >= cfg.thresholds[0], wms >= cfg.thresholds[0]
        res = {
            "center": [round(grid.lat(r0 + T / 2), 2), round(grid.lon(c0 + T / 2), 2)],
            "rain_fraction": round(float(np.nanmean(a20[-1])), 3),
            "dbz_mean_abs_diff": round(float(np.abs(diff).mean()), 2) if diff.size else None,
            "dbz_median_diff": round(float(np.median(diff)), 2) if diff.size else None,
            "rain_area_agreement": round(float((a20 & w20).sum() / max((a20 | w20).sum(), 1)), 3),
        }
        if model is not None:
            tf = torch.from_numpy(time_features(t0, grid.lon(c0 + T / 2)))[None]
            cov_t = torch.from_numpy((archive[-1, r0:r0 + T, c0:c0 + T] != 255).astype(np.float32))[None, None]
            def as_input(x):  # what the app passes: dBZ, or 0 below 5 dBZ / no echo
                x = np.nan_to_num(x, nan=0.0)
                return torch.from_numpy(np.where(x >= 5, x, 0).astype(np.float32))[None]
            with torch.no_grad():
                pa = model.probs(as_input(arch), cov_t, tf)[0, :, 0]
                pw = model.probs(as_input(wms), cov_t, tf)[0, :, 0]
            res["forecast_mean_abs_diff_by_lead"] = [round(float(x), 4) for x in (pa - pw).abs().mean((1, 2))]
            res["forecast_rain_agreement_60min"] = round(float(((pa[5] >= .5) & (pw[5] >= .5)).sum() /
                                                             max(((pa[5] >= .5) | (pw[5] >= .5)).sum(), 1)), 3)
        results.append(res)
        print(json.dumps(res))

    report = {"t0": t0.isoformat(), "run": name, "boxes": results}
    out = (cfg.run_dir(name) if name else cfg.data_dir) / "wms_check"
    out.mkdir(parents=True, exist_ok=True)
    path = out / f"{t0:%Y%m%d-%H%M}.json"
    path.write_text(json.dumps(report, indent=1))
    print(f"Saved {path}")
    print("Small dBZ differences (about 2 dBZ) are expected: the PNG colors are a lossy copy of the data. "
          "What matters is that the two forecasts agree.")
    return report

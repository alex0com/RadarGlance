"""Converts the best weights to Core ML for the iPhone.

Writes runs/<name>/export/:
  RadarCast.mlpackage   drop into the Xcode project
  model_spec.json       exactly how the app must build the inputs and read the output
  verify.npz            sample inputs and PyTorch's outputs
  verify_on_mac.py      run on a Mac to check Core ML gives the same answers
Core ML models can be converted on Linux but only run on Apple hardware, hence the Mac check.
"""

from __future__ import annotations

import json
import shutil
from pathlib import Path

import numpy as np
import torch

from .config import Config
from .model import ExportWrapper
from .evaluate import load_model

VERIFY_SCRIPT = '''"""Checks RadarCast.mlpackage against PyTorch's outputs. Run on a Mac:
    pip install coremltools numpy && python verify_on_mac.py
"""
import time
from pathlib import Path

import coremltools as ct
import numpy as np

here = Path(__file__).parent
data = np.load(here / "verify.npz")
for units in (ct.ComputeUnit.CPU_ONLY, ct.ComputeUnit.ALL):
    model = ct.models.MLModel(str(here / "RadarCast.mlpackage"), compute_units=units)
    worst = 0.0
    for i in range(len(data["dbz"])):
        feed = {"dbz": data["dbz"][i:i + 1], "coverage": data["coverage"][i:i + 1], "time": data["time"][i:i + 1]}
        t = time.time()
        out = model.predict(feed)["probability"]
        ms = (time.time() - t) * 1000
        worst = max(worst, float(np.abs(out - data["probability"][i:i + 1]).max()))
    print(f"{units}: largest probability difference {worst:.4f} (fine below about 0.03); last run {ms:.0f} ms")
'''


def spec(cfg: Config, meta: dict) -> dict:
    L, K, I, T = meta["n_leads"], meta["n_thresholds"], meta["n_inputs"], meta["tile"]
    step = meta["grid_step_degrees"]
    minutes = meta["slot_minutes"]
    return {
        "model": "RadarCast",
        "inputs": {
            "dbz": {
                "shape": [1, I, T, T],
                "description": (f"Radar reflectivity in dBZ for t0-{(I - 1) * minutes} min ... t0, {minutes} min apart, "
                                "oldest first. 0 where there is no echo, the echo is below 5 dBZ, or the pixel is "
                                "outside radar coverage. Row 0 is the north edge."),
            },
            "coverage": {"shape": [1, 1, T, T], "description": "1 where the t0 frame is inside radar coverage, else 0."},
            "time": {
                "shape": [1, 4],
                "description": "[sin(a), cos(a), sin(b), cos(b)]; a = 2π·h/24 with h = UTC hours at t0 (fractional) + "
                               "longitude of the tile centre / 15; b = 2π·(day of year at t0, UTC)/365.25.",
            },
        },
        "output": {
            "probability": {
                "shape": [1, L * K, T, T],
                "description": "Channel lead·K + k: probability that reflectivity is ≥ thresholds_dbz[k] at "
                               "t0 + (lead+1)·slot_minutes.",
                "lead_minutes": [(l + 1) * minutes for l in range(L)],
                "thresholds_dbz": meta["thresholds_dbz"],
            }
        },
        "grid": {
            "crs": "EPSG:4326 (plain latitude/longitude)",
            "pixel_degrees": step,
            "size": T,
            "note": "Centre the tile on the user. Pixel (r, c) has its centre at "
                    "lat = north - (r + 0.5)·pixel_degrees, lon = west + (c + 0.5)·pixel_degrees.",
        },
        "frames": {
            "slot_minutes": minutes,
            "note": "Frame times are on the clock (:00, :10, ...). For each, use the radar time nearest the slot "
                    "(within 150 s) from the WMS GetCapabilities list.",
        },
        "radar_request": {
            "example": ("https://opengeo.ncep.noaa.gov/geoserver/conus/conus_bref_qcd/ows?SERVICE=WMS&VERSION=1.3.0"
                        "&REQUEST=GetMap&LAYERS=conus_bref_qcd&STYLES=&CRS=EPSG:4326"
                        f"&BBOX={{south}},{{west}},{{north}},{{east}}&WIDTH={T}&HEIGHT={T}"
                        "&FORMAT=image/png&TRANSPARENT=true&TIME={time}"),
            "note": "With CRS=EPSG:4326 in WMS 1.3.0 the BBOX order is lat,lon (south,west,north,east). "
                    "Turn each pixel's color into dBZ with the app's RadarPalette.dbz; transparent pixels are 0.",
        },
        "training": {"product": cfg["product"], "periods": {k: [str(x) for x in cfg.period(k)] for k in cfg["periods"]}},
    }


def run(cfg: Config, name: str) -> Path:
    import logging
    import warnings

    # coremltools logs that it can't load its Mac-only runtime and that this PyTorch is newer
    # than it was tested with; conversion works regardless, so keep the log readable.
    logging.getLogger("coremltools").setLevel(logging.ERROR)
    warnings.filterwarnings("ignore", category=FutureWarning, module="torch.jit")
    import coremltools as ct
    from coremltools.optimize.coreml import OpLinearQuantizerConfig, OptimizationConfig, linear_quantize_weights

    out = cfg.run_dir(name) / "export"
    out.mkdir(parents=True, exist_ok=True)
    model = load_model(cfg, name, torch.device("cpu")).float()
    meta = json.loads((cfg.run_dir(name) / "model.json").read_text())
    wrapper = ExportWrapper(model).eval()
    I, T = meta["n_inputs"], meta["tile"]

    # Sample inputs: real test tiles when the data is here, else synthetic ones.
    try:
        from .data import FixedSet, dbz_inputs, load_store
        store = load_store(cfg, load_stats=True)
        samples = store.fixed_samples("test", 8, seed=99)
        ds = FixedSet(store, samples)
        codes = torch.stack([ds[i][0][:I] for i in range(len(ds))])
        tfs = torch.stack([ds[i][1] for i in range(len(ds))])
        dbz, cov = dbz_inputs(codes)
    except (SystemExit, RuntimeError) as e:
        print(f"Using synthetic verification inputs ({e}).")
        g = torch.Generator().manual_seed(0)
        dbz = torch.where(torch.rand(8, I, T, T, generator=g) > 0.7, 5 + 45 * torch.rand(8, I, T, T, generator=g), 0.0)
        cov = torch.ones(8, 1, T, T)
        tfs = torch.rand(8, 4, generator=g) * 2 - 1
    with torch.no_grad():
        ref = wrapper(dbz, cov, tfs).numpy()
    np.savez_compressed(out / "verify.npz", dbz=dbz.numpy().astype(np.float32), coverage=cov.numpy().astype(np.float32),
                        time=tfs.numpy().astype(np.float32), probability=ref.astype(np.float32))

    traced = torch.jit.trace(wrapper, (dbz[:1], cov[:1], tfs[:1]))
    ml = ct.convert(
        traced,
        inputs=[ct.TensorType("dbz", shape=(1, I, T, T)), ct.TensorType("coverage", shape=(1, 1, T, T)),
                ct.TensorType("time", shape=(1, 4))],
        outputs=[ct.TensorType("probability")],
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.iOS17,
        compute_precision=ct.precision.FLOAT16,
    )
    if cfg["export"].get("weights", "int8") == "int8":
        ml = linear_quantize_weights(ml, OptimizationConfig(global_config=OpLinearQuantizerConfig(mode="linear_symmetric")))
    s = spec(cfg, meta)
    ml.short_description = "Rain probability for the next 2 hours from the last hour of NOAA MRMS radar."
    ml.input_description["dbz"] = s["inputs"]["dbz"]["description"]
    ml.input_description["coverage"] = s["inputs"]["coverage"]["description"]
    ml.input_description["time"] = s["inputs"]["time"]["description"]
    ml.output_description["probability"] = s["output"]["probability"]["description"]
    ml.user_defined_metadata["spec"] = json.dumps(s)
    pkg = out / "RadarCast.mlpackage"
    if pkg.exists():
        shutil.rmtree(pkg)
    ml.save(str(pkg))
    (out / "model_spec.json").write_text(json.dumps(s, indent=2))
    (out / "verify_on_mac.py").write_text(VERIFY_SCRIPT)
    size = sum(f.stat().st_size for f in pkg.rglob("*") if f.is_file())
    print(f"Saved {pkg} ({size / 1e6:.1f} MB), model_spec.json, verify.npz and verify_on_mac.py in {out}")
    return pkg

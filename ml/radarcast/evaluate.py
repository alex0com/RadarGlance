"""Scores the trained model on the test year against the no-ML forecasts and writes a report.

Output in runs/<name>/report/: report.html (open in a browser), metrics.json, and the
charts as PNG files.
"""

from __future__ import annotations

import base64
import datetime as dt
import io
import json
import time

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np
import torch

from .baselines import forecasts
from .config import Config
from .data import FixedSet, dbz_inputs, load_store, targets
from .grid import NO_COVERAGE, decode_dbz, threshold_code
from .metrics import Scores, center_crop
from .model import RadarCastUNet
from .train import device_and_dtype

METHODS = ["model", "advection_nbhd", "advection", "persistence"]
LABELS = {"model": "RadarCast model", "advection_nbhd": "Motion + neighbourhood (no ML)",
          "advection": "Motion only (no ML)", "persistence": "Radar stays as now"}
COLORS = {"model": "#1f6feb", "advection_nbhd": "#d97706", "advection": "#9ca3af", "persistence": "#6b7280"}


def load_model(cfg: Config, name: str, device) -> RadarCastUNet:
    path = cfg.run_dir(name) / "best.pt"
    if not path.exists():
        raise SystemExit(f"No trained model at {path}. Run the train stage first.")
    ck = torch.load(path, map_location=device, weights_only=False)
    m = ck["meta"]
    model = RadarCastUNet(m["n_inputs"], m["n_leads"], m["n_thresholds"], m["widths"]).to(device)
    model.load_state_dict(ck["model"])
    return model.eval()


def run(cfg: Config, name: str, samples: int | None = None, num_workers: int | None = None) -> dict:
    ec = cfg["evaluate"]
    device, amp_dtype = device_and_dtype()
    store = load_store(cfg)
    n = int(samples or ec["samples"])
    test = FixedSet(store, store.fixed_samples("test", n, seed=4321))
    loader = torch.utils.data.DataLoader(test, batch_size=int(ec["batch_size"]), shuffle=False,
                                         num_workers=cfg["train"]["num_workers"] if num_workers is None else num_workers)
    model = load_model(cfg, name, device)
    crop = ec.get("center_crop")
    L, K, I = cfg.n_leads, len(cfg.thresholds), cfg.n_inputs
    scores = {m: Scores(L, K) for m in METHODS}
    n_examples = int(ec.get("examples", 6))
    examples = []
    t0 = time.time()
    done = 0
    with torch.no_grad():
        for codes, tf in loader:
            inp, tgt = codes[:, :I], codes[:, I:]
            dbz, cov = dbz_inputs(inp.to(device))
            with torch.autocast(device.type, dtype=amp_dtype, enabled=amp_dtype is not None):
                s = model(dbz, cov, tf.to(device))
            p = RadarCastUNet.log_probs(s).exp()
            y, mask = targets(tgt.to(device), cfg.thresholds)
            scores["model"].update(center_crop(p, crop), center_crop(y, crop), center_crop(mask, crop))
            base = [forecasts(x.numpy(), L, cfg.thresholds) for x in inp]
            for m in METHODS[1:]:
                bp = torch.from_numpy(np.stack([b[m] for b in base])).to(device)
                scores[m].update(center_crop(bp, crop), center_crop(y, crop), center_crop(mask, crop))
            for j in range(len(inp)):
                rainy = ((tgt[j] >= threshold_code(cfg.thresholds[0])) & (tgt[j] != NO_COVERAGE)).float().mean()
                if len(examples) < n_examples and rainy > 0.05:
                    examples.append({"inp": inp[j].numpy(), "tgt": tgt[j].numpy(), "p": p[j].float().cpu().numpy(),
                                     "adv": base[j]["advection_nbhd"]})
            done += len(inp)
            print(f"evaluated {done}/{len(test)} samples", end="\r", flush=True)
    print(f"\nEvaluation took {(time.time() - t0) / 60:.1f} min.")

    summary = {m: scores[m].summary() for m in METHODS}
    result = {
        "run": name, "samples": len(test), "center_crop": crop, "thresholds_dbz": cfg.thresholds,
        "lead_minutes": [(l + 1) * cfg.slot_minutes for l in range(L)],
        "test_period": [str(d) for d in cfg.period("test")],
        "created": dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds"),
        "scores": summary,
    }
    out = cfg.run_dir(name) / "report"
    out.mkdir(parents=True, exist_ok=True)
    (out / "metrics.json").write_text(json.dumps(result, indent=1))
    write_report(result, examples, cfg, out)
    print(f"Report: {out / 'report.html'}")
    print_table(result)
    return result


def print_table(result: dict) -> None:
    leads = result["lead_minutes"]
    s = result["scores"]
    print("\nCSI at 20 dBZ (higher is better) and Brier score (lower is better):")
    print(f"{'lead':>6} " + " ".join(f"{m[:14]:>16}" for m in METHODS))
    for l, minutes in enumerate(leads):
        if minutes in (10, 30, 60, 90, 120):
            print(f"{minutes:>4}m " + " ".join(f"{s[m]['csi'][l][0]:7.3f}/{s[m]['brier'][l][0]:.4f}" for m in METHODS))


def _png(fig) -> tuple[bytes, str]:
    buf = io.BytesIO()
    fig.savefig(buf, format="png", dpi=110, bbox_inches="tight")
    plt.close(fig)
    data = buf.getvalue()
    return data, base64.b64encode(data).decode()


def write_report(result: dict, examples: list, cfg: Config, out) -> None:
    leads = result["lead_minutes"]
    s = result["scores"]
    th = result["thresholds_dbz"]
    images = []

    for metric, label, better in (("csi", "CSI (p ≥ 0.5)", "higher is better"), ("brier", "Brier score", "lower is better")):
        fig, axes = plt.subplots(1, len(th), figsize=(5 * len(th), 3.6), sharey=metric == "csi")
        for k, ax in enumerate(np.atleast_1d(axes)):
            for m in METHODS:
                ax.plot(leads, [s[m][metric][l][k] for l in range(len(leads))], marker="o", ms=3,
                        color=COLORS[m], label=LABELS[m], lw=2.2 if m == "model" else 1.4)
            ax.set_title(f"≥ {th[k]:g} dBZ")
            ax.set_xlabel("minutes ahead")
            ax.grid(alpha=0.3)
        np.atleast_1d(axes)[0].set_ylabel(f"{label} ({better})")
        np.atleast_1d(axes)[0].legend(fontsize=8)
        data, b64 = _png(fig)
        (out / f"{metric}.png").write_bytes(data)
        images.append((f"{label} by lead time", b64))

    rel = s["model"]["reliability"]
    fig, axes = plt.subplots(1, 3, figsize=(13, 3.8))
    for ax, minutes in zip(axes, (30, 60, 120)):
        if minutes not in leads:
            continue
        l = leads.index(minutes)
        for k in range(len(th)):
            n = np.array(rel["n"][l][k])
            ok = n > 100
            ax.plot(np.array(rel["forecast"][l][k])[ok], np.array(rel["observed"][l][k])[ok], marker="o",
                    label=f"≥ {th[k]:g} dBZ")
        ax.plot([0, 1], [0, 1], "k--", lw=0.8)
        ax.set_title(f"+{minutes} min")
        ax.set_xlabel("forecast probability")
        ax.set_aspect("equal")
        ax.grid(alpha=0.3)
    axes[0].set_ylabel("how often it rained")
    axes[0].legend(fontsize=8)
    data, b64 = _png(fig)
    (out / "reliability.png").write_bytes(data)
    images.append(("Reliability: on the dashed line, a forecast of 70% means rain 70% of the time", b64))

    for i, ex in enumerate(examples):
        cols = [(None, "now")] + [(l, f"+{(l + 1) * cfg.slot_minutes} min") for l in (2, 5, 11) if l < len(leads)]
        fig, axes = plt.subplots(3, len(cols), figsize=(3 * len(cols), 9))
        for c, (l, title) in enumerate(cols):
            truth = ex["inp"][-1] if l is None else ex["tgt"][l]
            axes[0, c].imshow(decode_dbz(truth), vmin=5, vmax=60, cmap="turbo")
            axes[0, c].set_title(("radar " if l is None else "actual ") + title, fontsize=9)
            if l is not None:
                axes[1, c].imshow(ex["p"][l, 0], vmin=0, vmax=1, cmap="Blues")
                axes[1, c].set_title(f"model P(≥{th[0]:g} dBZ) {title}", fontsize=9)
                axes[2, c].imshow(ex["adv"][l, 0], vmin=0, vmax=1, cmap="Oranges")
                axes[2, c].set_title(f"no-ML P(≥{th[0]:g} dBZ) {title}", fontsize=9)
        for ax in axes.ravel():
            ax.set_xticks([])
            ax.set_yticks([])
        axes[1, 0].axis("off")
        axes[2, 0].axis("off")
        data, b64 = _png(fig)
        (out / f"example_{i + 1}.png").write_bytes(data)
        images.append((f"Example {i + 1}", b64))

    rows = []
    for l, minutes in enumerate(leads):
        cells = "".join(f"<td>{s[m]['csi'][l][0]:.3f}</td>" for m in METHODS)
        cells += "".join(f"<td>{s[m]['brier'][l][0]:.4f}</td>" for m in METHODS)
        rows.append(f"<tr><td>+{minutes}</td>{cells}</tr>")
    head = "".join(f"<th>{LABELS[m]}</th>" for m in METHODS)
    html = f"""<!DOCTYPE html><html><head><meta charset="utf-8"><title>RadarCast report: {result['run']}</title>
<style>body{{font-family:-apple-system,system-ui,sans-serif;max-width:1200px;margin:24px auto;padding:0 16px;color:#111}}
table{{border-collapse:collapse;font-size:13px}}td,th{{border:1px solid #ddd;padding:4px 8px;text-align:right}}
img{{max-width:100%;margin:8px 0 24px}}h2{{margin-top:32px}}</style></head><body>
<h1>RadarCast test report: {result['run']}</h1>
<p>Test period {result['test_period'][0]} to {result['test_period'][1]} (never trained on), {result['samples']:,} tiles,
scored on the middle {result['center_crop']} × {result['center_crop']} pixels. Created {result['created']}.</p>
<p>The model is worth shipping if its CSI is clearly higher and its Brier score clearly lower than the best no-ML
forecast (motion + neighbourhood) at 30–120 minutes, and its reliability curves stay close to the diagonal.</p>
<h2>Light rain (≥ {th[0]:g} dBZ)</h2>
<table><tr><th rowspan=2>min</th><th colspan={len(METHODS)}>CSI (higher is better)</th><th colspan={len(METHODS)}>Brier (lower is better)</th></tr>
<tr>{head}{head}</tr>{''.join(rows)}</table>
{''.join(f'<h2>{t}</h2><img src="data:image/png;base64,{b}">' for t, b in images)}
</body></html>"""
    (out / "report.html").write_text(html)

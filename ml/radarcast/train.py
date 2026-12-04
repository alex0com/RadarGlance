"""Trains the model. Saves runs/<name>/last.pt every epoch and resumes from it.

Each step: take a batch of random tiles, add noise to the input dBZ (so the model
copes with the app's PNG-derived radar), predict P(rain above each threshold) at each
lead, and compare with what happened (binary cross-entropy over covered pixels).
The weights are also averaged over time (EMA); the averaged copy is the one validated,
kept as best.pt and exported.
"""

from __future__ import annotations

import csv
import json
import math
import sys
import time

import torch
import copy

from .config import Config
from .data import FixedSet, TrainStream, dbz_inputs, load_store, targets
from .metrics import Scores, center_crop
from .model import RadarCastUNet, masked_bce


def model_meta(cfg: Config) -> dict:
    return {
        "n_inputs": cfg.n_inputs,
        "n_leads": cfg.n_leads,
        "n_thresholds": len(cfg.thresholds),
        "thresholds_dbz": cfg.thresholds,
        "widths": list(cfg["train"]["widths"]),
        "tile": cfg.tile,
        "slot_minutes": cfg.slot_minutes,
        "grid_step_degrees": 0.01 * cfg["frames"]["stride"],
    }


def device_and_dtype():
    if torch.cuda.is_available():
        dev = torch.device("cuda")
        torch.backends.cudnn.benchmark = True
        torch.backends.cuda.matmul.allow_tf32 = True
        torch.backends.cudnn.allow_tf32 = True
        return dev, torch.bfloat16
    print("WARNING: no CUDA GPU found; training on the CPU will be very slow.")
    return torch.device("cpu"), None


def batch_to_device(batch, device, n_inputs):
    codes, tf = batch
    codes = codes.to(device, non_blocking=True)
    return codes[:, :n_inputs], codes[:, n_inputs:], tf.to(device, non_blocking=True)


@torch.no_grad()
def validate(model, loader, cfg: Config, device, amp_dtype, crop: int | None, max_batches: int | None = None):
    model.eval()
    scores = Scores(cfg.n_leads, len(cfg.thresholds))
    total, n = 0.0, 0
    for i, batch in enumerate(loader):
        if max_batches and i >= max_batches:
            break
        inp, tgt, tf = batch_to_device(batch, device, cfg.n_inputs)
        dbz, cov = dbz_inputs(inp)
        y, mask = targets(tgt, cfg.thresholds)
        with torch.autocast(device.type, dtype=amp_dtype, enabled=amp_dtype is not None):
            s = model(dbz, cov, tf)
        logp = RadarCastUNet.log_probs(s)
        total += float(masked_bce(logp, y, mask)) * len(inp)
        n += len(inp)
        scores.update(center_crop(logp.exp(), crop), center_crop(y, crop), center_crop(mask, crop))
    model.train()
    return total / max(n, 1), scores.summary()


class EMA:
    """Exponential moving average of the weights. Its memory starts short and grows to
    `decay`, so short runs aren't dominated by the untrained first steps."""

    def __init__(self, model: torch.nn.Module, decay: float):
        self.module = copy.deepcopy(model).eval()
        for p in self.module.parameters():
            p.requires_grad_(False)
        self.decay, self.n = decay, 0

    @torch.no_grad()
    def update(self, model: torch.nn.Module) -> None:
        d = min(self.decay, (1 + self.n) / (10 + self.n))
        torch._foreach_lerp_(list(self.module.parameters()), list(model.parameters()), 1 - d)
        self.n += 1

    def state_dict(self) -> dict:
        return {"module": self.module.state_dict(), "n": self.n}

    def load_state_dict(self, state: dict) -> None:
        self.module.load_state_dict(state["module"])
        self.n = state["n"]


def lr_lambda(warmup: int, total: int):
    def f(step):
        if step < warmup:
            return (step + 1) / warmup
        t = min(1.0, (step - warmup) / max(1, total - warmup))
        return 0.02 + 0.98 * 0.5 * (1 + math.cos(math.pi * t))
    return f


def run(cfg: Config, name: str, max_steps: int | None = None, compile_model: bool | None = None,
        num_workers: int | None = None) -> None:
    tc = cfg["train"]
    run_dir = cfg.run_dir(name)
    run_dir.mkdir(parents=True, exist_ok=True)
    seed = int(tc["seed"])
    torch.manual_seed(seed)
    device, amp_dtype = device_and_dtype()
    workers = tc["num_workers"] if num_workers is None else num_workers

    store = load_store(cfg)
    stream = TrainStream(store, seed)
    print(f"Training windows: {len(stream.cands):,}  (each with many possible tiles)")
    loader_kw = dict(batch_size=tc["batch_size"], num_workers=workers, pin_memory=device.type == "cuda",
                     prefetch_factor=4 if workers else None,
                     multiprocessing_context="fork" if workers and sys.platform == "linux" else None)

    val_loader = None
    if len(store.candidates("val")):
        val_set = FixedSet(store, store.fixed_samples("val", int(tc["val_samples"]), seed=1234))
        val_loader = torch.utils.data.DataLoader(val_set, shuffle=False, **loader_kw)
        print(f"Validation samples: {len(val_set):,}")
    else:
        print("No validation days in range; best.pt will follow the training loss.")

    meta = model_meta(cfg)
    (run_dir / "model.json").write_text(json.dumps(meta, indent=2))
    (run_dir / "config.json").write_text(json.dumps(cfg.raw, indent=2, default=str))
    model = RadarCastUNet(meta["n_inputs"], meta["n_leads"], meta["n_thresholds"], meta["widths"]).to(device)
    model = model.to(memory_format=torch.channels_last)
    print(f"Model parameters: {sum(p.numel() for p in model.parameters()) / 1e6:.1f} M")
    ema = EMA(model, float(tc["ema_decay"]))
    opt = torch.optim.AdamW(model.parameters(), lr=float(tc["lr"]), weight_decay=float(tc["weight_decay"]),
                            fused=device.type == "cuda")
    epochs, spe = int(tc["epochs"]), int(tc["steps_per_epoch"])
    total_steps = epochs * spe
    sched = torch.optim.lr_scheduler.LambdaLR(opt, lr_lambda(int(tc["warmup_steps"]), total_steps))

    step, start_epoch, best = 0, 0, float("inf")
    last = run_dir / "last.pt"
    if last.exists():
        ck = torch.load(last, map_location=device, weights_only=False)
        model.load_state_dict(ck["model"])
        ema.load_state_dict(ck["ema"])
        opt.load_state_dict(ck["opt"])
        sched.load_state_dict(ck["sched"])
        step, start_epoch, best = ck["step"], ck["epoch"], ck["best"]
        print(f"Resumed from epoch {start_epoch}, step {step}.")
    if start_epoch >= epochs:
        print("Training already finished; delete last.pt to train again.")
        return

    use_compile = (tc["compile"] if compile_model is None else compile_model) and device.type == "cuda"
    fwd = torch.compile(model) if use_compile else model
    lo_n, hi_n = (float(x) for x in tc["input_noise_dbz"])
    lo_f, hi_f = (float(x) for x in tc["input_floor_dbz"])
    crop = cfg["evaluate"].get("center_crop")
    log_path = run_dir / "metrics.csv"
    new_log = not log_path.exists()
    t_start = time.time()

    for epoch in range(start_epoch, epochs):
        if max_steps is not None and step >= max_steps:
            break
        stream.epoch = epoch  # workers are created per epoch, so each epoch draws new samples
        it = iter(torch.utils.data.DataLoader(stream, **loader_kw))
        model.train()
        t0, running, seen = time.time(), 0.0, 0
        for i in range(spe):
            if max_steps is not None and step >= max_steps:
                break
            inp, tgt, tf = batch_to_device(next(it), device, cfg.n_inputs)
            b = len(inp)
            noise = torch.empty(b, device=device).uniform_(lo_n, hi_n)
            floor = torch.empty(b, device=device).uniform_(lo_f, hi_f)
            dbz, cov = dbz_inputs(inp, noise, floor)
            y, mask = targets(tgt, cfg.thresholds)
            dbz = dbz.contiguous(memory_format=torch.channels_last)
            with torch.autocast(device.type, dtype=amp_dtype, enabled=amp_dtype is not None):
                s = fwd(dbz, cov, tf)
            loss = masked_bce(RadarCastUNet.log_probs(s), y, mask)
            opt.zero_grad(set_to_none=True)
            loss.backward()
            torch.nn.utils.clip_grad_norm_(model.parameters(), 1.0)
            opt.step()
            sched.step()
            ema.update(model)
            step += 1
            running += loss.item() if i % 10 == 0 else 0.0
            seen += b
            if (i + 1) % 100 == 0 or i == 0:
                el = time.time() - t0
                rate = seen / max(el, 1e-6)
                left = (total_steps - step) * tc["batch_size"] / max(rate, 1e-6)
                print(f"epoch {epoch + 1}/{epochs} step {i + 1}/{spe} loss {loss.item():.4f} "
                      f"lr {sched.get_last_lr()[0]:.2e} {rate:.0f} samples/s, about {left / 3600:.1f} h left",
                      flush=True)
        del it
        train_loss = running / max(1, math.ceil(min(spe, i + 1) / 10))

        if val_loader is not None:
            val_loss, summ = validate(ema.module, val_loader, cfg, device, amp_dtype, crop)
        else:
            val_loss, summ = train_loss, None
        improved = val_loss < best
        best = min(best, val_loss)
        state = {"model": model.state_dict(), "ema": ema.state_dict(), "opt": opt.state_dict(),
                 "sched": sched.state_dict(), "step": step, "epoch": epoch + 1, "best": best, "meta": meta}
        torch.save(state, run_dir / "last.pt.tmp")
        (run_dir / "last.pt.tmp").replace(last)
        if improved:
            torch.save({"model": ema.module.state_dict(), "meta": meta, "epoch": epoch + 1, "val_loss": val_loss},
                       run_dir / "best.pt")

        row = {"epoch": epoch + 1, "step": step, "train_loss": round(train_loss, 5), "val_loss": round(val_loss, 5),
               "minutes": round((time.time() - t_start) / 60, 1)}
        if summ:
            for lead in (2, 5, 11):  # +30, +60, +120 min
                if lead < cfg.n_leads:
                    m = (lead + 1) * cfg.slot_minutes
                    row[f"csi20_{m}min"] = round(summ["csi"][lead][0], 4)
                    row[f"brier20_{m}min"] = round(summ["brier"][lead][0], 5)
        with open(log_path, "a", newline="") as f:
            w = csv.DictWriter(f, fieldnames=list(row))
            if new_log:
                w.writeheader()
                new_log = False
            w.writerow(row)
        print(f"== epoch {epoch + 1}: train {train_loss:.4f} val {val_loss:.4f}"
              f"{' (best)' if improved else ''} | " + ", ".join(f"{k} {v}" for k, v in row.items() if "csi" in k),
              flush=True)
        if max_steps is not None and step >= max_steps:
            break
    print(f"Done. Best weights: {run_dir / 'best.pt'}")

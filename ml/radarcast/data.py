"""Reads tiles from the ingested frames and chooses training and test samples.

A sample is a time `t0` (a slot index across all days) and a tile position. Its inputs
are the frames t0-50 min ... t0 and its targets are t0+10 ... t0+120 min, all inside the
same split. Tiles are chosen with more weight where it is raining *at t0*, so the
choice depends only on the inputs: the model still learns honest probabilities of what
comes next, while seeing far fewer empty tiles.
"""

from __future__ import annotations

import datetime as dt
import hashlib
import json
import math
from collections import OrderedDict

import numpy as np
import torch

from .config import Config
from .grid import BLOCK, Grid, from_blocks, threshold_code
from .ingest import day_paths

SPLITS = ("train", "val", "test")


class FrameStore:
    def __init__(self, cfg: Config, load_stats: bool = True):
        self.cfg = cfg
        self.grid = Grid(cfg["frames"]["stride"])
        self.dates = cfg.all_dates()
        self.spd = cfg.slots_per_day
        n = len(self.dates) * self.spd
        self.valid = np.zeros(n, bool)
        self.split = np.full(n, -1, np.int8)
        self.shape = None
        for day in self.dates:  # block layout from the files (the self-test uses a small grid)
            p = day_paths(cfg, day)
            if p["meta"].exists():
                self.shape = np.load(p["frames"], mmap_mode="r").shape
                break
        by, bx = self.shape[1:3] if self.shape else (self.grid.blocks_y, self.grid.blocks_x)
        self.stats = np.zeros((n, 2, by, bx), np.float16) if load_stats else None
        for i, day in enumerate(self.dates):
            s = self.cfg.split_of(day)
            if s is not None:
                self.split[i * self.spd:(i + 1) * self.spd] = SPLITS.index(s)
            p = day_paths(cfg, day)
            if not p["meta"].exists():
                continue
            meta = json.loads(p["meta"].read_text())
            self.valid[i * self.spd:(i + 1) * self.spd] = meta["valid"]
            if load_stats:
                self.stats[i * self.spd:(i + 1) * self.spd] = np.load(p["stats"])
        self._open: OrderedDict[int, np.ndarray] = OrderedDict()

    # Reading ----------------------------------------------------------------

    def _frames(self, day_index: int) -> np.ndarray:
        mm = self._open.get(day_index)
        if mm is None:
            mm = np.load(day_paths(self.cfg, self.dates[day_index])["frames"], mmap_mode="r")
            self._open[day_index] = mm
            if len(self._open) > 48:  # stay well under the open-file limit
                self._open.popitem(last=False)
        else:
            self._open.move_to_end(day_index)
        return mm

    def tile(self, g: int, by: int, bx: int, nb: int) -> np.ndarray:
        """Frame `g` (global slot), blocks [by, by+nb) x [bx, bx+nb), as (nb*64, nb*64) uint8."""
        mm = self._frames(g // self.spd)
        return from_blocks(np.asarray(mm[g % self.spd, by:by + nb, bx:bx + nb]))

    def window(self, g: int, by: int, bx: int, nb: int) -> np.ndarray:
        """Inputs and targets around t0 = g: (inputs + leads, H, W) uint8."""
        i, l = self.cfg.n_inputs, self.cfg.n_leads
        return np.stack([self.tile(k, by, bx, nb) for k in range(g - i + 1, g + l + 1)])

    def time(self, g: int) -> dt.datetime:
        start = dt.datetime.combine(self.dates[0], dt.time(), dt.timezone.utc)
        return start + dt.timedelta(minutes=g * self.cfg.slot_minutes)

    def time_features(self, g: int, by: int, bx: int, nb: int) -> np.ndarray:
        center_col = (bx * BLOCK) + nb * BLOCK / 2
        return time_features(self.time(g), self.grid.lon(center_col))

    # Sampling ---------------------------------------------------------------

    def candidates(self, split: str) -> np.ndarray:
        """Every t0 whose whole window is downloaded and inside `split`."""
        i, l = self.cfg.n_inputs, self.cfg.n_leads
        ok = self.valid & (self.split == SPLITS.index(split))
        c = np.concatenate([[0], np.cumsum(ok)])
        n = len(ok)
        g = np.arange(i - 1, n - l)
        full = (c[g + l + 1] - c[g - i + 1]) == (i + l)
        return g[full]

    def tile_weights(self, g: int, nb: int) -> np.ndarray | None:
        """Weight of each tile position (by, bx) at t0 = g, from the rain in frame g."""
        rain, cov = self.stats[g].astype(np.float32)
        rain_t, cov_t = _box_mean(rain, nb), _box_mean(cov, nb)
        floor = float(self.cfg["sampling"]["rain_floor"])
        w = (floor + rain_t) * (cov_t >= float(self.cfg["sampling"]["min_coverage"]))
        s = w.sum()
        return w / s if s > 0 else None

    def sample(self, rng: np.random.Generator, cands: np.ndarray, nb: int) -> tuple[int, int, int]:
        for _ in range(100):
            g = int(cands[rng.integers(len(cands))])
            w = self.tile_weights(g, nb)
            if w is None:
                continue
            flat = rng.choice(w.size, p=w.ravel())
            by, bx = np.unravel_index(flat, w.shape)
            return g, int(by), int(bx)
        raise RuntimeError("no usable tiles; is the data downloaded?")

    def fixed_samples(self, split: str, n: int, seed: int) -> np.ndarray:
        """A reproducible list of (t0, by, bx), cached on disk."""
        key = json.dumps([self.cfg.raw["periods"], self.cfg.raw.get("val_every_nth_week"), self.cfg.raw["frames"],
                          self.cfg.raw["sampling"], self.cfg.tile, self.cfg.thresholds], sort_keys=True, default=str)
        tag = hashlib.sha1(key.encode()).hexdigest()[:8]
        path = self.cfg.data_dir / "index" / f"{split}_{n}_{seed}_{tag}.npy"
        if path.exists():
            return np.load(path)
        cands = self.candidates(split)
        if len(cands) == 0:
            raise RuntimeError(f"no complete windows in the {split} split")
        rng = np.random.default_rng(seed)
        nb = self.cfg.tile // BLOCK
        out = np.array([self.sample(rng, cands, nb) for _ in range(n)], np.int64)
        path.parent.mkdir(parents=True, exist_ok=True)
        np.save(path, out)
        return out


def _box_mean(a: np.ndarray, n: int) -> np.ndarray:
    """Mean over every n x n window (valid positions only)."""
    c = np.pad(a.cumsum(0).cumsum(1), ((1, 0), (1, 0)))
    s = c[n:, n:] - c[:-n, n:] - c[n:, :-n] + c[:-n, :-n]
    return s / (n * n)


def time_features(t: dt.datetime, lon: float) -> np.ndarray:
    """sin/cos of local solar hour and of day of year (storms follow both)."""
    hours = t.hour + t.minute / 60 + lon / 15
    doy = t.timetuple().tm_yday
    a, b = 2 * math.pi * hours / 24, 2 * math.pi * doy / 365.25
    return np.array([math.sin(a), math.cos(a), math.sin(b), math.cos(b)], np.float32)


# Datasets -------------------------------------------------------------------

class TrainStream(torch.utils.data.IterableDataset):
    """Endless random samples from the training split."""

    def __init__(self, store: FrameStore, seed: int):
        self.store, self.seed = store, seed
        self.cands = store.candidates("train")
        self.nb = store.cfg.tile // BLOCK
        self.epoch = 0
        if len(self.cands) == 0:
            raise RuntimeError("no complete windows in the train split")

    def __iter__(self):
        info = torch.utils.data.get_worker_info()
        wid = info.id if info else 0
        rng = np.random.default_rng([self.seed, self.epoch, wid])
        while True:
            g, by, bx = self.store.sample(rng, self.cands, self.nb)
            yield (torch.from_numpy(self.store.window(g, by, bx, self.nb)),
                   torch.from_numpy(self.store.time_features(g, by, bx, self.nb)))


class FixedSet(torch.utils.data.Dataset):
    def __init__(self, store: FrameStore, samples: np.ndarray):
        self.store, self.samples = store, samples
        self.nb = store.cfg.tile // BLOCK

    def __len__(self):
        return len(self.samples)

    def __getitem__(self, i):
        g, by, bx = (int(v) for v in self.samples[i])
        return (torch.from_numpy(self.store.window(g, by, bx, self.nb)),
                torch.from_numpy(self.store.time_features(g, by, bx, self.nb)))


# Model inputs and targets (run on the GPU) ----------------------------------

def decode_codes(codes: torch.Tensor) -> tuple[torch.Tensor, torch.Tensor, torch.Tensor]:
    """uint8 codes -> (dBZ, echo mask, coverage mask)."""
    c = codes.float()
    covered = codes != 255
    echo = covered & (codes != 0)
    return 5.0 + (c - 1) / 2, echo, covered


def dbz_inputs(codes: torch.Tensor, noise=None, floor=None, generator=None):
    """Input frames as the exported model receives them: dBZ, or 0 for no echo.

    noise, floor: optional per-sample tensors (B,) for training augmentation.
    """
    dbz, echo, covered = decode_codes(codes)
    if noise is not None:
        dbz = dbz + torch.randn(dbz.shape, device=dbz.device, generator=generator) * noise.view(-1, 1, 1, 1)
        dbz = torch.round(dbz * 2) / 2
    if floor is not None:
        echo = echo & (dbz >= floor.view(-1, 1, 1, 1))
    else:
        echo = echo & (dbz >= 5.0)
    return torch.where(echo, dbz, torch.zeros_like(dbz)), covered[:, -1:].float()


def targets(codes: torch.Tensor, thresholds: list[float]) -> tuple[torch.Tensor, torch.Tensor]:
    """(B, L, H, W) codes -> targets (B, L, K, H, W) and mask (B, L, 1, H, W)."""
    covered = codes != 255
    t = torch.stack([(codes >= threshold_code(x)) & covered for x in thresholds], 2).float()
    return t, covered.unsqueeze(2).float()


def load_store(cfg: Config, load_stats: bool = True) -> FrameStore:
    store = FrameStore(cfg, load_stats)
    if store.shape is None:
        raise SystemExit(f"No ingested frames in {cfg.frames_dir}. Run the ingest stage first.")
    return store

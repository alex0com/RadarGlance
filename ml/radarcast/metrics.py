"""Forecast scores per lead time and threshold.

Brier score: mean squared error of the probability (lower is better; 0 is perfect).
CSI (critical success index): hits / (hits + misses + false alarms) for "rain" when the
probability is at least 0.5 (higher is better; 1 is perfect).
Reliability: when the forecast says p, how often it actually rained.
"""

from __future__ import annotations

import numpy as np
import torch

BINS = 10


class Scores:
    def __init__(self, n_leads: int, n_thresholds: int):
        shape = (n_leads, n_thresholds)
        self.brier = np.zeros(shape)
        self.count = np.zeros(shape)
        self.hits = np.zeros(shape)
        self.misses = np.zeros(shape)
        self.false = np.zeros(shape)
        self.base = np.zeros(shape)  # observed rain pixels
        self.rel_n = np.zeros(shape + (BINS,))
        self.rel_obs = np.zeros(shape + (BINS,))
        self.rel_p = np.zeros(shape + (BINS,))

    @torch.no_grad()
    def update(self, p: torch.Tensor, y: torch.Tensor, mask: torch.Tensor) -> None:
        """p, y: (B, L, K, H, W); mask: (B, L, 1, H, W)."""
        p, y = p.float(), y.float()
        m = mask.float().expand_as(p)
        dims = (0, 3, 4)
        self.brier += (((p - y) ** 2) * m).sum(dims).cpu().numpy()
        self.count += m.sum(dims).cpu().numpy()
        f = (p >= 0.5).float()
        self.hits += (f * y * m).sum(dims).cpu().numpy()
        self.misses += ((1 - f) * y * m).sum(dims).cpu().numpy()
        self.false += (f * (1 - y) * m).sum(dims).cpu().numpy()
        self.base += (y * m).sum(dims).cpu().numpy()
        b = (p * BINS).long().clamp(0, BINS - 1)
        l, k = p.shape[1], p.shape[2]
        offset = (torch.arange(l * k, device=p.device).view(1, l, k, 1, 1) * BINS)
        idx = (b + offset)[m > 0]
        self.rel_n += torch.bincount(idx, minlength=l * k * BINS).view(l, k, BINS).cpu().numpy()
        self.rel_obs += torch.bincount(idx, weights=y[m > 0], minlength=l * k * BINS).view(l, k, BINS).cpu().numpy()
        self.rel_p += torch.bincount(idx, weights=p[m > 0], minlength=l * k * BINS).view(l, k, BINS).cpu().numpy()

    def summary(self) -> dict:
        n = np.maximum(self.count, 1)
        return {
            "brier": (self.brier / n).tolist(),
            "csi": (self.hits / np.maximum(self.hits + self.misses + self.false, 1)).tolist(),
            "pod": (self.hits / np.maximum(self.hits + self.misses, 1)).tolist(),
            "far": (self.false / np.maximum(self.hits + self.false, 1)).tolist(),
            "bias": ((self.hits + self.false) / np.maximum(self.hits + self.misses, 1)).tolist(),
            "rain_fraction": (self.base / n).tolist(),
            "reliability": {
                "n": self.rel_n.tolist(),
                "observed": (self.rel_obs / np.maximum(self.rel_n, 1)).tolist(),
                "forecast": (self.rel_p / np.maximum(self.rel_n, 1)).tolist(),
            },
        }


def center_crop(x: torch.Tensor, size: int | None) -> torch.Tensor:
    if not size or size >= x.shape[-1]:
        return x
    h, w = x.shape[-2:]
    t, l = (h - size) // 2, (w - size) // 2
    return x[..., t:t + size, l:l + size]

"""A U-Net that turns the last hour of radar into rain probabilities for the next two hours.

Inputs (the same tensors the phone passes to the Core ML model):
    dbz       (B, inputs, H, W)  reflectivity in dBZ, oldest first; 0 where no echo
    coverage  (B, 1, H, W)       1 inside radar coverage at t0, else 0
    time      (B, 4)             sin/cos of local solar hour, sin/cos of day of year
Output:
    probability (B, leads * thresholds, H, W), lead-major: channel = lead * K + threshold,
    for P(dBZ >= threshold) at t0 + (lead + 1) * 10 min.

The thresholds are chained (P(>=30) = P(>=20) * P(>=30 | >=20)), so a heavier threshold
never gets a higher probability than a lighter one.
"""

from __future__ import annotations

import torch
import torch.nn as nn
import torch.nn.functional as F


def _groups(ch: int) -> int:
    for g in (8, 4, 2, 1):
        if ch % g == 0:
            return g
    return 1


class Block(nn.Module):
    def __init__(self, cin: int, cout: int):
        super().__init__()
        self.body = nn.Sequential(
            nn.Conv2d(cin, cout, 3, padding=1, bias=False), nn.GroupNorm(_groups(cout), cout), nn.SiLU(),
            nn.Conv2d(cout, cout, 3, padding=1, bias=False), nn.GroupNorm(_groups(cout), cout), nn.SiLU(),
        )
        self.skip = nn.Conv2d(cin, cout, 1) if cin != cout else nn.Identity()

    def forward(self, x):
        return self.body(x) + self.skip(x)


class RadarCastUNet(nn.Module):
    def __init__(self, n_inputs: int, n_leads: int, n_thresholds: int, widths: list[int]):
        super().__init__()
        self.n_inputs, self.n_leads, self.n_thresholds = n_inputs, n_leads, n_thresholds
        self.widths = list(widths)
        self.stem = Block(n_inputs + 1 + 4, widths[0])
        self.down = nn.ModuleList()
        for a, b in zip(widths, widths[1:]):
            self.down.append(nn.Sequential(nn.Conv2d(a, b, 3, stride=2, padding=1), Block(b, b)))
        self.mid = Block(widths[-1], widths[-1])
        self.up = nn.ModuleList()
        for a, b in zip(reversed(widths[1:]), reversed(widths[:-1])):
            self.up.append(Block(a + b, b))
        self.head = nn.Conv2d(widths[0], n_leads * n_thresholds, 1)

    @property
    def multiple(self) -> int:
        return 2 ** (len(self.widths) - 1)

    def features(self, dbz, coverage, time):
        # Written without reading tensor sizes, so it traces to a static Core ML graph.
        x = dbz.clamp(0, 75) / 60
        t = time[:, :, None, None] * torch.ones_like(coverage)
        return torch.cat([x, coverage, t], 1)

    def forward(self, dbz, coverage, time):
        """Raw scores (B, leads, thresholds, H, W); see log_probs."""
        x = self.stem(self.features(dbz, coverage, time))
        skips = [x]
        for d in self.down:
            x = d(x)
            skips.append(x)
        x = self.mid(skips.pop())
        for u in self.up:
            s = skips.pop()
            x = F.interpolate(x, scale_factor=2.0, mode="bilinear", align_corners=False)
            x = u(torch.cat([x, s], 1))
        return self.head(x).unflatten(1, (self.n_leads, self.n_thresholds))

    @staticmethod
    def log_probs(scores):
        return torch.cumsum(F.logsigmoid(scores.float()), dim=2)

    def probs(self, dbz, coverage, time):
        return self.log_probs(self(dbz, coverage, time)).exp()


def log1mexp(x):
    """log(1 - exp(x)) for x < 0, accurate everywhere."""
    x = x.clamp(max=-1e-7)
    return torch.where(x > -0.6931, torch.log(-torch.expm1(x)), torch.log1p(-torch.exp(x)))


def masked_bce(logp, target, mask):
    """Binary cross-entropy from log-probabilities, averaged over covered pixels."""
    loss = -(target * logp + (1 - target) * log1mexp(logp))
    return (loss * mask).sum() / (mask.sum() * logp.shape[2]).clamp(min=1)


class ExportWrapper(nn.Module):
    """What goes into Core ML: probabilities as (1, leads * thresholds, H, W)."""

    def __init__(self, model: RadarCastUNet):
        super().__init__()
        self.model = model

    def forward(self, dbz, coverage, time):
        # Same as exp(log_probs), in ops Core ML supports: a product of sigmoids.
        s = torch.sigmoid(self.model(dbz, coverage, time))
        chain = [s[:, :, 0]]
        for k in range(1, s.shape[2]):
            chain.append(chain[-1] * s[:, :, k])
        return torch.stack(chain, 2).flatten(1, 2)


def build(cfg_or_dict) -> RadarCastUNet:
    c = cfg_or_dict
    return RadarCastUNet(c["n_inputs"], c["n_leads"], c["n_thresholds"], c["widths"])

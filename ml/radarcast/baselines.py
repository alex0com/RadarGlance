"""Forecasts without ML, for the model to beat.

persistence      the radar stays as it is now.
advection        rain keeps moving the way it moved over the last 10 minutes (optical
                 flow, like the phone could do with Apple's Vision framework).
advection_nbhd   advection, turned into a probability by the share of nearby pixels
                 above the threshold; the neighbourhood grows with the lead time.
"""

from __future__ import annotations

import cv2
import numpy as np

from .grid import NO_COVERAGE, NO_ECHO, threshold_code

_dis = None


def _flow(prev: np.ndarray, now: np.ndarray) -> np.ndarray:
    """Pixel motion from prev to now (H, W, 2), from codes."""
    global _dis
    if _dis is None:
        _dis = cv2.DISOpticalFlow_create(cv2.DISOPTICAL_FLOW_PRESET_MEDIUM)
    def img(c):
        c = c.copy()
        c[c == NO_COVERAGE] = NO_ECHO
        return np.clip(c.astype(np.int32), 0, 254).astype(np.uint8)
    return _dis.calc(img(prev), img(now), None)


def advect(codes_in: np.ndarray, n_leads: int) -> np.ndarray:
    """codes_in: (inputs, H, W) -> (leads, H, W) codes moved along the latest motion."""
    now = codes_in[-1]
    flows = [_flow(codes_in[i - 1], codes_in[i]) for i in range(max(1, len(codes_in) - 3), len(codes_in))]
    f = np.mean(flows, axis=0)  # average the last few motions for stability
    h, w = now.shape
    gx, gy = np.meshgrid(np.arange(w, dtype=np.float32), np.arange(h, dtype=np.float32))
    out = np.empty((n_leads, h, w), np.uint8)
    for k in range(1, n_leads + 1):
        out[k - 1] = cv2.remap(now, gx - k * f[..., 0], gy - k * f[..., 1], cv2.INTER_NEAREST,
                               borderMode=cv2.BORDER_CONSTANT, borderValue=NO_ECHO)
    return out


def exceed(codes: np.ndarray, thresholds: list[float]) -> np.ndarray:
    """(L, H, W) codes -> (L, K, H, W) 0/1."""
    ok = codes != NO_COVERAGE
    return np.stack([(codes >= threshold_code(t)) & ok for t in thresholds], 1).astype(np.float32)


def neighbourhood(binary: np.ndarray, base_radius: int = 2, growth: float = 1.0) -> np.ndarray:
    """(L, K, H, W) 0/1 -> fraction above threshold in a window that widens with lead."""
    out = np.empty_like(binary)
    for l in range(binary.shape[0]):
        r = int(round(base_radius + growth * (l + 1)))
        for k in range(binary.shape[1]):
            out[l, k] = cv2.blur(binary[l, k], (2 * r + 1, 2 * r + 1), borderType=cv2.BORDER_CONSTANT)
    return out


def forecasts(codes_in: np.ndarray, n_leads: int, thresholds: list[float]) -> dict[str, np.ndarray]:
    pers = exceed(np.repeat(codes_in[-1:], n_leads, 0), thresholds)
    adv = exceed(advect(codes_in, n_leads), thresholds)
    return {"persistence": pers, "advection": adv, "advection_nbhd": neighbourhood(adv)}

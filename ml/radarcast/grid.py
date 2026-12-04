"""The frame grid, how radar values are stored, and the on-disk block layout.

MRMS CONUS is a 7000 x 3500 lat/lon grid at 0.01°, north row first, centred on
54.995°N, -129.995°E for its first pixel. We keep every `stride`-th pixel (0.02° by
default, about 2 km), which is also what a WMS GetMap at that resolution returns.

Each pixel is one byte:
    0        no echo (or below MIN_DBZ)
    1..254   dBZ = MIN_DBZ + (code - 1) / 2   (0.5 dBZ steps, as MRMS and the app's palette)
    255      outside radar coverage

Frames are stored as 64 x 64 blocks (4096 bytes, one memory page), so reading a tile
touches only the pages it needs: array shape (slots, blocks_y, blocks_x, 64, 64).
"""

from __future__ import annotations

import numpy as np

MRMS_ROWS, MRMS_COLS = 3500, 7000
MRMS_LAT0, MRMS_LON0, MRMS_STEP = 54.995, -129.995, 0.01

MIN_DBZ = 5.0
NO_ECHO, NO_COVERAGE = 0, 255
BLOCK = 64


class Grid:
    def __init__(self, stride: int = 2):
        self.stride = stride
        self.step = MRMS_STEP * stride
        self.rows = -(-MRMS_ROWS // stride)
        self.cols = -(-MRMS_COLS // stride)
        self.blocks_y = -(-self.rows // BLOCK)
        self.blocks_x = -(-self.cols // BLOCK)
        self.lat0, self.lon0 = MRMS_LAT0, MRMS_LON0

    @property
    def padded_shape(self) -> tuple[int, int]:
        return self.blocks_y * BLOCK, self.blocks_x * BLOCK

    def lat(self, row: float) -> float:
        return self.lat0 - self.step * row

    def lon(self, col: float) -> float:
        return self.lon0 + self.step * col

    def row(self, lat: float) -> float:
        return (self.lat0 - lat) / self.step

    def col(self, lon: float) -> float:
        return (lon - self.lon0) / self.step

    def from_mrms(self, values: np.ndarray) -> np.ndarray:
        """MRMS values (3500 x 7000 floats) -> padded, encoded frame (uint8)."""
        v = values.reshape(MRMS_ROWS, MRMS_COLS)[:: self.stride, :: self.stride]
        out = np.full(self.padded_shape, NO_COVERAGE, np.uint8)
        out[: v.shape[0], : v.shape[1]] = encode_dbz(v)
        return out


def encode_dbz(v: np.ndarray) -> np.ndarray:
    """MRMS reflectivity -> codes. MRMS uses -999 for no coverage and -99 for no echo."""
    v = np.asarray(v, np.float32)
    code = np.clip(np.rint((v - MIN_DBZ) * 2) + 1, 1, 254).astype(np.uint8)
    code[v < MIN_DBZ] = NO_ECHO
    code[(v <= -500) | (v > 500) | ~np.isfinite(v)] = NO_COVERAGE
    return code


def decode_dbz(code: np.ndarray) -> np.ndarray:
    """Codes -> dBZ, with NaN for no echo and no coverage."""
    code = np.asarray(code)
    out = MIN_DBZ + (code.astype(np.float32) - 1) / 2
    out[(code == NO_ECHO) | (code == NO_COVERAGE)] = np.nan
    return out


def threshold_code(dbz: float) -> int:
    """Smallest code at or above `dbz`."""
    return int(np.clip(np.ceil((dbz - MIN_DBZ) * 2) + 1, 1, 254))


def to_blocks(frame: np.ndarray) -> np.ndarray:
    """(H, W) -> (H/64, W/64, 64, 64)."""
    h, w = frame.shape
    return frame.reshape(h // BLOCK, BLOCK, w // BLOCK, BLOCK).transpose(0, 2, 1, 3)


def from_blocks(blocks: np.ndarray) -> np.ndarray:
    """(..., by, bx, 64, 64) -> (..., by*64, bx*64)."""
    *lead, by, bx, _, _ = blocks.shape
    return blocks.swapaxes(-3, -2).reshape(*lead, by * BLOCK, bx * BLOCK)


def block_stats(blocks: np.ndarray, rain_code: int) -> np.ndarray:
    """Per block: fraction of pixels with rain (>= rain_code) and fraction covered.

    blocks: (by, bx, 64, 64) -> (2, by, bx) float16.
    """
    covered = blocks != NO_COVERAGE
    rain = covered & (blocks >= rain_code)
    return np.stack([rain.mean(axis=(-1, -2)), covered.mean(axis=(-1, -2))]).astype(np.float16)

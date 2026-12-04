"""Loads config.yaml and answers questions about dates, splits and paths."""

from __future__ import annotations

import copy
import datetime as dt
from dataclasses import dataclass
from pathlib import Path

import yaml


def _merge(base: dict, override: dict) -> dict:
    out = copy.deepcopy(base)
    for key, value in override.items():
        if isinstance(value, dict) and isinstance(out.get(key), dict):
            out[key] = _merge(out[key], value)
        else:
            out[key] = value
    return out


def _load_raw(path: Path) -> dict:
    raw = yaml.safe_load(path.read_text()) or {}
    base = raw.pop("base", None)
    if base:
        raw = _merge(_load_raw((path.parent / base).resolve()), raw)
    return raw


def _date(value) -> dt.date:
    return value if isinstance(value, dt.date) else dt.date.fromisoformat(str(value))


@dataclass
class Config:
    raw: dict
    path: Path

    @classmethod
    def load(cls, path: str | Path, overrides: dict | None = None) -> "Config":
        path = Path(path).resolve()
        raw = _load_raw(path)
        if overrides:
            raw = _merge(raw, overrides)
        return cls(raw, path)

    def __getitem__(self, key):
        return self.raw[key]

    # Paths ------------------------------------------------------------------

    @property
    def data_dir(self) -> Path:
        p = Path(self.raw["data_dir"])
        return p if p.is_absolute() else (self.path.parent / p).resolve()

    @property
    def frames_dir(self) -> Path:
        return self.data_dir / "frames"

    @property
    def runs_dir(self) -> Path:
        return self.data_dir / "runs"

    def run_dir(self, name: str) -> Path:
        return self.runs_dir / name

    # Frames -----------------------------------------------------------------

    @property
    def slot_minutes(self) -> int:
        return int(self.raw["frames"]["slot_minutes"])

    @property
    def slots_per_day(self) -> int:
        return 24 * 60 // self.slot_minutes

    @property
    def n_inputs(self) -> int:
        return int(self.raw["frames"]["inputs"])

    @property
    def n_leads(self) -> int:
        return int(self.raw["frames"]["leads"])

    @property
    def thresholds(self) -> list[float]:
        t = [float(x) for x in self.raw["thresholds_dbz"]]
        if any(b <= a for a, b in zip(t, t[1:])):
            raise ValueError("thresholds_dbz must increase")
        return t

    @property
    def tile(self) -> int:
        t = int(self.raw["tile"])
        if t % 64:
            raise ValueError("tile must be a multiple of 64")
        return t

    # Dates and splits -------------------------------------------------------

    def period(self, name: str) -> tuple[dt.date, dt.date]:
        a, b = self.raw["periods"][name]
        return _date(a), _date(b)

    def all_dates(self) -> list[dt.date]:
        """Every date in any period, oldest first, without gaps between periods."""
        starts, ends = zip(*(self.period(n) for n in self.raw["periods"]))
        first, last = min(starts), max(ends)
        return [first + dt.timedelta(days=i) for i in range((last - first).days + 1)]

    def split_of(self, day: dt.date) -> str | None:
        """'train', 'val', 'test' or None (a gap between periods)."""
        for name in self.raw["periods"]:
            a, b = self.period(name)
            if a <= day <= b:
                if name == "train":
                    n = int(self.raw.get("val_every_nth_week", 0))
                    if n and day.isocalendar().week % n == 0:
                        return "val"
                return name
        return None

"""Health index: how far each window is from healthy behaviour at the same fan speed.

Fitted on healthy windows only, so it works before any fan has failed. For each speed band it
stores the median and spread of each chosen feature; a window's score is the root-mean-square of
its z-scores against the healthy band at its speed. About 1 = like the healthy runs; larger =
further away. Amplitude features (names ending in _mg) are compared on a log scale, since
vibration changes by factors rather than fixed amounts.

Over a run to failure this score is the degradation trend that RUL is estimated from.
"""
from __future__ import annotations

import fnmatch
import warnings

import numpy as np
import pandas as pd

# nanmedian/nanmean warn on all-NaN columns (e.g. a feature missing at one speed); NaN is the answer
warnings.filterwarnings("ignore", message="(All-NaN slice|Mean of empty slice)", category=RuntimeWarning)


class HealthIndex:
    """features: column names. speed_bin_rpm: width of the speed bands. min_rel_spread: the smallest
    healthy spread allowed, as a fraction. min_spread: smallest spread in the feature's own unit for
    non-amplitude features, by name pattern (e.g. {"tc_rise_*": 0.5} for 0.5 degC). log_offset_mg:
    added to amplitudes before taking the log, so changes far below the noise level (e.g. 0.2 to
    0.8 mg) do not count as big changes."""

    def __init__(self, features: list[str], speed_bin_rpm: float = 50.0, min_rel_spread: float = 0.10,
                 min_spread: dict | None = None, log_offset_mg: float = 0.5):
        self.features = list(features)
        self.width = float(speed_bin_rpm)
        self.min_rel_spread = float(min_rel_spread)
        self.log_offset = float(log_offset_mg)
        self.is_log = np.array([c.endswith("_mg") for c in self.features])
        self.abs_floor = np.array([next((v for p, v in (min_spread or {}).items() if fnmatch.fnmatchcase(c, p)), 0.0)
                                   for c in self.features], dtype=float)
        self.reference: dict[float, tuple[np.ndarray, np.ndarray, int]] = {}

    @classmethod
    def from_config(cls, features: list[str], hcfg: dict) -> "HealthIndex":
        return cls(features, hcfg.get("speed_bin_rpm", 50), hcfg.get("min_rel_spread", 0.10),
                   hcfg.get("min_spread"), hcfg.get("log_offset_mg", 0.5))

    def _values(self, df: pd.DataFrame) -> np.ndarray:
        X = df[self.features].to_numpy(float).copy()
        X[:, self.is_log] = np.log10(np.clip(X[:, self.is_log], 0, None) + max(self.log_offset, 1e-6))
        return X

    def _bins(self, df: pd.DataFrame) -> np.ndarray:
        return np.round(df["rpm_mean"].to_numpy(float) / self.width)

    def fit(self, healthy: pd.DataFrame) -> "HealthIndex":
        X, bins = self._values(healthy), self._bins(healthy)
        floor_log = np.log10(1 + self.min_rel_spread)
        self.reference = {}
        for b in np.unique(bins[np.isfinite(bins)]):
            Xb = X[bins == b]
            med = np.nanmedian(Xb, axis=0)
            spread = 1.4826 * np.nanmedian(np.abs(Xb - med), axis=0)
            floor = np.where(self.is_log, floor_log,
                             np.fmax(np.fmax(self.min_rel_spread * np.abs(med), self.abs_floor), 1e-9))
            self.reference[float(b)] = (med, np.fmax(spread, floor), len(Xb))
        return self

    def speeds(self) -> list[float]:
        """Speeds (RPM, band centres) that have a healthy reference."""
        return sorted(b * self.width for b in self.reference)

    def zscores(self, df: pd.DataFrame) -> np.ndarray:
        """Per window and feature; NaN where there is no healthy reference at the window's speed."""
        X, bins = self._values(df), self._bins(df)
        Z = np.full(X.shape, np.nan)
        for b, (med, spread, _) in self.reference.items():
            m = bins == b
            Z[m] = (X[m] - med) / spread
        return Z

    def score(self, df: pd.DataFrame) -> np.ndarray:
        Z = self.zscores(df)
        n = np.sum(np.isfinite(Z), axis=1)
        total = np.nansum(Z ** 2, axis=1)
        return np.where(n > 0, np.sqrt(total / np.maximum(n, 1)), np.nan)

    def top_features(self, df: pd.DataFrame, k: int = 3) -> list[str]:
        """The features furthest from healthy on average over these windows, e.g. to explain a run."""
        Z = self.zscores(df)
        if not np.isfinite(Z).any():
            return []
        mean_z = np.nanmean(Z, axis=0)
        order = np.argsort(-np.nan_to_num(np.abs(mean_z), nan=-1))[:k]
        return [f"{self.features[i]} {mean_z[i]:+.0f}" for i in order if np.isfinite(mean_z[i])]

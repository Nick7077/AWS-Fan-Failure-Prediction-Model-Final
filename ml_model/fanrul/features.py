"""Turn a recorded run into one row of features per time window.

Per accelerometer (columns "<sensor>_<feature>", amplitudes in mg = 0.001 g):
  mean_g                DC level (gravity and offsets; left out of the models by default)
  rms_mg, peak_mg, crest, kurtosis, skewness     of the window with its DC removed
  hf_rms_mg, hf_kurtosis, hf_crest               above highpass_hz: impulsive content such as
                                                 early bearing faults (clean noise has kurtosis 3)
  band_<lo>_<hi>_rms_mg vibration in each frequency band, without the known interference lines
  centroid_hz           where the vibration energy sits in frequency
  order<k>_mg           amplitude at k x shaft speed (from the tach): 1x = imbalance,
                        2x = misalignment/looseness, ...
Per window: rpm_mean, rpm_std, shaft_hz, meter_<item> (mean), tc_ambient_c and
tc_rise_<tc>_c (median rise above the ambient thermocouple, free of the cold-junction error).
"""
from __future__ import annotations

import numpy as np
import pandas as pd
from scipy import signal, stats

from .runs import RunData

# Raise this when a feature's definition changes, so cached features are recomputed.
FEATURE_VERSION = 1


def window_starts(duration_s: float, wcfg: dict) -> np.ndarray:
    """Start times (s) of the analysis windows in a run of this length."""
    length, step = wcfg["length_s"], wcfg["step_s"]
    first = wcfg.get("skip_start_s", 0.0)
    last = duration_s - wcfg.get("skip_end_s", 0.0) - length
    if last < first:
        return np.zeros(0)
    return np.arange(first, last + 1e-9, step)


def excluded_bins(freqs: np.ndarray, fcfg: dict) -> np.ndarray:
    """True for spectrum bins at known interference: the listed lines and a comb of harmonics."""
    out = np.zeros(freqs.shape, bool)
    hw = fcfg.get("exclude_halfwidth_hz", 1.0)
    for f0 in fcfg.get("exclude_lines_hz", []):
        out |= np.abs(freqs - f0) <= hw
    comb = fcfg.get("exclude_comb")
    if comb:
        f0 = comb["fundamental_hz"]
        for k in range(1, int(comb["up_to_hz"] // f0) + 1):
            out |= np.abs(freqs - k * f0) <= comb["halfwidth_hz"]
    return out


class AccelFeatures:
    """Features of one window of one accelerometer. Call with the samples (g) and the shaft
    frequency (Hz, NaN if unknown)."""

    def __init__(self, fs: float, n: int, fcfg: dict):
        self.fs = fs
        self.sos = signal.butter(4, fcfg["highpass_hz"], "highpass", fs=fs, output="sos")
        self.w = signal.windows.hann(n, sym=False)
        self.wsum = self.w.sum()
        self.t = np.arange(n) / fs
        self.f = np.fft.rfftfreq(n, 1 / fs)
        self.df = self.f[1]
        self.psd_scale = 2.0 / (fs * np.sum(self.w ** 2))       # one-sided PSD, g^2/Hz
        keep = ~excluded_bins(self.f, fcfg)
        self.bands = [(f"band_{lo:g}_{hi:g}_rms_mg", (self.f >= lo) & (self.f < hi) & keep)
                      for lo, hi in fcfg["bands_hz"]]
        self.centroid_mask = (self.f >= fcfg.get("centroid_min_hz", 20.0)) & keep
        self.orders = fcfg.get("orders", [1, 2, 3])

    def __call__(self, x: np.ndarray, shaft_hz: float) -> dict:
        mean = float(x.mean())
        x0 = x - mean
        rms = float(x0.std())
        peak = float(np.abs(x0).max())
        hp = signal.sosfiltfilt(self.sos, x0)
        hp_rms = float(hp.std())
        out = {
            "mean_g": mean,
            "rms_mg": 1e3 * rms,
            "peak_mg": 1e3 * peak,
            "crest": peak / rms if rms > 0 else np.nan,
            "kurtosis": float(stats.kurtosis(x0, fisher=False)),
            "skewness": float(stats.skew(x0)),
            "hf_rms_mg": 1e3 * hp_rms,
            "hf_kurtosis": float(stats.kurtosis(hp, fisher=False)),
            "hf_crest": float(np.abs(hp).max()) / hp_rms if hp_rms > 0 else np.nan,
        }
        psd = np.abs(np.fft.rfft(x0 * self.w)) ** 2 * self.psd_scale
        for name, mask in self.bands:
            out[name] = 1e3 * float(np.sqrt(psd[mask].sum() * self.df))
        pc = psd[self.centroid_mask]
        out["centroid_hz"] = float((self.f[self.centroid_mask] * pc).sum() / pc.sum()) if pc.sum() > 0 else np.nan
        for k in self.orders:
            out[f"order{k}_mg"] = 1e3 * self.amplitude_at(x0, k * shaft_hz)
        return out

    def amplitude_at(self, x0: np.ndarray, f_hz: float) -> float:
        """Amplitude (g) of the sine at exactly f_hz (Hann-windowed DFT), so orders are measured at
        the tach's shaft speed rather than at the nearest FFT bin."""
        if not np.isfinite(f_hz) or not 0 < f_hz < self.fs / 2:
            return np.nan
        z = np.sum(x0 * self.w * np.exp(-2j * np.pi * f_hz * self.t))
        return float(2 * np.abs(z) / self.wsum)


def _in_window(times: np.ndarray, t0: float, t1: float) -> np.ndarray:
    return (times >= t0) & (times < t1)


def rpm_features(rpm: pd.DataFrame | None, t0: float, t1: float) -> dict:
    if rpm is None:
        return {"rpm_mean": np.nan, "rpm_std": np.nan, "rpm_n": 0}
    r = rpm["RPM"].to_numpy(float)[_in_window(rpm["elapsed_s"].to_numpy(), t0, t1)]
    if r.size == 0:
        return {"rpm_mean": np.nan, "rpm_std": np.nan, "rpm_n": 0}
    return {"rpm_mean": float(r.mean()), "rpm_std": float(r.std()), "rpm_n": int(r.size)}


def meter_features(power: pd.DataFrame | None, items: list[str], t0: float, t1: float) -> dict:
    out = {f"meter_{k}": np.nan for k in items}
    if power is None:
        return out
    p = power[_in_window(power["elapsed_s"].to_numpy(), t0, t1) & (power["status"] != "query_failed")]
    for k in items:
        if k in p and len(p):
            out[f"meter_{k}"] = float(p[k].mean())
    return out


def tc_features(tc: pd.DataFrame | None, ambient: str | None, t0: float, t1: float) -> dict:
    """Medians, so the occasional single-reading spike from the fan's electronics is ignored."""
    if tc is None:
        return {}
    names = [c[: -len("_degC")] for c in tc.columns if c.endswith("_degC")]
    w = tc[_in_window(tc["Time_s"].to_numpy(), t0, t1)]
    if ambient not in names:
        return {f"tc_{n}_c": float(w[n + "_degC"].median()) for n in names}
    amb = w[ambient + "_degC"]
    out = {"tc_ambient_c": float(amb.median())}
    for n in names:
        if n != ambient:
            out[f"tc_rise_{n}_c"] = float((w[n + "_degC"] - amb).median())
    return out


def run_features(run: RunData, cfg: dict) -> pd.DataFrame:
    """One row per window: window times, then the features. Labels are added later from
    run_log.csv, so relabelling a run does not need its features recomputed."""
    fcfg, wcfg = cfg["features"], cfg["windows"]
    n = int(round(wcfg["length_s"] * run.fs))
    accel = AccelFeatures(run.fs, n, fcfg)
    ambient = fcfg.get("ambient_tc") or run.info.get("ambient_tc") or "TC_C"
    rows = []
    for i, t0 in enumerate(window_starts(run.duration_s, wcfg)):
        t1 = t0 + wcfg["length_s"]
        row = {"window": i, "t_start_s": float(t0), "t_end_s": float(t1)}
        row |= rpm_features(run.rpm, t0, t1)
        shaft = row["rpm_mean"] / 60 if row["rpm_mean"] > 0 else np.nan
        row["shaft_hz"] = shaft
        k0 = int(round(t0 * run.fs))
        for sensor in fcfg["sensors"]:
            for name, value in accel(run.accel[sensor][k0:k0 + n], shaft).items():
                row[f"{sensor}_{name}"] = value
        row |= meter_features(run.power, fcfg.get("meter_items", ["V", "I", "W", "PF"]), t0, t1)
        row |= tc_features(run.tc, ambient, t0, t1)
        rows.append(row)
    return pd.DataFrame(rows)

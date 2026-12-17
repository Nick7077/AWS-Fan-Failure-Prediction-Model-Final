"""Find the recorded runs and load their files, in the formats recordRun.m writes.

A run is a set of files sharing a stem, e.g. data/runs/TestRun_2026-11-17_160342:
  _accel.csv  Time_s, <sensor>_g, <sensor>_V          8 kS/s (after the anti-alias filter)
  _tc.csv     Time_s, <tc>_degC, <tc>_V                 8 S/s
  _power.csv  timestamp, elapsed_s, V, I, W, PF, FREQ, status   about 2 per second
  _rpm.csv    elapsed_s, RPM                            5 per second, only if the tach was connected
  _info.txt   labels as recorded, rates, and the calibration used
Every time column counts from the accelerometer trigger, so the files line up.
"""
from __future__ import annotations

import re
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np
import pandas as pd

RUN_FOLDERS = ("runs", "baselines")
NUMERIC_LOG_COLUMNS = ("severity", "duration_s", "fan_on", "mean_W", "mean_RPM", "ambient_C", "max_rise_C")

# An accelerometer row of _info.txt: "AccelA, PXI1Slot3, ai0, [-5 5], 0.0389, 2.45649"
_ACCEL_ROW = re.compile(r"^(\w+),\s*\w+,\s*ai\d+,\s*\[[^\]]*\],\s*([-+\d.eE]+),\s*([-+\d.eE]+)\s*$", re.M)


@dataclass
class RunData:
    run_id: str
    fs: float                       # accelerometer samples per second
    accel: dict[str, np.ndarray]    # sensor name -> samples in g (gravity included)
    tc: pd.DataFrame | None         # Time_s and <tc>_degC columns
    power: pd.DataFrame | None      # elapsed_s, meter items, status
    rpm: pd.DataFrame | None        # elapsed_s, RPM
    info: dict = field(default_factory=dict)

    @property
    def duration_s(self) -> float:
        return len(next(iter(self.accel.values()))) / self.fs


def read_run_log(data_dir: Path) -> pd.DataFrame:
    """data/run_log.csv: one row per run with its current labels (labelRun.m updates them)."""
    path = Path(data_dir) / "run_log.csv"
    if not path.exists():
        raise FileNotFoundError(f"{path} not found. Record a run with recordRun.m first.")
    log = pd.read_csv(path, dtype=str, keep_default_na=False)
    log["start_time"] = pd.to_datetime(log["start_time"], errors="coerce", format="ISO8601")
    for c in NUMERIC_LOG_COLUMNS:
        if c in log:
            log[c] = pd.to_numeric(log[c], errors="coerce")
    return log.drop_duplicates("run_id", keep="last").reset_index(drop=True)


def select_runs(log: pd.DataFrame, rcfg: dict) -> tuple[pd.DataFrame, list[str]]:
    """The runs to use, and a note for each reason runs were left out."""
    keep = pd.Series(True, index=log.index)
    notes = []

    def drop(mask, why):
        nonlocal keep
        n = int((keep & mask).sum())
        if n:
            notes.append(f"{n} run(s) left out: {why}")
        keep &= ~mask

    drop(log["start_time"].isna(), "start_time unreadable in run_log.csv (edited in Excel?)")
    if rcfg.get("start_after"):
        drop(log["start_time"] < pd.Timestamp(rcfg["start_after"]), f"recorded before {rcfg['start_after']}")
    excluded = set(rcfg.get("exclude_failure_modes", []))
    if excluded:
        modes = log["failure_mode"].apply(lambda s: set(str(s).split(";")))
        drop(modes.apply(lambda m: bool(m & excluded)), "failure mode " + ", ".join(sorted(excluded)))
    if rcfg.get("require_fan_on", True):
        drop(log["fan_on"] != 1, "fan off")
    if rcfg.get("exclude_runs"):
        drop(log["run_id"].isin(rcfg["exclude_runs"]), "listed in exclude_runs")
    return log[keep].reset_index(drop=True), notes


def find_stem(data_dir: Path, run_id: str) -> Path:
    for sub in RUN_FOLDERS:
        stem = Path(data_dir) / sub / run_id
        if Path(f"{stem}_accel.csv").exists():
            return stem
    raise FileNotFoundError(f"No {run_id}_accel.csv in data/runs or data/baselines")


def read_info(stem: Path) -> dict:
    """Calibration per accelerometer and the ambient thermocouple, from the run's _info.txt."""
    info = {"accel": {}, "ambient_tc": None}
    path = Path(f"{stem}_info.txt")
    if not path.exists():
        return info
    txt = path.read_text(errors="replace")
    for name, sens, zero in _ACCEL_ROW.findall(txt):
        info["accel"][name] = {"sensitivity": float(sens), "zero_g": float(zero)}
    m = re.search(r"Ambient thermocouple:\s*(\w+)", txt)
    if m:
        info["ambient_tc"] = m.group(1)
    return info


def load_run(data_dir: Path, run_id: str, sensors: list[str],
             sensitivity_override: dict | None = None) -> RunData:
    """Load one run. Acceleration is recalculated from the saved volts with the run's own
    calibration (or the sensitivity given in config.toml), so runs recorded under different
    calibrations can be combined."""
    stem = find_stem(data_dir, run_id)
    info = read_info(stem)
    a = pd.read_csv(f"{stem}_accel.csv", usecols=["Time_s", *[s + "_V" for s in sensors]], dtype="float64")
    t = a["Time_s"].to_numpy()
    fs = 1.0 / float(np.median(np.diff(t[: min(len(t), 10000)])))
    info["gaps"] = int(np.sum(np.abs(np.diff(t) - 1 / fs) > 0.1 / fs))
    accel = {}
    for s in sensors:
        cal = info["accel"].get(s)
        if cal is None:
            raise ValueError(f"{run_id}: no calibration for {s} in its _info.txt")
        sens = (sensitivity_override or {}).get(s, cal["sensitivity"])
        accel[s] = (a[s + "_V"].to_numpy() - cal["zero_g"]) / sens

    tc = _read_optional(f"{stem}_tc.csv")
    power = _read_optional(f"{stem}_power.csv")
    if power is not None:
        power["status"] = power["status"].astype("string").fillna("").str.strip()
    rpm = _read_optional(f"{stem}_rpm.csv")
    return RunData(run_id, fs, accel, tc, power, rpm, info)


def _read_optional(path: str) -> pd.DataFrame | None:
    p = Path(path)
    if not p.exists():
        return None
    df = pd.read_csv(p)
    return None if df.empty else df

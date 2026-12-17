"""The feature table: one row per window of every selected run, with its labels and RUL target."""
from __future__ import annotations

import fnmatch
from pathlib import Path

import numpy as np
import pandas as pd

from .config import settings_hash
from .features import FEATURE_VERSION, run_features
from .runs import load_run, read_run_log, select_runs

# Labels copied from data/run_log.csv onto every window of the run
LABEL_COLUMNS = ["fan_id", "failure_mode", "severity", "notes", "start_time", "calibration_date"]
# Columns that describe a window rather than measure the fan; never used as model inputs
ID_COLUMNS = ["run_id", *LABEL_COLUMNS, "window", "t_start_s", "t_end_s", "time", "rpm_n",
              "rul_hours", "after_failure"]


def build_feature_table(cfg: dict, rebuild: bool = False, echo=print,
                        fans: list[str] | None = None) -> pd.DataFrame:
    """Features for every selected run (only those of the fan_ids matching `fans`, if given, e.g.
    ["fan01_T6"]). Each run's features are cached under output/cache/features_<settings>/, so only
    new runs (or changed settings) are computed."""
    data_dir = cfg["paths"]["data_dir"]
    log = read_run_log(data_dir)
    if fans:
        log = log[log["fan_id"].astype(str).apply(lambda f: any(fnmatch.fnmatchcase(f, p) for p in fans))]
    runs, notes = select_runs(log, cfg["runs"])
    for note in notes:
        echo(f"  {note}")
    if runs.empty:
        raise RuntimeError("No runs selected. Check [runs] in config.toml and data/run_log.csv.")

    key = settings_hash(cfg, ["windows", "features", "calibration"], FEATURE_VERSION)
    cache = Path(cfg["paths"]["output_dir"]) / "cache" / f"features_{key}"
    sens = cfg["calibration"].get("sensitivity_v_per_g")
    parts = []
    for _, meta in runs.iterrows():
        cached = cache / f"{meta['run_id']}.csv"
        if cached.exists() and not rebuild:
            part = pd.read_csv(cached)
        else:
            echo(f"  computing features: {meta['run_id']}")
            try:
                run = load_run(data_dir, meta["run_id"], cfg["features"]["sensors"], sens)
            except FileNotFoundError as err:
                echo(f"  warning: {err}; run left out (deleted? add it to [runs] exclude_runs)")
                continue
            if run.info.get("gaps"):
                echo(f"  warning: {meta['run_id']} has {run.info['gaps']} gaps in its accelerometer time")
            part = run_features(run, cfg)
            cache.mkdir(parents=True, exist_ok=True)
            part.to_csv(cached, index=False)
        if part.empty:
            echo(f"  warning: {meta['run_id']} is too short for one window; left out")
            continue
        part.insert(0, "run_id", meta["run_id"])
        for i, c in enumerate(LABEL_COLUMNS, start=1):
            part.insert(i, c, meta[c])
        mid = (part["t_start_s"] + part["t_end_s"]) / 2
        # absolute time of the window's middle, right after t_end_s
        part.insert(len(LABEL_COLUMNS) + 4, "time", meta["start_time"] + pd.to_timedelta(mid, unit="s"))
        parts.append(part)
    df = pd.concat(parts, ignore_index=True)
    df, _ = add_rul(df, cfg)
    return df


def feature_columns(df: pd.DataFrame, cfg: dict) -> list[str]:
    """Model inputs: every numeric column that is not an identifier or label, minus
    [model] exclude_features."""
    excluded = cfg["model"].get("exclude_features", [])
    return [c for c in df.columns
            if c not in ID_COLUMNS and pd.api.types.is_numeric_dtype(df[c])
            and not any(fnmatch.fnmatchcase(c, p) for p in excluded)]


def match_columns(columns, patterns: list[str]) -> list[str]:
    return [c for c in columns if any(fnmatch.fnmatchcase(c, p) for p in patterns)]


# ---------------------------------------------------------------------------------------------
# Remaining useful life
# ---------------------------------------------------------------------------------------------

def read_failures(path) -> dict:
    """data/failures.csv: fan_id, failed_at (date and time), and optionally criterion, notes."""
    if not path or not Path(path).exists():
        return {}
    f = pd.read_csv(path, dtype=str, keep_default_na=False)
    if not {"fan_id", "failed_at"} <= set(f.columns):
        raise ValueError(f"{path} needs the columns fan_id and failed_at")
    out = {}
    for _, r in f.iterrows():
        t = pd.to_datetime(r["failed_at"], errors="coerce")
        if pd.isna(t):
            raise ValueError(f"{path}: cannot read failed_at '{r['failed_at']}' for {r['fan_id']}")
        out[r["fan_id"]] = t
    return out


def failure_time_from_rule(fan_windows: pd.DataFrame, rule: dict):
    """Start of the first stretch of `sustain_windows` windows in a row (in time order) where
    `feature` >= `threshold`, or None."""
    d = fan_windows.sort_values("time")
    above = (d[rule["feature"]] >= rule["threshold"]).to_numpy()
    need = int(rule.get("sustain_windows", 1))
    streak = 0
    for i, a in enumerate(above):
        streak = streak + 1 if a else 0
        if streak >= need:
            return d["time"].iloc[i - need + 1]
    return None


def add_rul(df: pd.DataFrame, cfg: dict) -> tuple[pd.DataFrame, dict]:
    """Add rul_hours (hours from each window to its fan's failure) and after_failure.
    A fan's failure time comes from failures.csv, or else from [rul] failure_rule. Windows of fans
    with no failure time get NaN: they cannot train the RUL model, but can train the others."""
    rcfg = cfg.get("rul", {})
    failures = {fan: (t, "failures file") for fan, t in read_failures(cfg["paths"].get("failures_file")).items()}
    rule = rcfg.get("failure_rule")
    if rule:
        if rule["feature"] not in df:
            raise ValueError(f"[rul] failure_rule: no feature called {rule['feature']}")
        for fan in df["fan_id"].unique():
            if fan not in failures:
                t = failure_time_from_rule(df[df["fan_id"] == fan], rule)
                if t is not None:
                    failures[fan] = (t, "failure_rule")
    df = df.copy()
    if not failures:
        df["rul_hours"] = np.nan
        df["after_failure"] = False
        return df, {}
    failed_at = pd.to_datetime(df["fan_id"].map({f: t for f, (t, _) in failures.items()}))
    rul = (failed_at - pd.to_datetime(df["time"])).dt.total_seconds() / 3600
    df["after_failure"] = (rul < 0).to_numpy()
    df["rul_hours"] = rul.where(rul >= 0)
    if rcfg.get("cap_hours"):
        df["rul_hours"] = df["rul_hours"].clip(upper=rcfg["cap_hours"])
    return df, failures


# ---------------------------------------------------------------------------------------------
# What the data covers, and what it cannot support yet
# ---------------------------------------------------------------------------------------------

def run_table(df: pd.DataFrame) -> pd.DataFrame:
    return (df.groupby("run_id", sort=False)
              .agg(fan_id=("fan_id", "first"), failure_mode=("failure_mode", "first"),
                   severity=("severity", "first"), start=("start_time", "first"),
                   rpm=("rpm_mean", "median"), windows=("run_id", "size"),
                   rul_labelled=("rul_hours", lambda r: int(r.notna().sum())))
              .reset_index())


def coverage(df: pd.DataFrame) -> pd.DataFrame:
    """Runs and windows per fan, failure mode, severity and speed."""
    runs = run_table(df)
    runs["speed"] = runs["rpm"].round(-1)
    return (runs.groupby(["fan_id", "failure_mode", "severity", "speed"], dropna=False)
                .agg(runs=("run_id", "size"), windows=("windows", "sum")).reset_index())


def data_warnings(df: pd.DataFrame, cfg: dict) -> list[str]:
    runs = run_table(df)
    warnings = []
    fans = runs["fan_id"].unique()
    if len(fans) == 1:
        warnings.append(f"All runs are from one fan ({fans[0]}). Tests hold out whole runs instead of "
                        "whole fans, which overstates how well a model will do on a new fan.")
    for mode, n in runs.groupby("failure_mode").size().items():
        if n < 2:
            warnings.append(f"'{mode}' has only {n} run: a test that holds out that run has no other "
                            f"'{mode}' run to learn from. Record at least 2-3 runs per condition.")
    width = cfg["health"].get("speed_bin_rpm", 50)
    healthy = runs["failure_mode"] == "healthy"
    healthy_speeds = set(np.round(runs.loc[healthy, "rpm"] / width).dropna())
    for _, r in runs[~healthy].iterrows():
        if np.isfinite(r["rpm"]) and np.round(r["rpm"] / width) not in healthy_speeds:
            warnings.append(f"{r['run_id']} ({r['failure_mode']}, {r['rpm']:.0f} RPM) has no healthy run at "
                            "that speed to compare with. Vibration changes a lot with speed.")
    no_rpm = int((~(df["rpm_mean"] > 0)).sum())
    if no_rpm:
        warnings.append(f"{no_rpm} windows have no fan speed (tach not connected or fan stopped): "
                        "their order features are empty.")
    if df["calibration_date"].nunique() > 1:
        warnings.append("Runs span several accelerometer calibrations "
                        f"({', '.join(sorted(df['calibration_date'].unique()))}); each is converted with its own.")
    if df["after_failure"].any():
        warnings.append(f"{int(df['after_failure'].sum())} windows were recorded after their fan's failure "
                        "time and have no RUL label.")
    return warnings

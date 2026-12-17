"""Speed correction for the 1x health indicator, from recordSpeedSweep.m's speed sweep.

The RUL model knows one speed ([degradation] speed_rpm, 1500 RPM): its histories, onset and
threshold are all 1x vibration levels at that speed. The same imbalance gives a very different 1x at
other speeds (the force grows with speed squared, and the rig's resonances amplify some speeds), so a
reading at another speed is first converted to what it would be at the reference speed:

    S(rpm)      = the rig's 1x velocity per unit of imbalance (mm/s per g*mm), from the sweep
    factor(rpm) = S(reference) / S(rpm)
    level at the reference speed = level at rpm * factor(rpm)

The sweep has a healthy pass (no mass) and a mass pass (one known mass m at radius r) at the same
speeds, recorded in one setup without moving the fan. Without the tach's phase only amplitudes are
known: the mass pass reads |R + m*r*S|, where R is the fan's own unbalance at an unknown angle, and the
healthy pass reads |R|. S is taken as sqrt(M^2 - H^2) / (m*r), the value for R at right angles to the
mass (the average over an unknown angle, in power); the true value lies between (M - H) / (m*r) and
(M + H) / (m*r), so the bounds are tight only where the mass reads several times the healthy level.
Speeds below min_ratio are not used. Between the swept speeds ln S is interpolated linearly.

The sweep belongs to the fan's setup (what it stands on: a loose-standing fan changed its resonance
from about 1550 to about 1300 RPM on 2026-12-03), not to the trained model: a new setup needs a new
sweep, so this is read from the sweep log at each use and never saved with a model.
"""
from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path

import numpy as np
import pandas as pd

LOG_COLUMNS = ["recorded_at", "run_id", "pass", "rpm_set", "rpm", "total_g", "radius_mm", "sensor",
               "accel_1x_mm_s", "result"]
MODES = ("running", "reference", "worst")


class SpeedError(Exception):
    """A reading whose speed the model cannot use (the message says why, for the check's report)."""


@dataclass
class SpeedCorrection:
    """S(rpm) from a speed sweep. table: one row per swept speed with both passes, used or not."""
    table: pd.DataFrame
    ref_rpm: float
    edge_rpm: float
    sensor: str
    source: str = ""

    @classmethod
    def from_sweep_log(cls, path: str | Path, ref_rpm: float, sensor: str = "AccelB",
                       min_ratio: float = 3.0, edge_rpm: float = 25.0) -> "SpeedCorrection":
        """Read recordSpeedSweep.m's log. The last "ok" row of each pass and target speed is used; the
        "check" pass is left out (it tests the correction, see check_pass)."""
        log = read_sweep_log(path)
        ok = log[log["result"] == "ok"]
        other = sorted(set(ok["sensor"]) - {sensor})
        if other:
            raise ValueError(f"{path}: the sweep measured {', '.join(other)}, but the model's sensor is {sensor}")
        last = ok.drop_duplicates(["pass", "rpm_set"], keep="last")
        healthy = last[last["pass"] == "healthy"].set_index("rpm_set")
        mass = last[last["pass"] == "mass"].set_index("rpm_set")
        rows = []
        for rpm_set in sorted(set(healthy.index) | set(mass.index)):
            row = {"rpm_set": int(rpm_set)}
            if rpm_set not in mass.index or rpm_set not in healthy.index:
                row["reason"] = "no mass run" if rpm_set not in mass.index else "no healthy run"
                row["used"] = False
                rows.append(row)
                continue
            h, m = healthy.loc[rpm_set], mass.loc[rpm_set]
            hv, mv = float(h["accel_1x_mm_s"]), float(m["accel_1x_mm_s"])
            gmm = float(m["total_g"]) * float(m["radius_mm"])
            ratio = mv / hv if hv > 0 else np.inf
            row |= {"rpm": float(m["rpm"]), "healthy_mm_s": hv, "mass_mm_s": mv, "mass_g_mm": gmm,
                    "ratio": ratio}
            if not (np.isfinite(gmm) and gmm > 0 and np.isfinite(mv) and np.isfinite(hv) and mv > 0):
                row |= {"used": False, "reason": "incomplete row"}
            else:
                row |= {"s": np.sqrt(max(mv ** 2 - hv ** 2, 0.0)) / gmm, "s_low": max(mv - hv, 0.0) / gmm,
                        "s_high": (mv + hv) / gmm, "used": bool(ratio >= min_ratio),
                        "reason": "" if ratio >= min_ratio else f"mass only {ratio:.1f}x healthy"}
            rows.append(row)
        table = pd.DataFrame(rows, columns=["rpm_set", "rpm", "healthy_mm_s", "mass_mm_s", "mass_g_mm", "ratio",
                                            "s", "s_low", "s_high", "used", "reason"])
        table["used"] = table["used"].astype(bool)
        table["reason"] = table["reason"].fillna("").astype(str)
        corr = cls(table, float(ref_rpm), float(edge_rpm), sensor, str(path))
        if corr.points.shape[0] < 2:
            raise ValueError(f"{path}: fewer than two speeds with both a healthy and a mass run above "
                             f"{min_ratio:g}x healthy, so no speed correction")
        if not corr.covers(ref_rpm):
            raise ValueError(f"{path}: the sweep ({corr.range_text()}) does not include the model's "
                             f"{ref_rpm:g} RPM, so readings cannot be converted to it")
        return corr

    # -- S(rpm) -------------------------------------------------------------------------------------

    @property
    def points(self) -> pd.DataFrame:
        """The speeds used, in order of measured speed."""
        return self.table[self.table["used"]].sort_values("rpm")

    @property
    def rpm_range(self) -> tuple[float, float]:
        p = self.points["rpm"]
        return float(p.min()), float(p.max())

    def range_text(self) -> str:
        lo, hi = self.rpm_range
        return f"{lo:.0f}-{hi:.0f} RPM"

    def covers(self, rpm: float) -> bool:
        lo, hi = self.rpm_range
        return bool(np.isfinite(rpm) and lo - self.edge_rpm <= rpm <= hi + self.edge_rpm)

    def sensitivity(self, rpm: float, column: str = "s") -> float:
        """S at rpm (mm/s per g*mm): ln S interpolated between the swept speeds, held at the ends."""
        if not self.covers(rpm):
            raise SpeedError(f"{rpm:.0f} RPM is outside the speed sweep ({self.range_text()})")
        p = self.points
        return float(np.exp(np.interp(rpm, p["rpm"], np.log(p[column]))))

    def factor(self, rpm: float) -> float:
        """Multiply a level read at rpm by this to get the level at the reference speed."""
        return self.sensitivity(self.ref_rpm) / self.sensitivity(rpm)

    def factor_bounds(self, rpm: float) -> tuple[float, float]:
        """The factor if the fan's own unbalance sat at the least and the most favourable angles at
        both speeds (the bounds of S): the widest the amplitude-only sweep allows."""
        low = self.sensitivity(self.ref_rpm, "s_low") / self.sensitivity(rpm, "s_high")
        high = self.sensitivity(self.ref_rpm, "s_high") / self.sensitivity(rpm, "s_low")
        return low, high

    def worst(self) -> tuple[float, float]:
        """(speed, factor) of the most sensitive swept speed: the same imbalance reads most there."""
        p = self.points
        k = int(np.argmax(p["s"].to_numpy()))
        rpm = float(p["rpm"].iloc[k])
        return rpm, self.factor(rpm)


def read_sweep_log(path: str | Path) -> pd.DataFrame:
    log = pd.read_csv(path)
    missing = [c for c in LOG_COLUMNS if c not in log.columns]
    if missing:
        raise ValueError(f"{path} is not a speed sweep log (no column {', '.join(missing)})")
    for c in ("pass", "sensor", "result"):
        log[c] = log[c].astype("string").fillna("").str.strip()
    return log


def load_correction(cfg: dict) -> tuple[SpeedCorrection | None, str]:
    """The speed correction set up in config.toml ([paths] speed_sweep_log, [speed]), for the model's
    [degradation] settings in cfg; or None and the reason there is none."""
    path = cfg.get("paths", {}).get("speed_sweep_log")
    scfg, dcfg = cfg.get("speed", {}), cfg.get("degradation", {})
    if not path or not scfg.get("enabled", True):
        return None, "no speed correction is set up ([speed] in config.toml)"
    if not Path(path).is_file():
        return None, f"there is no speed sweep log ({Path(path).name}: record one with recordSpeedSweep.m)"
    if not dcfg.get("speed_rpm") or dcfg.get("indicator", "velocity") != "velocity":
        return None, "the model is not a 1x velocity model at one speed"
    try:
        corr = SpeedCorrection.from_sweep_log(path, dcfg["speed_rpm"], dcfg.get("sensor", "AccelB"),
                                              float(scfg.get("min_ratio", 3.0)), float(scfg.get("edge_rpm", 25.0)))
    except ValueError as e:
        return None, str(e)
    return corr, ""


def reference_level(level: float, rpm: float | None, threshold: float, dcfg: dict,
                    corr: SpeedCorrection | None, mode: str = "running", why_none: str = "") -> dict:
    """A reading at rpm as the model sees it: the level at the reference speed, and the failure
    threshold on that scale.

    Within the model's own band ([degradation] speed_rpm +/- speed_tolerance_rpm, where the training
    histories were recorded) the reading is used as it is. Outside it, it is converted with the sweep.
    mode, where the threshold (a vibration limit) applies:
      "running"    at the speed the fan runs at: threshold * factor(rpm) on the reference scale. With
                   the exponential model the RUL then depends only on the reading itself; the
                   correction decides whether the wear trend has started (the onset is an imbalance
                   level, so it is compared on the reference scale)
      "reference"  at the reference speed: the imbalance is judged as if the fan ran at speed_rpm
      "worst"      at the most sensitive swept speed: the fan may be turned to any speed of the sweep
    Raises SpeedError when the reading cannot be used."""
    if mode not in MODES:
        raise ValueError(f'[speed] threshold_at must be one of {", ".join(MODES)}, not "{mode}"')
    ref, tol = float(dcfg.get("speed_rpm", 0) or 0), float(dcfg.get("speed_tolerance_rpm", 50))
    out = {"level": float(level), "rpm": rpm, "hi": float(level), "threshold": float(threshold), "factor": 1.0,
           "corrected": False, "mode": mode, "factor_low": 1.0, "factor_high": 1.0, "threshold_rpm": rpm}
    in_band = not ref or rpm is None or not np.isfinite(rpm) or abs(rpm - ref) <= tol
    if not in_band:
        if corr is None:
            raise SpeedError(f"the fan ran at {rpm:.0f} RPM, and the model only knows {ref:g} +/- {tol:g} RPM "
                             f"({why_none or 'no speed correction'}). Set the fan to {ref:g} RPM and check again.")
        if not corr.covers(rpm):
            raise SpeedError(f"the fan ran at {rpm:.0f} RPM, outside the speed sweep ({corr.range_text()}). "
                             f"Set the fan to a speed in that range and check again.")
        f = corr.factor(rpm)
        lo, hi = corr.factor_bounds(rpm)
        out |= {"hi": level * f, "factor": f, "corrected": True, "factor_low": lo, "factor_high": hi}
        if mode == "running":
            out["threshold"] = threshold * f
    if mode == "worst" and corr is not None:
        w_rpm, w_f = corr.worst()
        out |= {"threshold": threshold * w_f, "threshold_rpm": w_rpm}
    elif mode == "reference":
        out["threshold_rpm"] = ref
    return out


def check_pass(corr: SpeedCorrection, path: str | Path | None = None) -> pd.DataFrame:
    """The sweep's "check" pass (a second mass at a few speeds, same setup) through the correction:
    a good correction gives the same reference-speed level at every speed."""
    log = read_sweep_log(path or corr.source)
    chk = log[(log["pass"] == "check") & (log["result"] == "ok")].drop_duplicates("rpm_set", keep="last")
    rows = []
    for _, r in chk.sort_values("rpm").iterrows():
        rpm = float(r["rpm"])
        row = {"rpm_set": int(r["rpm_set"]), "rpm": rpm, "mass_g_mm": float(r["total_g"]) * float(r["radius_mm"]),
               "level_mm_s": float(r["accel_1x_mm_s"]), "covered": corr.covers(rpm)}
        row["at_reference_mm_s"] = row["level_mm_s"] * corr.factor(rpm) if row["covered"] else np.nan
        rows.append(row)
    return pd.DataFrame(rows, columns=["rpm_set", "rpm", "mass_g_mm", "level_mm_s", "covered", "at_reference_mm_s"])

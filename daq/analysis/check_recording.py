#!/usr/bin/env python3
"""Check one DAQ recording for the problems that would spoil model-training data.

Usage (from the repository root):
  python daq/analysis/check_recording.py                         newest run in data/runs
  python daq/analysis/check_recording.py data/runs/TestRun_2026-11-20_101500
  python daq/analysis/check_recording.py RUN --baseline data/baselines/TestRun_2026-11-17_124939

RUN can be the run's stem, any of its files, or a folder (its newest run is used).
With --baseline, the key numbers are shown side by side, e.g. before and after a wiring change.

What it reports:
  - The run's label (failure mode, severity, fan ID) from data/run_log.csv.
  - Fan state from the power meter (W near 0 = off), fan RPM, timing gaps and failed meter queries.
  - Accelerometers: noise, how much of it comes in bursts, kurtosis and crest factor (the
    usual early bearing-fault features, which bursts inflate), 60/180 Hz mains pickup,
    the 134.9/210.9 Hz supply tones, bursts locked to the mains cycle, and the strongest
    peaks, marked as multiples of the shaft speed (the fan, when RPM was recorded),
    mains harmonics, identical on all sensors (electrical) or different (could be mechanical).
  - Thermocouples: noise, outliers and each one's rise above the ambient thermocouple,
    which is free of the cold-junction error.
  - With the fan off, a PASS/CHECK list against the limits below.
"""
import argparse
import re
import sys
from pathlib import Path

import numpy as np
import pandas as pd
from scipy import signal, stats

ROOT = Path(__file__).resolve().parent.parent
REPO_ROOT = ROOT.parent

# Limits for a clean fan-off recording. Pure sensor noise has kurtosis 3 and no bursts.
LIMITS = {
    "kurtosis": 4.0,          # per channel, at rest
    "burst_share": 0.20,      # share of the variance outside the Gaussian core
    "tone_x_floor": 4.0,      # a mains or supply tone this many times the noise floor is "present"
    "mains_lock_p": 1e-3,     # bursts locked to the mains cycle with p below this
    "tc_spread_C": 0.5,       # spread of the TC means with the fan off (all at room temperature)
    "tc_outlier_C": 2.0,      # a reading this far from its neighbours is an outlier
}
FAN_ON_W = 5.0
TONES = {"60 Hz mains": 60.0, "180 Hz mains": 180.0, "134.9 Hz supply": 134.875, "210.9 Hz supply": 210.875}


def find_stem(arg):
    if arg is None:
        for folder in (REPO_ROOT / "data" / "runs", REPO_ROOT / "data" / "baselines"):
            stem = newest_in(folder)
            if stem:
                return stem
        sys.exit("No recordings found in data/runs or data/baselines.")
    p = Path(arg)
    if p.is_dir():
        stem = newest_in(p)
        if not stem:
            sys.exit(f"No *_accel.csv files in {p}")
        return stem
    s = re.sub(r"_(accel|tc|power|info)\.(csv|txt)$", "", str(p))
    if not Path(s + "_accel.csv").exists():
        sys.exit(f"Not found: {s}_accel.csv")
    return Path(s)


def newest_in(folder):
    files = sorted(Path(folder).glob("*_accel.csv"), key=lambda f: f.stat().st_mtime)
    return Path(str(files[-1])[: -len("_accel.csv")]) if files else None


def read_info(stem):
    info = {}
    f = Path(str(stem) + "_info.txt")
    if f.exists():
        txt = f.read_text(errors="replace")
        for key, pat in [("started", r"Started:\s*(.+)"), ("notes", r"Notes:\s*(.*)"),
                         ("fan_id", r"Fan ID:\s*(.*)"), ("failure_mode", r"Failure mode:\s*(.*)"),
                         ("severity", r"Severity:\s*(.*)"), ("tach", r"Tach:\s*(.*)"),
                         ("ambient", r"Ambient thermocouple:\s*(\w+)"),
                         ("calibration", r"calibration of (\d{4}-\d{2}-\d{2})"),
                         ("cjc", r"cold junction taken as ([\d.]+)")]:
            m = re.search(pat, txt)
            if m:
                info[key] = m.group(1).strip()
    if "ambient" not in info:   # runs from before the ambient TC was recorded: use daq_config.m
        cfg = ROOT / "daq_config.m"
        m = re.search(r'cfg\.AmbientTC\s*=\s*"(\w+)"', cfg.read_text(errors="replace")) if cfg.exists() else None
        if m:
            info["ambient"] = m.group(1)
            info["ambient_from_config"] = True
    return info


def run_label(stem):
    """The run's row in data/run_log.csv (the current labels), or None."""
    log = REPO_ROOT / "data" / "run_log.csv"
    if not log.exists():
        return None
    rows = pd.read_csv(log, dtype=str, keep_default_na=False)
    rows = rows[rows["run_id"] == Path(stem).name]
    return rows.iloc[-1].to_dict() if len(rows) else None


def rpm_metrics(stem):
    f = Path(str(stem) + "_rpm.csv")
    if not f.exists():
        return None
    r = pd.read_csv(f)
    if r.empty:
        return None
    rpm = r["RPM"].to_numpy(float)
    return {"n": len(rpm), "mean": rpm.mean(), "std": rpm.std(), "min": rpm.min(), "max": rpm.max(),
            "zeros": int(np.sum(rpm == 0)),
            "rate": len(rpm) / max(1e-9, r["elapsed_s"].iloc[-1] - r["elapsed_s"].iloc[0])}


def accel_metrics(stem, mains_hz, shaft=None):
    """shaft: (mean shaft frequency Hz, its standard deviation Hz) from the RPM file, or None."""
    a = pd.read_csv(str(stem) + "_accel.csv")
    t = a["Time_s"].to_numpy()
    fs = 1.0 / np.median(np.diff(t))
    names = [c[:-2] for c in a.columns if c.endswith("_g")]
    G = a[[n + "_g" for n in names]].to_numpy()
    G = G - np.median(G, axis=0)
    out = {"names": names, "fs": fs, "dur": len(t) / fs,
           "gaps": int(np.sum(np.abs(np.diff(t) - 1 / fs) > 0.1 / fs))}
    sig = 1.4826 * np.median(np.abs(G), axis=0)
    rms = G.std(axis=0)
    out["rms_mg"] = rms * 1e3
    out["burst_share"] = np.clip(1 - (sig / rms) ** 2, 0, 1)
    out["kurtosis"] = stats.kurtosis(G, axis=0, fisher=False)
    out["crest"] = np.abs(G).max(axis=0) / rms
    # Above 500 Hz, the fan's own shaft-speed vibration is filtered out, so this kurtosis shows
    # impulsive content (early bearing faults, or electrical bursts) even with the fan running.
    hp = signal.sosfiltfilt(signal.butter(4, 500, "highpass", fs=fs, output="sos"), G, axis=0)
    out["kurtosis_hf"] = stats.kurtosis(hp, axis=0, fisher=False)

    nper = int(min(8 * fs, len(G) // 4))
    f, P = signal.welch(G, fs=fs, nperseg=nper, axis=0)
    df = f[1] - f[0]
    floor = np.stack([signal.medfilt(P[:, c], 81) for c in range(len(names))], axis=1)
    out["floor_ug"] = np.sqrt(np.median(P[(f > 900) & (f < 1100)], axis=0)) * 1e6
    out["tones"] = {}
    for label, ft in TONES.items():
        m = (f > ft - 1) & (f < ft + 1)
        j = np.flatnonzero(m)[np.argmax(P[m].sum(axis=1))]
        out["tones"][label] = (np.sqrt(2 * P[j] * df) * 1e3, np.sqrt(P[j] / floor[j]))   # mg, x floor

    # bursts locked to the mains cycle (Rayleigh test on the burst start phases)
    out["mains_p"] = []
    for c in range(len(names)):
        idx = np.flatnonzero(np.abs(G[:, c]) > 6 * sig[c])
        if len(idx) < 20:
            out["mains_p"].append(1.0)
            continue
        starts = idx[np.r_[True, np.diff(idx) > 0.010 * fs]] / fs
        R = np.abs(np.mean(np.exp(2j * np.pi * mains_hz * starts)))
        out["mains_p"].append(float(np.exp(-len(starts) * R ** 2)))

    # strongest peaks of the average spectrum, and whether they are the same on every sensor
    pm = P.mean(axis=1)
    fl = signal.medfilt(pm, 81)
    pk, _ = signal.find_peaks(pm / fl, height=10, distance=max(1, int(0.5 / df)))
    pk = pk[(f[pk] > 2) & (f[pk] < 0.4 * fs)]
    pk = pk[np.argsort(pm[pk])[::-1][:8]]
    coh = []
    for i in range(len(names)):
        for k in range(i + 1, len(names)):
            coh.append(signal.coherence(G[:, i], G[:, k], fs=fs, nperseg=nper)[1])
    coh = np.min(coh, axis=0) if coh else np.ones_like(f)
    out["peaks"] = []
    for j in pk:
        n_h = round(f[j] / mains_hz)
        on_mains = n_h >= 1 and abs(f[j] - n_h * mains_hz) <= 0.3 + df
        n_s = round(f[j] / shaft[0]) if shaft and shaft[0] > 0 else 0
        # The tolerance grows with the order, as the speed drifts during a run, so high orders
        # can match by chance; check those against the blade count or a fan-off run.
        on_shaft = 1 <= n_s <= 30 and abs(f[j] - n_s * shaft[0]) <= 2 * df + 2 * n_s * shaft[1] + 0.002 * f[j]
        if on_mains:   # mains is exact and known, so it wins when both match
            kind = f"at {n_h} x mains frequency -> likely mains pickup on the sensors that show it"
            if on_shaft:
                kind += f" (also near {n_s} x shaft speed)"
        elif on_shaft:
            kind = f"at {n_s} x shaft speed -> likely the fan" + (
                "" if n_s <= 4 else " (blade pass if the impeller has this many blades)")
        elif coh[j] > 0.7:
            kind = "same on all sensors -> electrical"
        else:
            kind = "differs between sensors -> could be mechanical"
        out["peaks"].append((f[j], np.sqrt(2 * P[j] * df) * 1e3, np.sqrt(pm[j] / fl[j]), kind))
    return out


def tc_metrics(stem, ambient=None):
    f = Path(str(stem) + "_tc.csv")
    if not f.exists():
        return None
    c = pd.read_csv(f)
    names = [x[:-5] for x in c.columns if x.endswith("_degC")]
    T = c[[n + "_degC" for n in names]].to_numpy()
    fs = 1 / np.median(np.diff(c["Time_s"]))
    k = max(1, int(round(fs)))
    nb = len(T) // k
    med = pd.DataFrame(T).rolling(17, center=True, min_periods=1).median().to_numpy()
    mean = np.nanmean(T, axis=0)
    # Rise above the ambient thermocouple. All channels share the cold-junction error, so the
    # rise is free of it, unlike the absolute temperatures.
    rise = mean - mean[names.index(ambient)] if ambient in names else np.full(len(names), np.nan)
    return {"names": names, "mean": mean, "std": np.nanstd(T, axis=0), "rise": rise, "ambient": ambient,
            "std_1s": np.nanstd(T[: nb * k].reshape(nb, k, -1).mean(axis=1), axis=0),
            "outliers": np.sum(np.abs(T - med) > LIMITS["tc_outlier_C"], axis=0),
            "nan": np.sum(np.isnan(T), axis=0), "fs": fs}


def power_metrics(stem):
    f = Path(str(stem) + "_power.csv")
    if not f.exists():
        return None
    p = pd.read_csv(f)
    st = p["status"].astype("string").fillna("").str.strip()
    out = {"rows": len(p), "failed": int((st == "query_failed").sum()),
           "flagged": int((st != "").sum()), "W": p["W"].mean(), "I": p["I"].mean(),
           "PF": p["PF"].mean(), "FREQ": p["FREQ"].mean(),
           "rate": len(p) / max(1e-9, p["elapsed_s"].iloc[-1] - p["elapsed_s"].iloc[0])}
    ok = p["I"] > 0
    err = (p["W"] / (p["V"] * p["I"]) - p["PF"]).abs()[ok]
    el = p["elapsed_s"][ok]
    out["settle_s"] = float(el[err > 0.01].max()) if (err > 0.01).any() else 0.0
    return out


W = 13   # column width


def cols(vals, f="{:.2f}"):
    return "".join(f.format(v).rjust(W) for v in vals)


def report(stem, base=None):
    info = read_info(stem)
    label = run_label(stem)
    pw = power_metrics(stem)
    rp = rpm_metrics(stem)
    mains = pw["FREQ"] if pw and np.isfinite(pw["FREQ"]) else 60.0
    shaft = (rp["mean"] / 60, rp["std"] / 60) if rp and rp["mean"] > 0 else None
    ac = accel_metrics(stem, mains, shaft)
    tc = tc_metrics(stem, info.get("ambient"))
    fan_on = None if pw is None or not np.isfinite(pw["W"]) else bool(pw["W"] > FAN_ON_W)

    print(f"Run:         {stem}")
    print(f"Started:     {info.get('started', '?')}   calibration: {info.get('calibration', '?')}")
    if label:
        upd = f"  (relabelled {label['label_updated']})" if label.get("label_updated") else ""
        print(f"Label:       {label['failure_mode']}, severity {label['severity']}, {label['fan_id']}"
              f"   notes: {label['notes'] or '-'}{upd}   [data/run_log.csv]")
    elif "failure_mode" in info:
        print(f"Label:       {info['failure_mode']}, severity {info.get('severity', '?')}, "
              f"{info.get('fan_id', '?')}   notes: {info.get('notes') or '-'}   [_info.txt; not in run_log.csv]")
    else:
        print(f"Label:       none (recorded before run labels)   notes: {info.get('notes') or '-'}")
    state = "unknown (no meter data)" if fan_on is None else (
        f"ON  ({pw['W']:.1f} W, {pw['I']:.3f} A, PF {pw['PF']:.3f})" if fan_on else f"OFF ({pw['W']:.1f} W)")
    print(f"Fan:         {state}")
    if rp:
        print(f"RPM:         mean {rp['mean']:.0f} (shaft {rp['mean'] / 60:.2f} Hz), range {rp['min']:.0f}-{rp['max']:.0f}, "
              f"std {rp['std']:.1f}, {rp['n']} readings at {rp['rate']:.1f} Hz" + (f", {rp['zeros']} zero" if rp["zeros"] else ""))
    else:
        print(f"RPM:         not recorded (tach: {info.get('tach', 'not connected')})")
    print(f"Timing:      accel {ac['fs']:.0f} S/s, {ac['dur']:.1f} s, {ac['gaps']} gaps", end="")
    if tc:
        print(f" | TC {tc['fs']:.1f} S/s", end="")
    if pw:
        print(f" | meter {pw['rate']:.2f} Hz, {pw['failed']} failed queries, {pw['flagged']} flagged", end="")
        if pw["settle_s"] > 0:
            print(f", I/PF settling until {pw['settle_s']:.0f} s (drop that part)", end="")
    print()

    b = accel_metrics(base, mains) if base else None
    names = "".join(n.rjust(W) for n in ac["names"])
    print(f"\n{'Accelerometers':36s}{names}" + (f"   | baseline {Path(base).name}" if b else ""))
    rows = [("noise RMS (mg)", "rms_mg", "{:.2f}"), ("share of noise in bursts", "burst_share", "{:.0%}"),
            ("kurtosis (clean = 3)", "kurtosis", "{:.2f}"),
            ("kurtosis above 500 Hz (clean = 3)", "kurtosis_hf", "{:.2f}"), ("crest factor", "crest", "{:.2f}"),
            ("floor at 1 kHz (ug/rtHz)", "floor_ug", "{:.0f}")]
    for label, key, f in rows:
        print(f"  {label:34s}{cols(ac[key], f)}" + (f"   | {cols(b[key], f)}" if b else ""))
    for label in TONES:
        amp, x = ac["tones"][label]
        line = f"  {label + ' mg (x floor)':34s}" + "".join(f"{a:.2f} ({r:.0f}x)".rjust(W) for a, r in zip(amp, x))
        if b:
            line += "   | " + cols(b["tones"][label][0])
        print(line)
    print(f"  {'bursts locked to mains (p)':34s}" + cols(ac["mains_p"], "{:.0e}")
          + (f"   | {cols(b['mains_p'], '{:.0e}')}" if b else ""))
    print(f"\n  Strongest peaks, mg on {' / '.join(ac['names'])}:")
    for fr, amp, x, kind in ac["peaks"]:
        print(f"    {fr:8.2f} Hz  {' / '.join(f'{a:.2f}' for a in amp):>20s}  {x:4.0f}x floor  {kind}")
    if not ac["peaks"]:
        print("    none clearly above the noise floor")

    if tc:
        amb = tc["ambient"]
        src = " (ambient TC from daq_config.m)" if info.get("ambient_from_config") else ""
        print(f"\n{'Thermocouples' + src:36s}" + "".join((n + (" amb" if n == amb else "")).rjust(W) for n in tc["names"]))
        print(f"  {'mean (C)':34s}{cols(tc['mean'])}")
        if amb in tc["names"]:
            print(f"  {'rise above ' + amb + ' (C)':34s}{cols(tc['rise'], '{:+.2f}')}")
        print(f"  {'noise per reading (C)':34s}{cols(tc['std'])}")
        print(f"  {'noise after 1 s average (C)':34s}{cols(tc['std_1s'])}")
        print(f"  {'outliers > 2 C':34s}{cols(tc['outliers'], '{:d}')}")
        print(f"  {'NaN readings (open TC?)':34s}{cols(tc['nan'], '{:d}')}")

    if fan_on is False:
        print("\nFan-off checks (PASS = clean enough to train on):")
        checks = []
        for i, n in enumerate(ac["names"]):
            checks.append((ac["kurtosis"][i] <= LIMITS["kurtosis"], f"{n} kurtosis {ac['kurtosis'][i]:.2f} <= {LIMITS['kurtosis']}"))
            checks.append((ac["burst_share"][i] <= LIMITS["burst_share"], f"{n} bursts {ac['burst_share'][i]:.0%} of noise <= {LIMITS['burst_share']:.0%}"))
            checks.append((ac["mains_p"][i] >= LIMITS["mains_lock_p"], f"{n} no bursts locked to mains (p = {ac['mains_p'][i]:.0e})"))
            for label in TONES:
                x = ac["tones"][label][1][i]
                checks.append((x <= LIMITS["tone_x_floor"], f"{n} {label} {x:.1f}x floor <= {LIMITS['tone_x_floor']:.0f}x"))
        if tc:
            if tc["ambient"] in tc["names"]:
                for n, r in zip(tc["names"], tc["rise"]):
                    if n != tc["ambient"]:
                        checks.append((abs(r) <= LIMITS["tc_spread_C"], f"{n} reads {r:+.2f} C from {tc['ambient']} "
                                       f"(<= {LIMITS['tc_spread_C']} C; with the fan off all should match)"))
            else:
                spread = np.nanmax(tc["mean"]) - np.nanmin(tc["mean"])
                checks.append((spread <= LIMITS["tc_spread_C"], f"TC spread {spread:.2f} C <= {LIMITS['tc_spread_C']} C"))
            checks.append((np.all(tc["outliers"] == 0), f"no TC outliers ({int(tc['outliers'].sum())})"))
        for ok, text in checks:
            print(f"  {'PASS ' if ok else 'CHECK'}  {text}")
        print(f"  {sum(ok for ok, _ in checks)}/{len(checks)} passed")
    elif fan_on:
        if shaft:
            print("\nFan on: peaks marked 'shaft speed' are likely the fan. If none are well above the floor,\n"
                  "the sensors are not picking up the fan (check the mounting). With the fan running, the\n"
                  "plain kurtosis and burst share are diluted by its shaft-speed vibration; use the kurtosis\n"
                  "above 500 Hz, which should be near 3 unless something impulsive (electrical bursts, or a\n"
                  "bearing fault) is present.")
        else:
            print("\nFan on: look for peaks marked 'could be mechanical' well above the floor (shaft speed,\n"
                  "blade pass and their harmonics). If every strong peak is 'electrical', the sensors\n"
                  "are not picking up the fan. Recording RPM marks the shaft-speed peaks for you.")
    if tc and np.isfinite(tc["mean"]).any() and "cjc" in info and tc["ambient"] in tc["names"]:
        amb_c = tc["mean"][tc["names"].index(tc["ambient"])]
        print(f"\nNote: {tc['ambient']} (ambient) reads {amb_c:.1f} C with the cold junction assumed at {info['cjc']} C. "
              "Absolute temperatures\ncan be off by a few degrees; rises above ambient are not affected.")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("run", nargs="?", help="run stem, one of its files, or a folder")
    ap.add_argument("--baseline", help="another run to compare against")
    args = ap.parse_args()
    report(find_stem(args.run), find_stem(args.baseline) if args.baseline else None)


if __name__ == "__main__":
    main()

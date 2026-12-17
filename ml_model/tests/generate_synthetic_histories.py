"""Synthetic run-to-threshold histories in recordRun's exact file formats, to rehearse the degradation
pipeline without the rig: train_models.py --task degradation, then predict_trajectory_rul.py on fans it has not seen.

  python ml_model/tests/generate_synthetic_histories.py                 into a new folder in the temp folder
  python ml_model/tests/generate_synthetic_histories.py --out <folder>  into <folder> (new or empty)
  python ml_model/tests/generate_synthetic_histories.py --check         and check the pipeline reads them back
  python ml_model/tests/generate_synthetic_histories.py --plan-only     print the planned readings, write nothing

then, with the config.toml it writes into the folder:

  python ml_model/train_models.py --config <folder>/config.toml --task degradation
  python ml_model/predict_trajectory_rul.py --config <folder>/config.toml --fan fan01_T6 fan01_T7 --plot

The folder gets data/ (run_log.csv and runs/, like the DAQ data folder; about 480 MB), config.toml
(the ml_model settings with data_dir = data, no failures file, and fans = fan01_T1-T5 so T6 and T7
stay out of training), and truth.csv (the planned HI of every run). train_models.py writes to its output/.

The histories follow the README's plan ("RUL without failed fans"):
  * one fan_id per history (fan01_T1..T7): step 0 healthy, then mass added in steps at one blade and
    radius, each step `ratio` x the last, the first 5 % of M_fail;
  * AccelB 1x = |residual unbalance (9.5 mg, random angle per history) + added mass (fixed angle)|,
    the added mass scaled so 100 % of M_fail alone gives 4.5 mm/s at 1500 RPM (101.9 mg), with 3 %
    multiplicative reading noise per run; AccelA and AccelC carry 0.4x and 0.6x of it; 2 mg noise;
  * each history ends at its first reading at or above 4.5 mm/s (AccelB 1x velocity as the pipeline
    measures it), except T7, stopped part way (5-6 readings, 2-3 past the 0.8 mm/s onset): a fan
    that is still degrading.
Runs are 18 s (the pipeline uses two 5 s windows of each), dated 2026-11-20, in the formats of
lib/acquireRun.m and the 2026-11-17 recordings. The seed is fixed, so the same files come out every
time; another --seed gives other histories.
"""
from __future__ import annotations

import argparse
import datetime as dt
import math
import re
import sys
import tempfile
from pathlib import Path

import numpy as np

ML_FOLDER = Path(__file__).resolve().parent.parent

# -- recording ---------------------------------------------------------------------------------
FS = 8000                      # accelerometer S/s after decimation
DURATION_S = 18.0              # the pipeline skips 10 s and uses 5 s windows half overlapping: 2 windows
TC_RATE = 8                    # thermocouple S/s
SENSORS = ("AccelA", "AccelB", "AccelC")
# Calibration copied from TestRun_2026-11-17_160001_info.txt: sensitivity V/g, zero-g V
CAL = {"AccelA": (0.0389, 2.45649), "AccelB": (0.0389, 2.41628), "AccelC": (0.0389, 2.45357)}
DC_G = {"AccelA": 0.002, "AccelB": 0.965, "AccelC": -0.03}       # gravity and offsets, as recorded
AXIS_GAIN = {"AccelA": 0.4, "AccelB": 1.0, "AccelC": 0.6}         # 1x on A and C relative to B
AXIS_PHASE = {"AccelA": 1.1, "AccelB": 0.0, "AccelC": -0.7}       # rad, relative to B
NOISE_MG = 2.0                                                    # broadband, rms per axis
WINDOWS = [(10.0, 15.0), (12.5, 17.5)]                            # what config.toml [windows] gives

# -- the test plan (README "RUL without failed fans") --------------------------------------------
G0 = 9.80665
RPM_NOMINAL = 1500
THRESHOLD_MM_S = 4.5
ONSET_MM_S = 0.8
MG_PER_MM_S_1500 = 2 * math.pi * (RPM_NOMINAL / 60) * math.sqrt(2) / G0   # 22.65 mg per mm/s at 25 Hz
MG_AT_MFAIL = THRESHOLD_MM_S * MG_PER_MM_S_1500                          # 101.94 mg
RESIDUAL_MG = 9.5              # the fan's own unbalance: about 0.42 mm/s healthy
READ_NOISE = 0.03              # multiplicative, per run
M_FAIL_G = 6.0                 # mass at RADIUS_MM that alone reaches the threshold
RADIUS_MM = 80
FIRST_SHARE = 0.05
HISTORIES = [  # fan_id, ratio, readings to keep (None = until the threshold)
    ("fan01_T1", 1.3, None), ("fan01_T2", 1.6, None), ("fan01_T3", 1.2, None),
    ("fan01_T4", 1.45, None), ("fan01_T5", 1.8, None), ("fan01_T6", 1.4, None),
    ("fan01_T7", 1.35, "partial"),
]
DAY_START = dt.datetime(2026, 11, 20, 8, 30, 0)

INFO_TEMPLATE = """NI1082 combined acquisition
Started: {started}
Accelerometer rate: 8000 S/s
Thermocouple rate: 8 S/s
Requested duration: {duration:g} s
Fan ID: {fan_id}
Failure mode: {mode}
Severity: {severity} ({severity_text})
Notes: {notes}
Tach: COM3
Settings from daq_config.m

Accelerometers sampled at 80000 S/s, low-pass filtered and reduced by 10: flat to 3200 Hz, about 80 dB down from 4000 Hz

Accelerometers (single-position calibration of 2026-11-17; sensitivity is the datasheet value scaled to an assumed 4.86 V supply)
Name, Device, Channel, Range_V, Sensitivity_V_per_g, ZeroG_V
AccelA, PXI1Slot3, ai0, [-5 5], 0.0389, 2.45649
AccelB, PXI1Slot3, ai1, [-5 5], 0.0389, 2.41628
AccelC, PXI1Slot3, ai2, [-5 5], 0.0389, 2.45357

Type T thermocouples (cold junction taken as 22 deg C)
Ambient thermocouple: TC_C
Name, Device, Channel, Range_V, Location
TC_A, PXI1Slot2, ai1, [-0.1 0.1], not recorded yet
TC_B, PXI1Slot2, ai2, [-0.1 0.1], not recorded yet
TC_C, PXI1Slot2, ai3, [-0.1 0.1], ambient air

Power meter: GPIB0::12::INSTR  Chroma ATE,66202,0,1.41
Items: V, I, W, PF, FREQ
Current correction: I, W, VA, VAR divided by 10
"""
SEVERITY_TEXT = ["none", "mild", "moderate", "severe"]
LOG_HEADER = ("run_id,start_time,fan_id,failure_mode,severity,notes,duration_s,fan_on,mean_W,mean_RPM,"
              "ambient_C,max_rise_C,calibration_date,tach,label_updated")


def g6(x: float) -> str:
    return f"{x:.6g}"


def num(x: float) -> str:
    """recordTrajectory.m's num(): %.4g."""
    return f"{x:.4g}"


# -------------------------------------------------------------------------------------------------
# Speed and the pipeline's HI for one run
# -------------------------------------------------------------------------------------------------

def speed_profile(rng: np.random.Generator) -> dict:
    """Shaft speed: a base near 1500 plus a slow wander under 1 RPM; the tach's integer readings."""
    return {"base": RPM_NOMINAL + rng.uniform(0.0, 3.0),
            "wander": [(rng.uniform(0.3, 0.7), rng.uniform(5.0, 9.0), rng.uniform(0, 2 * np.pi)),
                       (rng.uniform(0.2, 0.4), rng.uniform(2.0, 3.5), rng.uniform(0, 2 * np.pi))],
            "tach_t0": -0.022 + rng.uniform(-0.03, 0.03),
            "tach_noise": rng.normal(0.0, 0.3, 200)}


def true_rpm(sp: dict, t: np.ndarray) -> np.ndarray:
    r = np.full(np.shape(t), sp["base"], float)
    for amp, period, ph in sp["wander"]:
        r = r + amp * np.sin(2 * np.pi * t / period + ph)
    return r


def tach_readings(sp: dict) -> tuple[np.ndarray, np.ndarray]:
    """5 per second, elapsed_s from the trigger (the first slightly before it), integer RPM."""
    t = sp["tach_t0"] + 0.2 * np.arange(int((DURATION_S + 0.03 - sp["tach_t0"]) / 0.2) + 1)
    rpm = np.rint(true_rpm(sp, t) + sp["tach_noise"][: t.size]).astype(int)
    return t, rpm


def pipeline_hi(amp_mg: float, sp: dict) -> float:
    """AccelB 1x velocity as train_models.py gets it: per window the order-1 amplitude at the tach's mean
    speed, converted to mm/s; the run's reading is the median over its windows."""
    t, rpm = tach_readings(sp)
    v = []
    for t0, t1 in WINDOWS:
        f = rpm[(t >= t0) & (t < t1)].mean() / 60.0
        v.append(amp_mg * G0 / (2 * np.pi * f * np.sqrt(2)))
    return float(np.median(v))


# -------------------------------------------------------------------------------------------------
# The plan: every run's labels and 1x amplitude
# -------------------------------------------------------------------------------------------------

def plan_histories(seed: int) -> list[dict]:
    rng = np.random.default_rng(seed)
    runs = []
    clock = DAY_START
    for h, (fan_id, ratio, keep) in enumerate(HISTORIES):
        if h:
            clock += dt.timedelta(seconds=int(rng.uniform(480, 720)))   # remove masses, next blade
        blade = h + 1
        residual_angle = rng.uniform(0, 2 * np.pi)                     # relative to this blade
        residual = RESIDUAL_MG * np.exp(1j * residual_angle)
        hist = []
        total = 0.0
        step = 0
        while True:
            added = 0.0 if step == 0 else round(FIRST_SHARE * M_FAIL_G * ratio ** (step - 1), 2)
            total = round(total + added, 2)
            vector = residual + MG_AT_MFAIL * total / M_FAIL_G         # added mass at angle 0
            amp_true = abs(vector)
            amp = amp_true * (1 + READ_NOISE * rng.standard_normal())
            sp = speed_profile(rng)
            hi = pipeline_hi(amp, sp)
            notes = (f"step={step}; added_g={num(added)}; total_g={num(total)}; "
                     f"radius_mm={num(RADIUS_MM)}; blade={blade}")
            hist.append({"fan_id": fan_id, "ratio": ratio, "step": step, "added_g": added, "total_g": total,
                         "share_of_mfail": total / M_FAIL_G, "residual_angle_deg": np.degrees(residual_angle),
                         "amp_true_mg": amp_true, "amp_mg": amp, "speed": sp, "hi_mm_s": hi,
                         "phase0": rng.uniform(0, 2 * np.pi),
                         "mode": "healthy" if step == 0 else "imbalance", "severity": 0 if step == 0 else 1,
                         "notes": notes, "blade": blade})
            if hi >= THRESHOLD_MM_S or step > 60:
                break
            step += 1
        if keep == "partial":
            hist = partial(hist)
        for r in hist:
            r["start"] = clock
            clock += dt.timedelta(seconds=int(DURATION_S + 60 + rng.uniform(60, 150)))   # settle, add mass
        runs += hist
    for i, r in enumerate(runs):
        r["run_id"] = "TestRun_" + r["start"].strftime("%Y-%m-%d_%H%M%S")
        r["index"] = i
    ids = [r["run_id"] for r in runs]
    assert len(set(ids)) == len(ids), "duplicate run IDs"
    return runs


def partial(hist: list[dict]) -> list[dict]:
    """A history stopped part way: 5 or 6 readings, 2-3 of them after the onset reading, all below
    the threshold."""
    hi = np.array([r["hi_mm_s"] for r in hist])
    above = np.flatnonzero(hi >= ONSET_MM_S)
    k_on = int(above[0]) if above.size else -1
    n = {1: 5, 2: 6, 3: 6}.get(k_on)
    if n is None or len(hist) < n or np.any(hi[:n] >= THRESHOLD_MM_S):
        raise RuntimeError(f"{hist[0]['fan_id']}: cannot stop part way as planned (onset at reading {k_on}, "
                           f"HI {np.round(hi, 2)}); try another --seed")
    return hist[:n]


# -------------------------------------------------------------------------------------------------
# Writing one run
# -------------------------------------------------------------------------------------------------

def write_run(r: dict, folder: Path, seed: int) -> dict:
    rng = np.random.default_rng([seed, 1000 + r["index"]])
    stem = folder / r["run_id"]
    sp = r["speed"]
    n = int(round(DURATION_S * FS))
    t = np.arange(n) / FS

    # Accelerometers: 1x at the instantaneous shaft speed, plus broadband noise, written as recordRun.m does
    phase = r["phase0"] + 2 * np.pi * np.cumsum(true_rpm(sp, t) / 60.0) / FS
    cols_g, cols_v = [], []
    for s in SENSORS:
        sens, zero = CAL[s]
        g = (DC_G[s] + 1e-3 * AXIS_GAIN[s] * r["amp_mg"] * np.sin(phase + AXIS_PHASE[s])
             + 1e-3 * NOISE_MG * rng.standard_normal(n))
        v = np.round(zero + g * sens, 5)       # %.6g of a ~2.4 V reading keeps 5 decimals
        cols_v.append(v)
        cols_g.append((v - zero) / sens)
    data = np.column_stack([t, *cols_g, *cols_v])
    header = ",".join(["Time_s", *[s + "_g" for s in SENSORS], *[s + "_V" for s in SENSORS]])
    with open(f"{stem}_accel.csv", "w", newline="\n") as f:
        np.savetxt(f, data, fmt=["%.11g"] + ["%.6g"] * 6, delimiter=",", header=header, comments="")

    # Tach
    tt, rpm = tach_readings(sp)
    with open(f"{stem}_rpm.csv", "w", newline="\n") as f:
        f.write("elapsed_s,RPM\n")
        f.writelines(f"{a:.3f},{b:d}\n" for a, b in zip(tt, rpm))

    # Power meter, about 2 readings a second; the trigger is about 2.3 s after "Started"
    trigger = r["start"] + dt.timedelta(seconds=2.3 + rng.uniform(0, 0.1))
    el = 0.55 + rng.uniform(0, 0.05) + np.cumsum(np.r_[0, rng.uniform(0.46, 0.51, 60)])
    el = el[el <= DURATION_S + 0.05]
    w_base = 104.5 + rng.normal(0, 0.8)
    rows = []
    watts = []
    for e in el:
        V = 120.4 + rng.normal(0, 0.05)
        W = w_base - 0.05 * e + rng.normal(0, 0.15)
        PF = 0.3835 + rng.normal(0, 0.0003)
        I = W / (V * PF)
        F = 59.98 + rng.normal(0, 0.005)
        ts = (trigger + dt.timedelta(seconds=float(e))).isoformat(timespec="milliseconds")
        rows.append(f"{ts},{e:.3f},{V:.5g},{I:.5g},{W:.5g},{PF:.4g},{F:.5g},\n")
        watts.append(float(f"{W:.5g}"))
    with open(f"{stem}_power.csv", "w", newline="\n") as f:
        f.write("timestamp,elapsed_s,V,I,W,PF,FREQ,status\n")
        f.writelines(rows)

    # Thermocouples: ambient drifting slowly through the day, single-reading noise like the rig's
    nt = int(DURATION_S * TC_RATE)
    ttc = 0.073686987162 + np.arange(nt) / TC_RATE
    hours = (r["start"] - DAY_START).total_seconds() / 3600
    amb = 19.0 + 0.3 * hours
    temps = {"TC_A": amb + 0.2 + rng.normal(0, 0.5, nt), "TC_B": amb + 0.45 + rng.normal(0, 0.5, nt),
             "TC_C": amb + rng.normal(0, 0.5, nt)}
    names = list(temps)
    tc = np.column_stack([ttc, *[temps[k] for k in names], *[(temps[k] - 22.0) * 4.06e-5 for k in names]])
    with open(f"{stem}_tc.csv", "w", newline="\n") as f:
        np.savetxt(f, tc, fmt=["%.11g"] + ["%.6g"] * 6, delimiter=",",
                   header=",".join(["Time_s", *[k + "_degC" for k in names], *[k + "_V" for k in names]]),
                   comments="")

    # Info, from the 2026-11-17 template: only the start, duration and labels change
    Path(f"{stem}_info.txt").write_text(INFO_TEMPLATE.format(
        started=r["start"].strftime("%d-%b-%Y %H:%M:%S"), duration=DURATION_S, fan_id=r["fan_id"],
        mode=r["mode"], severity=r["severity"], severity_text=SEVERITY_TEXT[r["severity"]], notes=r["notes"]),
        newline="\n")

    means = {k: float(np.mean(v)) for k, v in temps.items()}
    return {"mean_W": float(np.mean(watts)), "mean_RPM": float(rpm.mean()), "ambient_C": means["TC_C"],
            "max_rise_C": max(means["TC_A"], means["TC_B"]) - means["TC_C"]}


def log_row(r: dict, m: dict) -> str:
    q = lambda s: f'"{s}"'
    return ",".join([q(r["run_id"]), q(r["start"].strftime("%Y-%m-%dT%H:%M:%S")), q(r["fan_id"]), q(r["mode"]),
                     str(r["severity"]), q(r["notes"]), g6(DURATION_S), "1", g6(m["mean_W"]), g6(m["mean_RPM"]),
                     g6(m["ambient_C"]), g6(m["max_rise_C"]), q("2026-11-17"), q("COM3"), q("")])


def print_plan(runs: list[dict]):
    print(f"M_fail {M_FAIL_G} g at {RADIUS_MM} mm = {MG_AT_MFAIL:.2f} mg; residual {RESIDUAL_MG} mg; "
          f"threshold {THRESHOLD_MM_S} mm/s, onset {ONSET_MM_S} mm/s")
    for fan in dict.fromkeys(r["fan_id"] for r in runs):
        h = [r for r in runs if r["fan_id"] == fan]
        print(f"{fan} (ratio {h[0]['ratio']}, residual at {h[0]['residual_angle_deg']:.0f} deg from the blade): "
              + " ".join(f"{r['hi_mm_s']:.2f}" for r in h))
    hi = np.array([r["hi_mm_s"] for r in runs])
    for level in (THRESHOLD_MM_S, ONSET_MM_S):
        close = np.abs(hi / level - 1)
        print(f"closest reading to {level}: {hi[close.argmin()]:.3f} ({100 * close.min():.1f} % away)")


def write_config(folder: Path):
    """The ml_model config.toml with its paths into this folder and T6, T7 left out of training."""
    text = (ML_FOLDER / "config.toml").read_text(encoding="utf-8")
    for pattern, line in [
            (r"^data_dir = .*$", 'data_dir = "data"                        # tests/generate_synthetic_histories.py'),
            (r"^failures_file = .*$", 'failures_file = "no_failures.csv"       # does not exist: no fan has failed'),
            (r"^fans = .*$", 'fans = ["fan01_T[1-5]"]         # T6 and T7 stay out of training: they play new fans')]:
        text, n = re.subn(pattern, lambda _: line, text, count=1, flags=re.M)
        if n != 1:
            raise RuntimeError(f"{ML_FOLDER / 'config.toml'}: no line matching {pattern}")
    (folder / "config.toml").write_text(text, encoding="utf-8")


def check(folder: Path, runs: list[dict]):
    """Compute the features with the pipeline (cached in <folder>/output for train_models.py) and compare
    each run's AccelB 1x velocity with the plan."""
    sys.path.insert(0, str(ML_FOLDER))
    from fanrul.config import load_config
    from fanrul.dataset import build_feature_table
    from fanrul.degradation import health_indicator

    cfg = load_config(folder / "config.toml")
    df = build_feature_table(cfg, echo=lambda text: print(f"  {text.strip()}"))
    got = df.assign(hi=health_indicator(df, cfg["degradation"])).groupby("run_id")["hi"].median()
    planned = {r["run_id"]: r["hi_mm_s"] for r in runs}
    missing = sorted(set(planned) - set(got.index))
    worst = max(abs(got[k] / v - 1) for k, v in planned.items() if k in got.index)
    print(f"Check: the pipeline read {len(got)} of {len(planned)} runs; AccelB 1x velocity within "
          f"{100 * worst:.2f} % of the plan")
    if missing or worst > 0.01:
        raise SystemExit(f"Check failed: runs not read {missing}, worst difference {100 * worst:.2f} %")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out", help="folder to write, new or empty (default: a new folder in the temp folder)")
    ap.add_argument("--seed", type=int, default=20261120)
    ap.add_argument("--check", action="store_true",
                    help="then compute the features with the pipeline and compare them with the plan")
    ap.add_argument("--plan-only", action="store_true", help="print the planned readings, write nothing")
    args = ap.parse_args()

    runs = plan_histories(args.seed)
    print_plan(runs)
    if args.plan_only:
        return
    out = Path(args.out) if args.out else (
        Path(tempfile.gettempdir()) / f"fan_synthetic_{dt.datetime.now():%Y%m%d_%H%M%S}")
    if out.exists() and any(out.iterdir()):
        raise SystemExit(f"{out} is not empty: give a new or empty folder.")
    data = out / "data"
    (data / "runs").mkdir(parents=True, exist_ok=True)
    lines = [LOG_HEADER]
    truth = ["run_id,fan_id,step,added_g,total_g,share_of_mfail,residual_angle_deg,amp_true_mg,amp_mg,"
             "rpm_base,planned_hi_mm_s"]
    for r in runs:
        m = write_run(r, data / "runs", args.seed)
        lines.append(log_row(r, m))
        truth.append(",".join([r["run_id"], r["fan_id"], str(r["step"]), num(r["added_g"]), num(r["total_g"]),
                               g6(r["share_of_mfail"]), g6(r["residual_angle_deg"]), g6(r["amp_true_mg"]),
                               g6(r["amp_mg"]), g6(r["speed"]["base"]), g6(r["hi_mm_s"])]))
        print(f"  wrote {r['run_id']}  {r['fan_id']} step {r['step']}: {r['hi_mm_s']:.3f} mm/s")
    (data / "run_log.csv").write_text("\n".join(lines) + "\n", newline="\n")
    (out / "truth.csv").write_text("\n".join(truth) + "\n", newline="\n")
    write_config(out)
    print(f"{len(runs)} runs -> {data}")
    if args.check:
        check(out, runs)
    cfg = out / "config.toml"
    print(f'\nNext:\n  python ml_model/train_models.py --config "{cfg}" --task degradation\n'
          f'  python ml_model/predict_trajectory_rul.py --config "{cfg}" --fan fan01_T6 fan01_T7 --plot')


if __name__ == "__main__":
    main()

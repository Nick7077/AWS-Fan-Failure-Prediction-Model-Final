"""Remaining useful life (RUL) from one reading of a fan whose history is not known.

  python ml_model/predict_snapshot_rul.py --level 2.30 --rpm 1498     the RUL for AccelB 1x = 2.30 mm/s at 1498 RPM

checkFanRul.m runs this after each 60 s check recording, with the 1x measured by lib/vibration1x.m
(the same number the model's features give, within 0.02 %). It prints a few lines for the check's
report; when no RUL can be given, the last line says why.

The model is the newest output/models/degradation_*.joblib (train_models.py --task degradation makes one),
or the file given with --model. predict_trajectory_rul.py follows a fan from healthy (its history); this script has
only the current level, so it places the fan on a line with the typical growth rate of the training
histories (DegradationModel.snapshot_rul). On T1-T3, each history held out in turn, that was off by
0.70 steps on average, against 0.58 for following the fan and 1.05 for the naive guess. It cannot
tell an unusually fast or slow fan from one reading.

The model counts in steps of the test. With [report] wear_life_working_days set in config.toml, the
RUL is shown in whole working days on that ASSUMED scale, and the RUL reported is the conservative
conservative_quantile quantile of the estimates (the median is shown too); at 0, in test steps.

The model knows one speed ([degradation] speed_rpm +/- speed_tolerance_rpm, 1500 +/- 50 RPM). At other
speeds in the speed sweep (recordSpeedSweep.m; [speed] in config.toml) the reading is converted to its
1500 RPM level first (fanrul/speed.py), and the failure threshold applies where [speed] threshold_at
says; outside the sweep there is no RUL. With [speed] worst_line, a "Worst speed" line adds the RUL
the fan would have if it were run at the sweep's most sensitive speed from now on.
"""
import argparse
import math
from pathlib import Path

from fanrul.config import load_config
from fanrul.speed import SpeedError, load_correction, reference_level
from predict_trajectory_rul import days, days_phrase, find_model, load_model, rul_scale, time_unit, with_model_settings

LABEL = "RUL           "      # the report's label column (checkFanRul.m prints the other rows)
INDENT = " " * len(LABEL)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--level", type=float, required=True,
                    help="the health indicator now: the model's sensor 1x velocity in mm/s")
    ap.add_argument("--rpm", type=float, help="speed the reading was taken at (the model's, or one in the "
                                              "speed sweep)")
    ap.add_argument("--model", help="saved model (default: the newest output/models/degradation_*.joblib)")
    ap.add_argument("--config", help="settings file (default: config.toml next to this script)")
    ap.add_argument("--output", help="folder holding models/ (default: [paths] output_dir)")
    args = ap.parse_args()

    cfg = load_config(args.config)
    if args.output:
        cfg["paths"]["output_dir"] = Path(args.output).resolve()
    path = find_model(args.model, Path(cfg["paths"]["output_dir"]))
    bundle = load_model(path)
    model = bundle["model"]
    cfg, _ = with_model_settings(cfg, bundle)
    dcfg = cfg["degradation"]
    unit = "test steps" if time_unit(dcfg)[0] == "steps" else time_unit(dcfg)[0]
    interval = dcfg.get("interval", 0.9)
    d = model.describe()
    names = ", ".join(str(h).split("_")[-1] for h in model.histories["history"])
    level = args.level

    if not math.isfinite(level):
        raise SystemExit(f"{LABEL}none: no 1x reading (no speed from the tach?)")
    corr, why = load_correction(cfg)                          # [speed]: from config.toml, not the model
    try:
        adj = reference_level(level, args.rpm, model.threshold, dcfg, corr,
                              cfg.get("speed", {}).get("threshold_at", "reference"), why)
    except SpeedError as e:
        raise SystemExit(f"{LABEL}none: {e}")
    print_speed(adj, model, dcfg, corr)
    hi, at = adj["hi"], f" at {dcfg['speed_rpm']:g} RPM" if adj["corrected"] else ""

    sc = rul_scale(cfg, model)      # [report]: from config.toml, not the model
    p = model.snapshot_rul(hi, interval=interval, safe_quantile=sc["q"], threshold=adj["threshold"])
    if p["status"] == "failed":
        print(f"{LABEL}0: at or above the failure threshold ({limit_text(adj, model, dcfg)}). Stop the fan.")
    elif sc["days"]:
        k = sc["per_unit"]
        if p["status"] == "below onset":
            print(f"{LABEL}none yet: {hi:.2f} mm/s{at} is in the healthy range (below the {model.onset:g} mm/s "
                  f"onset),")
            print(f"{INDENT}so there is no wear trend to extrapolate. From the onset, a typical fan is assumed")
            print(f"{INDENT}to reach the threshold in about {sc['life']:g} working days.")
        else:
            print(f"{LABEL}{days_phrase(p['safe'] * k)} (conservative: {1 - sc['q']:.0%} of the model's "
                  f"estimates are longer)")
            print(f"{INDENT}median estimate {days(p['rul'] * k)} working days, from this one reading at the typical")
            print(f"{INDENT}growth rate ({d['b']:.2f} +/- {d['b_sd']:.2f} per test step, from {names})")
            print(f"{INDENT}ASSUMED scale: a typical fan wears from the onset to the threshold in "
                  f"{sc['life']:g} working days,")
            print(f"{INDENT}so 1 test step = {k:.1f} working days ([report] in ml_model\\config.toml)")
            if sc["q"] <= 0.05:
                print(f"{INDENT}(tested on T1-T3, each held out: never longer than the true RUL; on average")
                print(f"{INDENT}0.9 test steps = {0.9 * k:.0f} working days early)")
            untested_note(adj, model, dcfg)
    elif p["status"] == "below onset":
        print(f"{LABEL}none yet: {hi:.2f} mm/s{at} is in the healthy range (below the {model.onset:g} mm/s "
              f"onset),")
        print(f"{INDENT}so there is no wear trend to extrapolate. From the onset, a typical fan reached")
        print(f"{INDENT}the threshold in about {d['time_to_threshold']:.1f} {unit}.")
    else:
        print(f"{LABEL}about {p['rul']:.1f} {unit} (range {p['low']:.1f} to {p['high']:.1f})")
        print(f"{INDENT}from this one reading at the typical growth rate ({d['b']:.2f} +/- {d['b_sd']:.2f} "
              f"per step, from {names})")
        print(f"{INDENT}(tested on T1-T3: off by 0.7 steps on average; the range held the true RUL "
              f"62 % of the time)")
        untested_note(adj, model, dcfg)
    if p["status"] == "degrading":
        print_worst(adj, model, corr, cfg.get("speed", {}), sc, interval)


def print_worst(adj: dict, model, corr, scfg: dict, sc: dict, interval: float) -> None:
    """[speed] worst_line: the RUL if the fan were run at the sweep's most sensitive speed from now on,
    beside the RUL as threshold_at defines it, so the speed risk shows without replacing the
    definition the model was tested on. Only when that speed's limit is lower than the one applied."""
    if corr is None or not scfg.get("worst_line", True) or adj["mode"] == "worst":
        return
    w_rpm, w_f = corr.worst()
    thr = model.threshold * w_f                 # the limit at w_rpm, on the model's scale
    if thr >= adj["threshold"] - 1e-9 or (model.onset and thr <= model.onset):
        return
    print(f"Worst speed   if run at {w_rpm:.0f} RPM from now on (the sweep's most sensitive speed), it would "
          f"read {adj['hi'] / w_f:.2f} mm/s")
    if adj["hi"] >= thr:
        print(f"{INDENT}at or above the {model.threshold:g} mm/s limit already: keep it away from that speed")
        return
    q = model.snapshot_rul(adj["hi"], interval=interval, safe_quantile=sc["q"], threshold=thr)
    if sc["days"]:
        k = sc["per_unit"]
        print(f"{INDENT}and reach {model.threshold:g} mm/s in {days_phrase(q['safe'] * k)} "
              f"(median {days(q['rul'] * k)})")
    else:
        print(f"{INDENT}and reach {model.threshold:g} mm/s in about {q['rul']:.1f} test steps "
              f"(range {q['low']:.1f} to {q['high']:.1f})")


def print_speed(adj: dict, model, dcfg: dict, corr) -> None:
    """The speed correction's lines, when the reading was converted or the threshold moved."""
    ref = dcfg["speed_rpm"]
    if adj["corrected"]:
        f, lo, hi = adj["factor"], adj["factor_low"], adj["factor_high"]
        print(f"Speed corr.   at {adj['rpm']:.0f} RPM the same imbalance reads {1 / f:.2f}x its {ref:g} RPM level "
              f"(speed sweep, {corr.range_text()}),")
        print(f"{INDENT}so {adj['level']:.2f} mm/s here = {adj['hi']:.2f} mm/s at {ref:g} RPM "
              f"(between {adj['level'] * lo:.2f} and {adj['level'] * hi:.2f}: the sweep has no phase)")
    if adj["corrected"] or adj["threshold"] != model.threshold:
        print(f"Limit         {limit_text(adj, model, dcfg)}")


def limit_text(adj: dict, model, dcfg: dict) -> str:
    """Where the failure threshold applies, and its level on the model's scale."""
    ref, thr = dcfg["speed_rpm"], model.threshold
    if adj["mode"] == "worst" and adj["threshold"] != thr:
        return (f"{thr:g} mm/s at {adj['threshold_rpm']:.0f} RPM, the sweep's most sensitive speed "
                f"= {adj['threshold']:.2f} mm/s at {ref:g} RPM")
    if adj["mode"] == "running" and adj["corrected"]:
        return f"{thr:g} mm/s at the running speed, {adj['rpm']:.0f} RPM = {adj['threshold']:.2f} mm/s at {ref:g} RPM"
    if adj["corrected"]:
        return f"{thr:g} mm/s at {ref:g} RPM (the imbalance judged as if the fan ran at {ref:g} RPM)"
    return f"{thr:g} mm/s"


def untested_note(adj: dict, model, dcfg: dict) -> None:
    if adj["corrected"] or adj["threshold"] != model.threshold:
        print(f"{INDENT}(that test was at {dcfg['speed_rpm']:g} RPM only: the speed correction is not tested "
              f"on histories)")


if __name__ == "__main__":
    main()

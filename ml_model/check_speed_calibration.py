"""The speed correction predict_snapshot_rul.py uses, from the speed sweep (recordSpeedSweep.m), as a table.

  python ml_model/check_speed_calibration.py                 the correction from [paths] speed_sweep_log
  python ml_model/check_speed_calibration.py --log <file>    from another sweep log

For each swept speed: the healthy and mass pass readings (AccelB 1x, mm/s), how many times the mass
read the healthy level, the rig's sensitivity S (mm/s per g*mm) with its bounds (without phase, the
fan's own unbalance at an unknown angle), and the factor that converts a reading there to its level at
the model's speed (1500 RPM). If the sweep has a "check" pass (a second mass, same setup), it is put
through the correction: a good correction gives the same 1500 RPM level at every speed.
How the correction works: fanrul/speed.py. Settings: [speed] in config.toml.
"""
import argparse
from pathlib import Path

import numpy as np

from fanrul.config import load_config
from fanrul.speed import SpeedCorrection, check_pass, load_correction


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--log", help="speed sweep log (default: [paths] speed_sweep_log)")
    ap.add_argument("--config", help="settings file (default: config.toml next to this script)")
    args = ap.parse_args()

    cfg = load_config(args.config)
    if args.log:
        cfg["paths"]["speed_sweep_log"] = Path(args.log).resolve()
    corr, why = load_correction(cfg)
    if corr is None:
        raise SystemExit(f"No speed correction: {why}")
    show(corr, cfg)


def show(corr: SpeedCorrection, cfg: dict) -> None:
    ref = corr.ref_rpm
    tol = float(cfg.get("degradation", {}).get("speed_tolerance_rpm", 50))
    print(f"Speed correction from {corr.source}")
    print(f"Sensor {corr.sensor}; readings converted to {ref:g} RPM; used: {corr.range_text()} "
          f"(+/- {corr.edge_rpm:g} RPM at the ends)\n")
    print(" target    RPM  healthy    mass  mass/healthy   S (mm/s per g*mm)        factor to "
          f"{ref:g} RPM")
    print("                  mm/s     mm/s                 value  (low - high)      value  (low - high)")
    for _, r in corr.table.iterrows():
        if not np.isfinite(r["rpm"]):
            print(f"{r['rpm_set']:7d}      -  not used: {r['reason']}")
            continue
        line = (f"{r['rpm_set']:7d} {r['rpm']:6.0f}  {r['healthy_mm_s']:7.3f} {r['mass_mm_s']:7.3f}  "
                f"{r['ratio']:9.1f}x  ")
        if r["used"] and abs(r["rpm"] - ref) <= tol:
            line += f"{r['s']:8.4f}  ({r['s_low']:.4f} - {r['s_high']:.4f})   not converted (within {ref:g} +/- {tol:g})"
        elif r["used"]:
            f = corr.factor(r["rpm"])
            lo, hi = corr.factor_bounds(r["rpm"])
            line += (f"{r['s']:8.4f}  ({r['s_low']:.4f} - {r['s_high']:.4f})   {f:6.2f}  ({lo:.2f} - {hi:.2f})")
        else:
            line += f"not used: {r['reason']}"
        print(line)
    w_rpm, w_f = corr.worst()
    print(f"\nMost sensitive speed: {w_rpm:.0f} RPM (the same imbalance reads {1 / w_f:.2f}x its {ref:g} RPM level).")
    mode = cfg.get("speed", {}).get("threshold_at", "running")
    print(f'Failure threshold applies: "{mode}" ([speed] threshold_at in config.toml)')

    chk = check_pass(corr)
    if chk.empty:
        print('\nNo "check" pass in the sweep: recordSpeedSweep("check") tests the correction with a second mass.')
        return
    print(f'\nCheck pass (a second mass) through the correction: the {ref:g} RPM level should be the same at every speed')
    print(" target    RPM   g*mm  measured mm/s  at %g RPM" % ref)
    for _, r in chk.iterrows():
        at = f"{r['at_reference_mm_s']:.3f}" if r["covered"] else "outside the sweep"
        print(f"{r['rpm_set']:7d} {r['rpm']:6.0f} {r['mass_g_mm']:6.1f}  {r['level_mm_s']:13.3f}  {at}")
    v = chk.loc[chk["covered"], "at_reference_mm_s"]
    if len(v) >= 2:
        print(f"Spread: {v.min():.3f} to {v.max():.3f} mm/s ({(v.max() / v.min() - 1) * 100:.0f} % between the "
              f"lowest and the highest), mean {v.mean():.3f}")


if __name__ == "__main__":
    main()

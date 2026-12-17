"""Train the fan health models from the recorded runs and write a report.

  python ml_model/train_models.py                  update the features, then train what the data allows
  python ml_model/train_models.py --rebuild        recompute every run's features first
  python ml_model/train_models.py --task health    one part only: health, fault, rul or degradation

  health index      needs healthy runs. Scores every run against healthy runs at the same speed.
  fault classifier  needs two or more failure modes; trustworthy test results need 2+ runs of each.
  RUL model         needs fans run until they fail, with their failure times in data/failures.csv
                    (or a [rul] failure_rule in config.toml); testing it needs 2+ failed fans.
  degradation       RUL from the trend of one health indicator ([degradation]): needs 2+ degradation
                    histories (e.g. run-to-threshold tests); testing needs 3+, one reaching the threshold.

Results go to output/: features.csv, health_scores.csv, models/*.joblib, reports/report_<time>.md
"""
import argparse
import datetime as dt
from pathlib import Path

import numpy as np
import pandas as pd

from fanrul import degradation, models
from fanrul.config import load_config
from fanrul.dataset import build_feature_table, coverage, data_warnings, feature_columns, match_columns
from fanrul.health import HealthIndex


class Report:
    """Prints as it goes and keeps a Markdown copy."""

    def __init__(self):
        self.lines = []

    def __call__(self, text: str = ""):
        print(text)
        self.lines.append(text)

    def table(self, df: pd.DataFrame, fmt: str = "{:.2f}"):
        text = df.to_string(index=False, float_format=fmt.format)
        print(text)
        self.lines += ["```", text, "```"]

    def save(self, path: Path):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("\n".join(self.lines) + "\n", encoding="utf-8")


def health_section(df, cfg, rep, out, stamp):
    rep("\n## Health index")
    hcfg = cfg["health"]
    cols = match_columns(df.columns, hcfg.get("features", []))
    healthy = df[df["failure_mode"] == "healthy"]
    if healthy.empty or not cols:
        rep("No healthy runs (or no features matching [health] features): nothing to compare with.")
        return

    full = HealthIndex.from_config(cols, hcfg).fit(healthy)
    # Each healthy run is scored against the other healthy runs, so the healthy scores show how
    # much healthy runs really vary (a run scored against itself would always look perfect).
    # Other runs are scored against all healthy runs.
    scorer = {run_id: full for run_id in df["run_id"].unique()}
    for run_id in healthy["run_id"].unique():
        ref = healthy[healthy["run_id"] != run_id]
        scorer[run_id] = HealthIndex.from_config(cols, hcfg).fit(ref) if not ref.empty else None
    scores = pd.Series(np.nan, index=df.index)
    rows = []
    for run_id, part in df.groupby("run_id", sort=False):
        hi = scorer[run_id]
        if hi is not None:
            scores[part.index] = hi.score(part)
        s = scores[part.index]
        rows.append({"run": run_id, "mode": part["failure_mode"].iloc[0], "severity": part["severity"].iloc[0],
                     "RPM": part["rpm_mean"].median(), "HI median": s.median(), "HI 90%": s.quantile(0.9),
                     "furthest from healthy (z)": ", ".join(hi.top_features(part)) if hi else ""})
    df[["run_id", "fan_id", "failure_mode", "severity", "time", "rpm_mean"]].assign(
        health_index=scores).to_csv(out / "health_scores.csv", index=False)
    rep(f"Features ({len(cols)}): {', '.join(cols)}")
    rep(f"Healthy reference at: {', '.join(f'{s:.0f}' for s in full.speeds())} RPM")
    rep.table(pd.DataFrame(rows), "{:.1f}")
    rep("About 1 = like the healthy runs. Healthy runs are scored against the other healthy runs; "
        "NaN = no other healthy run at that speed to compare with.")
    rep(f"Saved {models.save(full, 'health_index', cols, healthy, cfg, out / 'models', stamp).name}")


def fault_section(df, cols, cfg, rep, out, stamp):
    rep("\n## Fault classifier")
    modes = df["failure_mode"].unique()
    if len(modes) < 2:
        rep(f"Only one failure mode ({modes[0]}): nothing to tell apart yet.")
        return
    ev = models.evaluate_fault_classifier(df, cols, cfg)
    by = ev["by"]
    rep(f"Test: each {by} held out in turn, trained on the others ({df[by + '_id'].nunique()} {by}s).")
    rep.table(ev["per_group"].rename(columns={"group": by, "correct": "windows correct"}), "{:.0%}")
    rep(f"Balanced accuracy over all held-out windows: {ev['balanced_accuracy']:.0%}")
    if ev["untestable"]:
        rep(f"Not testable yet: {', '.join(ev['untestable'])} (only one {by} each). When that {by} is "
            "held out the model has never seen the class, so the score above means little.")
    model = models.train_fault_classifier(df, cols, cfg)
    imp = models.importances(model, cols, 10).rename_axis("feature").reset_index(name="importance")
    rep("Features the final model (trained on all runs) relies on most:")
    rep.table(imp, "{:.3f}")
    rep(f"Saved {models.save(model, 'fault_classifier', cols, df, cfg, out / 'models', stamp).name}")


def rul_section(df, cols, cfg, rep, out, stamp):
    rep("\n## Remaining useful life")
    labelled = df[df["rul_hours"].notna()]
    if labelled.empty:
        rep("No RUL labels yet. RUL needs fans run until they fail, with each fan's failure time in "
            "data/failures.csv (or a [rul] failure_rule in config.toml). See README.md.")
        return
    rep(f"{len(labelled)} windows from {labelled['fan_id'].nunique()} failed fan(s); "
        f"RUL {labelled['rul_hours'].min():.1f} to {labelled['rul_hours'].max():.1f} h.")
    ev = models.evaluate_rul(df, cols, cfg)
    if ev is None:
        rep("Not tested: a test holds out each failed fan in turn, so it needs at least two.")
    else:
        rep(f"Test, each fan held out: MAE {ev['MAE_hours']:.1f} h, RMSE {ev['RMSE_hours']:.1f} h")
        rep.table(ev["per_fan"], "{:.1f}")
    model = models.train_rul(df, cols, cfg)
    rep(f"Saved {models.save(model, 'rul', cols, labelled, cfg, out / 'models', stamp).name}")


def degradation_section(df, cfg, rep, out, stamp):
    rep("\n## Remaining useful life: degradation trend")
    dcfg = cfg["degradation"]
    trajs, notes = degradation.trajectories_from_table(df, dcfg)
    for note in notes:
        rep(f"- {note}")
    if not trajs:
        rep(f"No degradation histories: no fan_id matches {dcfg.get('fans', ['*'])} with runs at the "
            "[degradation] speed and failure modes. Give each run-to-threshold test its own fan_id "
            "(e.g. fan01_T1) and start it with a healthy run. See README.md.")
        return
    template = degradation.DegradationModel.from_config(dcfg)
    unit = "h" if dcfg.get("time", "step") == "clock" else f"h (1 step = {dcfg.get('step_hours', 1.0):g} h)"
    hi_name = degradation.indicator_name(dcfg)
    rep(f"HI: {hi_name}; onset {template.onset or 'none'}; failure at {template.threshold:g}; "
        f"{template.kind} model; times in {unit}.")
    rep.table(pd.DataFrame([{
        "history": tr.name, "readings": len(tr), "first HI": tr.hi[0], "last HI": tr.hi[-1],
        "onset at": tr.onset_time(template.onset), "threshold at": tr.failure_time(template.threshold)}
        for tr in trajs]))
    min_points = dcfg.get("min_points", 3)
    usable = degradation.usable_histories(trajs, template, min_points)
    if len(usable) < 2:
        rep(f"{len(usable)} history(ies) with {max(min_points, 3)}+ readings from the onset to the threshold; "
            "the prior needs at least two. Not trained.")
        return
    model = degradation.DegradationModel.from_config(dcfg).fit(trajs, min_points)
    d = model.describe()
    growth = (f"HI - phi doubles every {d['doubling_time']:.2f} h" if model.kind == "exponential"
              else f"HI grows {d['b']:.3g} per h")
    rep(f"Prior from {len(model.histories)} histories: HI about {d['start_hi']:.2f} at the onset; {growth} "
        f"(rate {d['b']:.3f} ± {d['b_sd']:.3f} per h); typical time from the onset to the threshold "
        f"{d['time_to_threshold']:.2f} h. Reading noise around the trend: {d['noise_sd']:.3f} "
        f"({'log units' if model.kind == 'exponential' else 'HI units'}).")
    ev = degradation.evaluate(trajs, dcfg)
    if ev is None:
        rep("Not tested: a test holds out each history that reaches the threshold and fits on the others, "
            "so it needs three or more histories, at least one reaching the threshold.")
    else:
        rep("Test: each history that reaches the threshold held out in turn, prior from the others, a "
            "prediction after every reading from its onset. Naive = the others' mean time from the onset "
            "to the threshold, minus the time so far.")
        rep.table(ev["summary"], "{:.2f}")
        rep.table(ev["by_history"], "{:.2f}")
        ev["rows"].to_csv(out / "degradation_predictions.csv", index=False)
    used = df[df["run_id"].isin([r for tr in trajs for r in tr.runs])]
    rep(f"Saved {models.save(model, 'degradation', [hi_name], used, cfg, out / 'models', stamp).name}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--config", help="settings file (default: config.toml next to this script)")
    ap.add_argument("--output", help="folder for the results (default: [paths] output_dir)")
    ap.add_argument("--rebuild", action="store_true", help="recompute the features of every run")
    ap.add_argument("--task", choices=["all", "health", "fault", "rul", "degradation"], default="all")
    args = ap.parse_args()

    cfg = load_config(args.config)
    if args.output:
        cfg["paths"]["output_dir"] = Path(args.output).resolve()
    out = Path(cfg["paths"]["output_dir"])
    out.mkdir(parents=True, exist_ok=True)
    stamp = dt.datetime.now().strftime("%Y-%m-%d_%H%M%S")

    rep = Report()
    rep(f"# Training report {stamp}")
    rep(f"\nRuns listed in {Path(cfg['paths']['data_dir']) / 'run_log.csv'}")
    df = build_feature_table(cfg, rebuild=args.rebuild, echo=rep)
    df.to_csv(out / "features.csv", index=False)
    cols = feature_columns(df, cfg)

    rep("\n## Data")
    rep(f"{len(df)} windows of {cfg['windows']['length_s']:g} s from {df['run_id'].nunique()} runs, "
        f"{len(cols)} features per window.")
    rep.table(coverage(df), "{:.0f}")
    for w in data_warnings(df, cfg):
        rep(f"- {w}")

    if args.task in ("all", "health"):
        health_section(df, cfg, rep, out, stamp)
    if args.task in ("all", "fault"):
        fault_section(df, cols, cfg, rep, out, stamp)
    if args.task in ("all", "rul"):
        rul_section(df, cols, cfg, rep, out, stamp)
    if args.task in ("all", "degradation"):
        degradation_section(df, cfg, rep, out, stamp)

    path = out / "reports" / f"report_{stamp}.md"
    rep.save(path)
    print(f"\nReport saved: {path}")


if __name__ == "__main__":
    main()

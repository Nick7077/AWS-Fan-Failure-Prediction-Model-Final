"""Remaining useful life (RUL) of a fan from its runs so far, with a saved degradation model.

  python ml_model/predict_trajectory_rul.py --fan fan01_T6          the RUL after each of fan01_T6's runs so far
  python ml_model/predict_trajectory_rul.py --fan fan01_T6 --plot   the same, and a figure in output/predictions/
  python ml_model/predict_trajectory_rul.py --fan fan01_T6 --show   the same, and open the figure in a window
  python ml_model/predict_trajectory_rul.py                         every fan the model's [degradation] fans match
  python ml_model/predict_trajectory_rul.py --fan fan01_T6 --brief  one line: the RUL now (recordTrajectory.m runs
                                                                    this after every step, with --data its data folder)

The model is the newest output/models/degradation_*.joblib (train_models.py --task degradation makes one),
or the file given with --model. The fan's runs are read from run_log.csv in config.toml's data
folder, and chosen and measured as the training runs were: with the model's own [windows],
[features], [calibration] and [degradation] settings, not config.toml's.

Each run is one reading of the health indicator (HI). The table gives the RUL the model would have
given after each reading, from the readings up to then, so it shows how the prediction changed as
the fan degraded; the last row is the RUL now. Before the HI reaches the onset level there is no
trend to extrapolate, and no RUL. With [degradation] time = "step" the model counts in steps of the
test, not real hours.

How the RUL is shown comes from [report] in config.toml (not the model's settings): with
wear_life_working_days set, in whole working days on that ASSUMED scale, and the RUL reported is the
conservative conservative_quantile quantile of the model's estimates (the median is shown beside it);
with it at 0, in the model's own unit, as the median and interval.
"""
import argparse
import datetime as dt
import fnmatch
import json
import math
import re
import textwrap
from pathlib import Path

import joblib
import numpy as np
import pandas as pd

from fanrul import degradation
from fanrul.config import load_config
from fanrul.dataset import build_feature_table
from fanrul.runs import read_run_log

MODEL_SETTINGS = ("windows", "features", "calibration", "degradation")

# Figure colours: one hue per role, the threshold in the "critical" status red, text in grey ink.
COLORS = {"surface": "#fcfcfb", "ink": "#0b0b0b", "ink2": "#52514e", "grid": "#e4e3df",
          "hi": "#2a78d6", "pred": "#eb6834", "fail": "#d03b3b"}


# -------------------------------------------------------------------------------------------------
# The saved model
# -------------------------------------------------------------------------------------------------

def find_model(path: str | None, out: Path) -> Path:
    """The model file given, or the newest degradation model in <out>/models."""
    if path:
        p = Path(path)
        if not p.is_file():
            raise SystemExit(f"No model file {p}")
        return p
    found = sorted((out / "models").glob("degradation_*.joblib"))   # names end in the training time
    if not found:
        raise SystemExit(f"No degradation model in {out / 'models'}. Train one first: "
                         'python ml_model/train_models.py --task degradation')
    return found[-1]


def load_model(path: Path) -> dict:
    """The saved bundle: model, training runs, settings (see fanrul.models.save). Only open model
    files you made: loading one runs code stored in it."""
    bundle = joblib.load(path)
    kind = bundle.get("kind") if isinstance(bundle, dict) else type(bundle).__name__
    if kind != "degradation":
        raise SystemExit(f"{path} is not a degradation model ({kind}). Use a degradation_*.joblib file.")
    return bundle


def with_model_settings(cfg: dict, bundle: dict) -> tuple[dict, list[str]]:
    """cfg with the model's own feature and degradation settings, so a fan is measured as the
    training fans were; and the sections where config.toml differs from them."""
    saved = bundle.get("config", {})
    cfg, differ = dict(cfg), []
    for s in MODEL_SETTINGS:
        if s not in saved:
            continue
        if json.dumps(cfg.get(s), sort_keys=True, default=str) != json.dumps(saved[s], sort_keys=True, default=str):
            differ.append(s)
        cfg[s] = saved[s]
    return cfg, differ


def time_unit(dcfg: dict) -> tuple[str, str, str]:
    """(RUL unit, the same in words, x-axis label) for the model's [degradation] time setting."""
    if dcfg.get("time", "step") == "clock":
        return "h", "hours (recording times)", "hours since the history's first run"
    step = float(dcfg.get("step_hours", 1.0))
    if step == 1:
        return "steps", "steps of the test, not real hours", "test step (one run per step)"
    return "h", f"h, 1 step = {step:g} h (steps of the test, not real hours)", f"hours (1 step = {step:g} h)"


def rul_scale(cfg: dict, model) -> dict:
    """How to show the RUL, from [report] in config.toml (not the model's own settings, so it can
    change without retraining). days: in working days, per_unit working days per unit of the model's
    time (one test step): the ASSUMED wear life over the model's typical time from the onset to the
    threshold. q: the quantile of the RUL estimates reported as the conservative RUL."""
    r = cfg.get("report", {})
    q = float(r.get("conservative_quantile", 0.05))
    if not 0 < q <= 0.5:
        raise SystemExit(f"[report] conservative_quantile must be above 0 and at most 0.5 (got {q:g})")
    life = float(r.get("wear_life_working_days", 0) or 0)
    typical = model.describe()["time_to_threshold"]
    if life > 0 and np.isfinite(typical) and typical > 0:
        return {"days": True, "life": life, "per_unit": life / typical, "q": q}
    return {"days": False, "life": 0.0, "per_unit": 1.0, "q": q}


def scale_words(sc: dict, unit: str) -> str:
    """Where the working days come from, in one line."""
    per = "test step" if unit == "steps" else unit
    return (f"working days on an ASSUMED scale: a typical fan wears from the onset to the threshold in "
            f"{sc['life']:g} working days, so 1 {per} = {sc['per_unit']:.1f} working days ([report] in config.toml)")


# -------------------------------------------------------------------------------------------------
# Text
# -------------------------------------------------------------------------------------------------

def fmt(v: float, never: str = "never") -> str:
    if v is None or np.isnan(v):
        return "-"
    return never if np.isinf(v) else f"{v:.1f}"


def days(v: float) -> str:
    """Working days for a table, rounded down to whole days (the safe side)."""
    if v is None or np.isnan(v):
        return "-"
    return "never" if np.isinf(v) else str(math.floor(v))


def days_phrase(v: float) -> str:
    """Working days in words, rounded down."""
    if np.isinf(v):
        return "no failure in sight"
    if v < 1:
        return "under 1 working day"
    d = math.floor(v)
    return f"{d} working day{'' if d == 1 else 's'}"


def headline(model, trace: pd.DataFrame, unit: str, hi_unit: str, interval: float, sc: dict | None = None) -> str:
    """The prediction now, in one line (recordTrajectory.m prints it after every step)."""
    last = trace.iloc[-1]
    n = len(trace)
    if last["status"] == "failed":
        return f"reached the failure threshold ({model.threshold:g}{hi_unit}) at reading {int(last['reading'])}: RUL 0"
    if last["status"] == "below onset":
        return (f"HI {last['hi']:.2f}{hi_unit} after {n} reading(s), below the onset ({model.onset:g}{hi_unit}): "
                "no trend yet, so no RUL")
    if np.isinf(last["rul"]):
        return (f"HI {last['hi']:.2f}{hi_unit} after {n} readings and not rising (P(rising) "
                f"{last['p_rising']:.0%}): no failure in sight")
    if sc and sc["days"]:
        k = sc["per_unit"]
        return (f"RUL {days_phrase(last['safe'] * k)} (conservative: {1 - sc['q']:.0%} of the model's estimates "
                f"are longer; median {days(last['rul'] * k)}) after {n} readings; HI {last['hi']:.2f} of "
                f"{model.threshold:g}{hi_unit}")
    return (f"RUL {last['rul']:.1f} {unit} ({interval:.0%} interval {fmt(last['low'])} to {fmt(last['high'])}) "
            f"after {n} readings; HI {last['hi']:.2f} of {model.threshold:g}{hi_unit}")


def hindsight(model, tr: degradation.Trajectory, trace: pd.DataFrame) -> dict | None:
    """For a fan that has reached the threshold: how far its predictions were from the true RUL,
    and how far a naive guess was (the training histories' mean time from onset to threshold, minus
    the time since the fan's onset), as in degradation.evaluate()."""
    d = trace[(trace["status"] == "degrading") & trace["true_rul"].notna()]
    if d.empty:
        return None
    life = pd.to_numeric(model.histories["onset_to_threshold"], errors="coerce").dropna()
    cap = 2 * max(life.max() if len(life) else 0.0, d["true_rul"].max())    # "never" counts as a big miss
    err = (d["rul"].clip(upper=cap) - d["true_rul"]).abs()
    safe = d["safe"].clip(upper=cap)
    out = {"n": len(d), "mae": float(err.mean()), "naive_life": np.nan, "naive_mae": np.nan,
           "inside": float(((d["low"] <= d["true_rul"]) & (d["true_rul"] <= d["high"])).mean()),
           "late": int((safe > d["true_rul"]).sum()),               # the conservative RUL was too long
           "margin": float((d["true_rul"] - safe).mean())}            # how early it was on average
    if len(life):
        naive = np.maximum(life.mean() - (d["t"] - tr.onset_time(model.onset)), 0.0)
        out.update(naive_life=float(life.mean()), naive_mae=float((naive - d["true_rul"]).abs().mean()))
    return out


def print_fan(model, tr, trace, unit, hi_unit, interval, trained_runs, sc: dict | None = None) -> str | None:
    """The fan's table and summary. Returns a note for the figure if the fan trained the model."""
    in_days = bool(sc and sc["days"])
    k = sc["per_unit"] if in_days else 1.0
    print(f"\n## {tr.name}: {len(tr)} reading(s)")
    note = None
    seen = [r for r in tr.runs if r in trained_runs]
    if seen:
        note = "a training history of this model: its predictions are not a test"
        print(f"Note: {len(seen)} of its {len(tr)} runs trained this model, so these predictions are not a "
              "test. train_models.py's held-out test (degradation_predictions.csv) is the fair one.")
    table = pd.DataFrame({
        "reading": trace["reading"], "run": trace["run_id"],
        f"HI{' (' + hi_unit.strip() + ')' if hi_unit else ''}": trace["hi"].map("{:.2f}".format),
        "status": trace["status"]})
    if in_days:
        table["RUL (working days)"] = (trace["safe"] * k).map(days)
        table["median"] = (trace["rul"] * k).map(days)
        if trace["true_rul"].notna().any():
            table["actual"] = (trace["true_rul"] * k).map(days)
    else:
        table[f"RUL ({unit})"] = trace["rul"].map(fmt)
        table[f"{interval:.0%} interval"] = [f"{fmt(lo)} to {fmt(hi)}" if s == "degrading" else "-"
                                             for s, lo, hi in zip(trace["status"], trace["low"], trace["high"])]
        if trace["true_rul"].notna().any():
            table["actual RUL"] = trace["true_rul"].map(fmt)
    print(table.to_string(index=False))
    later = len(tr) - len(trace)
    if later:
        print(f"({later} later reading(s), after the threshold crossing, left out)")
    print(f"\n{tr.name} now: {headline(model, trace, unit, hi_unit, interval, sc)}.")
    h = hindsight(model, tr, trace)
    if h and in_days:
        naive = (f"; a naive guess (the training histories' mean {h['naive_life'] * k:.0f} working days from onset "
                 f"to threshold) by {h['naive_mae'] * k:.0f}" if np.isfinite(h["naive_mae"]) else "")
        print(f"In hindsight, over its {h['n']} prediction(s) from the onset: the reported (conservative) RUL was "
              f"longer than the actual {h['late']} time(s), and on average {h['margin'] * k:.0f} working days "
              f"shorter. The median was off by {h['mae'] * k:.0f} working days on average{naive}.")
    elif h:
        naive = (f"; a naive guess (the training histories' mean {h['naive_life']:.1f} {unit} from onset to "
                 f"threshold) was off by {h['naive_mae']:.2f}" if np.isfinite(h["naive_mae"]) else "")
        print(f"In hindsight, over its {h['n']} prediction(s) from the onset: mean error {h['mae']:.2f} {unit}"
              f"{naive}. The true RUL was inside the {interval:.0%} interval {h['inside']:.0%} of the time.")
    return note


# -------------------------------------------------------------------------------------------------
# Figure
# -------------------------------------------------------------------------------------------------

def plot_fan(model, tr, trace, unit, x_label, hi_name, hi_unit, interval, note, step_axis, path, show,
             sc: dict | None = None):
    """Top: the HI readings, onset and threshold, the fitted trend and the predicted crossing.
    Bottom: the RUL predicted after each reading, and the true RUL once the fan has reached the
    threshold. In working days (sc), times and RULs are computed in the model's unit and drawn
    times k, and the reported (conservative) RUL is marked beside the median."""
    in_days = bool(sc and sc["days"])
    k = sc["per_unit"] if in_days else 1.0
    import matplotlib
    if not show:
        matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    from matplotlib.ticker import FixedLocator, MaxNLocator, NullLocator

    c = COLORS
    fig, (top, bot) = plt.subplots(2, 1, figsize=(9, 7.5), sharex=True, facecolor=c["surface"],
                                   gridspec_kw={"height_ratios": [3, 2]})
    for ax in (top, bot):
        ax.set_facecolor(c["surface"])
        for side in ("top", "right"):
            ax.spines[side].set_visible(False)
        for side in ("left", "bottom"):
            ax.spines[side].set_color(c["ink2"])
        ax.tick_params(colors=c["ink2"], labelsize=9)
        ax.grid(axis="y", color=c["grid"], lw=0.8)
        ax.set_axisbelow(True)

    t, hi = trace["t"].to_numpy(float), trace["hi"].to_numpy(float)
    last = trace.iloc[-1]
    thr, onset = model.threshold, model.onset
    t_on = degradation.Trajectory("", t, hi).onset_time(onset)
    crossing = tr.failure_time(thr)
    q = (1 - interval) / 2

    # -- top: HI ------------------------------------------------------------------------------------
    top.axhline(thr, color=c["fail"], lw=1.5, zorder=2)
    if onset:
        top.axhline(onset, color=c["ink2"], lw=1, ls=(0, (4, 3)), zorder=2)
    t_stop = t[-1]
    if last["status"] == "degrading":
        rest = degradation.Trajectory("", t, hi).from_onset(onset)
        mean, cov = model.posterior(rest.t, rest.hi)
        ahead = last["high"] if np.isfinite(last["high"]) else 2 * max(t[-1] - t_on, 1.0)
        t_stop = t[-1] + min(ahead, 3 * max(last["rul"], 1.0)) if np.isfinite(last["rul"]) else t[-1] + ahead
        tt = np.linspace(t_on, t_stop, 200)
        draws = np.random.default_rng(0).multivariate_normal(mean, cov, 2000)
        lines = model.trend(tt - t_on, (draws[:, :1], draws[:, 1:]))
        lo_band, hi_band = np.quantile(lines, [q, 1 - q], axis=0)
        top.fill_between(tt * k, lo_band, hi_band, color=c["hi"], alpha=0.12, lw=0, zorder=1,
                         label=f"trend, {interval:.0%} band")
        top.plot(tt * k, model.trend(tt - t_on, mean), color=c["hi"], lw=1.5, ls=(0, (5, 3)), zorder=2,
                 label="trend (prior + this fan's readings)")
        if np.isfinite(last["rul"]):
            x = t[-1] + last["rul"]
            right = min(t[-1] + last["high"], t_stop)
            top.errorbar([x * k], [thr], xerr=[[(last["rul"] - last["low"]) * k], [(right - x) * k]], fmt="D", ms=7,
                         color=c["pred"], mec=c["surface"], elinewidth=2, capsize=4, zorder=4,
                         label=f"predicted crossing (median), {interval:.0%} interval")
            if in_days:
                top.plot([(t[-1] + last["safe"]) * k], [thr], marker="s", ms=8, ls="none", color=c["fail"],
                         mec=c["surface"], zorder=5, label="reported crossing (conservative)")
    top.plot(t * k, hi, color=c["hi"], lw=2, marker="o", ms=6, mec=c["surface"], mew=1.5, zorder=3,
             label="HI, one reading per run")
    if crossing is not None:
        top.plot([crossing * k], [thr], marker="X", ms=10, color=c["ink"], mec=c["surface"], ls="none", zorder=5,
                 label="actual crossing")
    for level, text in ((thr, f"failure {thr:g}{hi_unit}"), (onset, f"onset {onset:g}{hi_unit}" if onset else "")):
        if text:
            top.annotate(text, xy=(0.01, level), xycoords=("axes fraction", "data"), ha="left", va="bottom",
                         fontsize=9, color=c["ink2"], xytext=(0, 2), textcoords="offset points")
    if model.kind == "exponential":
        lo_y = min(np.nanmin(hi), onset or np.inf) / 1.4
        top.set_yscale("log")
        top.set_ylim(lo_y, thr * 1.8)
        ticks = [v for v in (0.1, 0.2, 0.5, 1, 2, 5, 10, 20, 50) if lo_y <= v <= thr * 1.8
                 and all(abs(np.log(v / ref)) > 0.2 for ref in (thr, onset) if ref)]
        top.yaxis.set_major_locator(FixedLocator(sorted(ticks + [thr] + ([onset] if onset else []))))
        top.yaxis.set_minor_locator(NullLocator())
        top.yaxis.set_major_formatter(lambda v, _: f"{v:g}")
    else:
        top.set_ylim(min(0.0, np.nanmin(hi)), thr * 1.25)
    top.set_ylabel(hi_name + (" (log scale)" if model.kind == "exponential" else ""), color=c["ink2"])
    top.legend(loc="lower right", frameon=False, fontsize=8.5)

    # -- bottom: RUL --------------------------------------------------------------------------------
    pred = trace[trace["status"] == "degrading"]
    finite = pred[np.isfinite(pred["rul"])]
    true_t = np.array([])
    if crossing is not None:
        before = trace[trace["t"] < crossing]
        true_t = np.append(before["t"].to_numpy(float), crossing)
        bot.plot(true_t * k, np.append(before["true_rul"].to_numpy(float), 0.0) * k, color=c["ink"], lw=1.5,
                 zorder=2, label="actual RUL (in hindsight)")
    tops = [*finite["rul"], *finite["high"][np.isfinite(finite["high"])], *(crossing - true_t if len(true_t) else [])]
    y_max = (1.15 * max(tops) if tops and max(tops) > 0 else 1.0) * k
    if not finite.empty:
        bot.errorbar(finite["t"] * k, finite["rul"] * k,
                     yerr=[(finite["rul"] - finite["low"]) * k,
                           np.minimum(finite["high"] * k, y_max) - finite["rul"] * k],
                     fmt="o", ms=6, color=c["pred"], mec=c["surface"], elinewidth=1.5, capsize=3, zorder=3,
                     label=f"predicted RUL{' (median)' if in_days else ''}, {interval:.0%} interval")
        if in_days:
            bot.plot(finite["t"] * k, finite["safe"] * k, marker="s", ms=6, ls="none", color=c["fail"],
                     mec=c["surface"], zorder=4, label=f"reported RUL (conservative, {sc['q']:.0%} quantile)")
    never = pred[np.isinf(pred["rul"])]
    if not never.empty:
        bot.plot(never["t"] * k, np.full(len(never), y_max * 0.97), marker="^", ms=7, ls="none", color=c["pred"],
                 label="not rising: no failure predicted")
    x_lo = t[0] - 0.5 * (np.median(np.diff(t)) if len(t) > 1 else 1.0)
    if t_on is None or t_on > t[0]:
        edge = t[-1] + 0.5 if t_on is None else t_on - 0.5 * (t_on - t[t < t_on][-1])
        bot.axvspan(x_lo * k, edge * k, color=c["grid"], alpha=0.6, lw=0, zorder=0)
        bot.text((x_lo + edge) / 2 * k, y_max * 0.5, "below onset:\nno RUL yet", ha="center", va="center",
                 fontsize=8.5, color=c["ink2"])
    bot.set_ylim(0, y_max)
    bot.set_xlim(left=x_lo * k)
    bot.set_ylabel(f"RUL ({'working days' if in_days else unit})", color=c["ink2"])
    bot.set_xlabel(f"working days since the first reading (1 test step = {k:.1f})" if in_days else x_label,
                   color=c["ink2"])
    if step_axis and not in_days:
        bot.xaxis.set_major_locator(MaxNLocator(integer=True))
    if bot.get_legend_handles_labels()[0]:
        bot.legend(loc="upper right", frameon=False, fontsize=8.5)

    if in_days:
        sub = [f"{model.kind} degradation model; working days on an ASSUMED scale (typical wear life "
               f"{sc['life']:g} working days from onset to threshold)"]
    else:
        sub = [f"{model.kind} degradation model; RUL in {unit}" + (" of the test, not real hours" if unit == "steps" else "")]
    if note:
        sub.append(note)
    # Title and subtitle wrapped to the figure's width, the plots below them.
    title = textwrap.fill(f"{tr.name}: {headline(model, trace, unit, hi_unit, interval, sc)}", 100)
    subtitle = textwrap.fill("; ".join(sub), 130)
    fig.suptitle(title, x=0.02, y=0.985, ha="left", va="top", fontsize=11.5, color=c["ink"])
    sub_y = 0.985 - 0.026 * (title.count("\n") + 1) - 0.006
    fig.text(0.02, sub_y, subtitle, fontsize=9, color=c["ink2"], va="top")
    fig.tight_layout(rect=(0, 0, 1, sub_y - 0.021 * (subtitle.count("\n") + 1) - 0.01))
    path.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(path, dpi=150, facecolor=c["surface"])
    if not show:
        plt.close(fig)


# -------------------------------------------------------------------------------------------------

def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--fan", nargs="+", metavar="FAN_ID",
                    help="fan_id(s) to predict, e.g. fan01_T6 (* and ? match anything); "
                         "default: the fans the model's [degradation] fans setting matches")
    ap.add_argument("--model", help="saved model (default: the newest output/models/degradation_*.joblib)")
    ap.add_argument("--config", help="settings file for the data folder and run choice "
                                     "(default: config.toml next to this script)")
    ap.add_argument("--output", help="folder holding models/ and the feature cache; figures go in its "
                                     "predictions/ (default: [paths] output_dir)")
    ap.add_argument("--plot", action="store_true", help="save a figure per fan in <output>/predictions/")
    ap.add_argument("--show", action="store_true", help="also open the figures in a window")
    ap.add_argument("--rebuild", action="store_true", help="recompute the fan's features")
    ap.add_argument("--brief", action="store_true",
                    help="print only one line per fan: the prediction now (recordTrajectory.m uses this)")
    ap.add_argument("--data", help="data folder with run_log.csv and runs/ (default: config.toml's data_dir)")
    args = ap.parse_args()

    cfg = load_config(args.config)
    if args.output:
        cfg["paths"]["output_dir"] = Path(args.output).resolve()
    if args.data:
        cfg["paths"]["data_dir"] = Path(args.data).resolve()
    say = (lambda *a, **k: None) if args.brief else print   # --brief: only the one-line results
    out = Path(cfg["paths"]["output_dir"])
    path = find_model(args.model, out)
    bundle = load_model(path)
    model = bundle["model"]
    cfg, differ = with_model_settings(cfg, bundle)
    dcfg = cfg["degradation"]
    fans = args.fan or dcfg.get("fans", ["*"])
    interval = dcfg.get("interval", 0.9)
    unit, unit_words, x_label = time_unit(dcfg)
    hi_name = degradation.indicator_name(dcfg)
    hi_unit = " mm/s" if dcfg.get("indicator", "velocity") == "velocity" else ""
    sc = rul_scale(cfg, model)      # [report]: from config.toml, not the model

    hist = model.histories
    say(f"Model: {path}")
    say(f"  trained {bundle.get('created', '?')} from {len(hist)} histories ({', '.join(hist['history'])}), "
        f"{len(bundle.get('runs', []))} runs")
    say(f"  HI: {hi_name}; onset {model.onset or 'none'}; failure at {model.threshold:g}; {model.kind} model; "
        f"model time in {unit_words}")
    if sc["days"]:
        say(f"  RUL shown in {scale_words(sc, unit)}.")
        say(f"  RUL reported = the conservative {sc['q']:.0%} quantile of the model's estimates, rounded down")
    for s in differ:
        say(f"  note: config.toml's [{s}] differs from the model's; the model's is used")

    data_dir = Path(cfg["paths"]["data_dir"])
    ids = sorted(read_run_log(data_dir)["fan_id"].astype(str).unique())
    if not any(fnmatch.fnmatchcase(f, p) for f in ids for p in fans):
        raise SystemExit(f"No runs of {', '.join(fans)} in {data_dir / 'run_log.csv'}. "
                         f"fan_ids there: {', '.join(ids)}")
    say(f"\nRuns of {', '.join(fans)} listed in {data_dir / 'run_log.csv'}")
    try:
        df = build_feature_table(cfg, rebuild=args.rebuild, echo=say, fans=fans)
    except RuntimeError as err:
        raise SystemExit(f"{err} (all of {', '.join(fans)}'s runs were left out)")
    trajs, notes = degradation.trajectories_from_table(df, dcfg | {"fans": fans})
    for note in notes:
        say(f"  {note}")
    if not trajs:
        raise SystemExit("No readings left: the model only uses runs at its [degradation] speed and failure modes.")

    stamp = dt.datetime.now().strftime("%Y-%m-%d_%H%M%S")
    trained_runs = set(bundle.get("runs", []))
    for tr in trajs:
        trace = degradation.rul_trace(model, tr, interval, sc["q"])
        if args.brief:
            trained = any(r in trained_runs for r in tr.runs)
            print(f"{tr.name}: {headline(model, trace, unit, hi_unit, interval, sc)}"
                  + (" (this fan trained the model, so this is not a test)" if trained else ""))
            note = "a training history of this model: its predictions are not a test" if trained else None
        else:
            note = print_fan(model, tr, trace, unit, hi_unit, interval, trained_runs, sc)
        if args.plot or args.show:
            png = out / "predictions" / f"rul_{re.sub(r'[^\w.-]', '_', tr.name)}_{stamp}.png"
            try:
                plot_fan(model, tr, trace, unit, x_label, hi_name, hi_unit, interval, note,
                         dcfg.get("time", "step") == "step", png, args.show, sc)
            except ImportError:
                raise SystemExit("--plot needs matplotlib: pip install matplotlib")
            say(f"Figure saved: {png}")
    if sc["days"] and not args.brief:
        tested = (" On T1-T3, each held out in turn, it was never longer than the true RUL, but three histories "
                  "are no guarantee, least of all for a fan wearing faster than any of them." if sc["q"] <= 0.05 else "")
        print(f"\nThe RUL reported is the conservative {sc['q']:.0%} quantile of the model's estimates, rounded "
              f"down to whole working days.{tested} The working days rest on the assumed wear life of "
              f"{sc['life']:g} working days ([report] in config.toml), not on a measured time.")
    elif interval == 0.9 and not args.brief:
        print("\nIn simulations the 90% interval held the true RUL only about 70-90% of the time: treat it as "
              "about an 80% interval while the model has few histories (see README.md).")
    if args.show:
        import matplotlib.pyplot as plt
        plt.show()


if __name__ == "__main__":
    main()

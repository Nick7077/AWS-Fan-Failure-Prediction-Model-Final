"""How safe is each RUL quantile? Every history that reaches the threshold is held out in turn (the
prior fitted on the others, as in degradation.evaluate), and after each of its readings from the onset
the RUL is predicted by the history model (predict_rul, predict_trajectory_rul.py) and from that one reading
(snapshot_rul, predict_snapshot_rul.py). For each quantile it prints how often the fan failed sooner than that RUL
(the unsafe case) and how early it was on average.

  python ml_model/tests/evaluate_rul_quantiles.py

Run it after training on new histories (T4, T5) and update the numbers quoted for [report]
conservative_quantile: predict_snapshot_rul.py, predict_trajectory_rul.py's closing note, config.toml and README.md. It reads the
data and the feature cache from config.toml's paths (only new runs' features are computed).
"""
import argparse
import sys
from pathlib import Path

import numpy as np
import pandas as pd

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from fanrul import degradation as dg            # noqa: E402
from fanrul.config import load_config            # noqa: E402
from fanrul.dataset import build_feature_table   # noqa: E402

QUANTILES = (0.05, 0.10, 0.20, 0.50)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--config", help="settings file (default: config.toml in the ml_model folder)")
    args = ap.parse_args()
    cfg = load_config(args.config)
    dcfg = cfg["degradation"]
    min_points = dcfg.get("min_points", 3)
    df = build_feature_table(cfg, echo=lambda *a, **k: None)
    trajs, _ = dg.trajectories_from_table(df, dcfg)
    template = dg.DegradationModel.from_config(dcfg)
    usable = dg.usable_histories(trajs, template, min_points)
    failing = {t.name: t.failure_time(template.threshold) for t in usable}
    failing = {k: v for k, v in failing.items() if v is not None}
    if not failing or len(usable) < 3:
        raise SystemExit("Needs 3 usable histories, one or more reaching the threshold.")

    rows = []
    for tr in usable:
        if tr.name not in failing:
            continue
        T = failing[tr.name]
        model = dg.DegradationModel.from_config(dcfg).fit([o for o in usable if o.name != tr.name], min_points)
        for k in np.flatnonzero(tr.t < T):
            for q in QUANTILES:
                h = model.predict_rul(tr.t[:k + 1], tr.hi[:k + 1], safe_quantile=q)
                s = model.snapshot_rul(tr.hi[k], safe_quantile=q)
                rows.append({"history": tr.name, "q": q, "true": T - tr.t[k], "history model": h["safe"],
                             "one reading": s["safe"]})
    r = pd.DataFrame(rows)
    n = int((r["q"] == QUANTILES[0]).sum())
    print(f"Held out in turn: {', '.join(sorted(failing))}; {n} predictions per quantile and model.")
    for name in ("history model", "one reading"):
        print(f"\n{name} ({'predict_trajectory_rul.py' if name == 'history model' else 'predict_snapshot_rul.py'})")
        print("  quantile   failed sooner than reported   mean margin (true - reported)   worst overshoot")
        for q in QUANTILES:
            d = r[r["q"] == q]
            over = d[name] - d["true"]
            print(f"  {q:7.0%}    {np.mean(over > 0):6.0%} ({int((over > 0).sum())}/{len(d)})"
                  f"                  {np.mean(-over):5.2f} steps                    {max(over.max(), 0.0):.2f} steps")


if __name__ == "__main__":
    main()

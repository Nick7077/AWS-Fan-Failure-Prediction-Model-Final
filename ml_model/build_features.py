"""Build the feature table from the recorded runs: one row per time window.

  python ml_model/build_features.py             update output/features.csv (only new runs are computed)
  python ml_model/build_features.py --rebuild   recompute every run

Open output/features.csv in pandas (or Excel, read-only) to explore the features.
"""
import argparse
from pathlib import Path

from fanrul.config import load_config
from fanrul.dataset import build_feature_table, coverage, data_warnings, feature_columns


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--config", help="settings file (default: config.toml next to this script)")
    ap.add_argument("--output", help="folder for the results (default: [paths] output_dir)")
    ap.add_argument("--rebuild", action="store_true", help="recompute the features of every run")
    args = ap.parse_args()

    cfg = load_config(args.config)
    if args.output:
        cfg["paths"]["output_dir"] = Path(args.output).resolve()
    out = Path(cfg["paths"]["output_dir"])
    out.mkdir(parents=True, exist_ok=True)

    print(f"Runs listed in {Path(cfg['paths']['data_dir']) / 'run_log.csv'}")
    df = build_feature_table(cfg, rebuild=args.rebuild)
    df.to_csv(out / "features.csv", index=False)
    print(f"\n{len(df)} windows from {df['run_id'].nunique()} runs, "
          f"{len(feature_columns(df, cfg))} features -> {out / 'features.csv'}\n")
    print(coverage(df).to_string(index=False))
    for w in data_warnings(df, cfg):
        print(f"\nNote: {w}")


if __name__ == "__main__":
    main()

"""Fault classifier and RUL regressor, and how they are tested.

Neighbouring windows of one run are nearly identical, so a random train/test split of windows
would test the model on data it has effectively seen. Tests here always hold out whole fans, or,
while there is only one fan, whole runs (which is still optimistic: the model has seen that fan).
"""
from __future__ import annotations

import datetime as dt
from pathlib import Path

import joblib
import numpy as np
import pandas as pd
from sklearn.ensemble import RandomForestClassifier, RandomForestRegressor
from sklearn.impute import SimpleImputer
from sklearn.metrics import balanced_accuracy_score, mean_absolute_error, root_mean_squared_error
from sklearn.model_selection import GroupKFold, LeaveOneGroupOut
from sklearn.pipeline import Pipeline

from .config import printable


def group_splitter(df: pd.DataFrame):
    """(splitter, groups, 'fan' or 'run'): hold out fans when there are several, otherwise runs."""
    n_fans = df["fan_id"].nunique()
    if n_fans >= 2:
        return GroupKFold(n_splits=min(5, n_fans)), df["fan_id"].to_numpy(), "fan"
    return LeaveOneGroupOut(), df["run_id"].to_numpy(), "run"


def _forest(kind: str, cfg: dict):
    m = cfg["model"]
    common = dict(n_estimators=m.get("n_estimators", 300), min_samples_leaf=m.get("min_samples_leaf", 2),
                  random_state=m.get("random_state", 0), n_jobs=-1)
    model = (RandomForestClassifier(class_weight="balanced", **common) if kind == "classifier"
             else RandomForestRegressor(**common))
    # Missing values (e.g. order features with no tach) are filled with the training median.
    return Pipeline([("impute", SimpleImputer(strategy="median", keep_empty_features=True)), ("model", model)])


def importances(model: Pipeline, columns: list[str], k: int = 15) -> pd.Series:
    imp = pd.Series(model.named_steps["model"].feature_importances_, index=columns)
    return imp.sort_values(ascending=False).head(k)


# ---------------------------------------------------------------------------------------------
# Fault classifier: which failure mode a window shows
# ---------------------------------------------------------------------------------------------

def evaluate_fault_classifier(df: pd.DataFrame, columns: list[str], cfg: dict) -> dict:
    """Hold out each fan (or run) in turn, train on the rest, and predict the held-out windows."""
    y = df["failure_mode"].to_numpy()
    X = df[columns].to_numpy(float)
    splitter, groups, by = group_splitter(df)
    pred = np.empty(len(y), dtype=object)
    for train, test in splitter.split(X, y, groups):
        if len(np.unique(y[train])) < 2:
            pred[test] = y[train][0]      # only one class left to learn from
        else:
            pred[test] = _forest("classifier", cfg).fit(X[train], y[train]).predict(X[test])
    res = pd.DataFrame({"group": groups, "true": y, "pred": pred})
    per_group = pd.DataFrame([
        {"group": g, "true": part["true"].iloc[0], "predicted": part["pred"].value_counts().index[0],
         "correct": float((part["pred"] == part["true"]).mean())}
        for g, part in res.groupby("group", sort=False)])
    groups_per_class = res.groupby("true")["group"].nunique()
    return {
        "by": by,
        "balanced_accuracy": float(balanced_accuracy_score(y, pred.astype(str))),
        "per_group": per_group,
        "confusion": pd.crosstab(pd.Series(y, name="true"), pd.Series(pred.astype(str), name="predicted")),
        "untestable": sorted(groups_per_class[groups_per_class < 2].index),
    }


def train_fault_classifier(df: pd.DataFrame, columns: list[str], cfg: dict) -> Pipeline:
    return _forest("classifier", cfg).fit(df[columns].to_numpy(float), df["failure_mode"].to_numpy())


# ---------------------------------------------------------------------------------------------
# RUL regressor: hours until failure
# ---------------------------------------------------------------------------------------------

def evaluate_rul(df: pd.DataFrame, columns: list[str], cfg: dict) -> dict | None:
    """Hold out each failed fan in turn. Needs at least two fans with RUL labels."""
    d = df[df["rul_hours"].notna()]
    if d["fan_id"].nunique() < 2:
        return None
    X, y, groups = d[columns].to_numpy(float), d["rul_hours"].to_numpy(), d["fan_id"].to_numpy()
    pred = np.full(len(y), np.nan)
    for train, test in GroupKFold(n_splits=min(5, d["fan_id"].nunique())).split(X, y, groups):
        pred[test] = _forest("regressor", cfg).fit(X[train], y[train]).predict(X[test])
    per_fan = (pd.DataFrame({"fan_id": groups, "err": np.abs(pred - y)})
                 .groupby("fan_id")["err"].mean().rename("MAE_hours").reset_index())
    return {"MAE_hours": float(mean_absolute_error(y, pred)),
            "RMSE_hours": float(root_mean_squared_error(y, pred)), "per_fan": per_fan}


def train_rul(df: pd.DataFrame, columns: list[str], cfg: dict) -> Pipeline:
    d = df[df["rul_hours"].notna()]
    return _forest("regressor", cfg).fit(d[columns].to_numpy(float), d["rul_hours"].to_numpy())


# ---------------------------------------------------------------------------------------------
# Saving
# ---------------------------------------------------------------------------------------------

def save(obj, kind: str, columns: list[str], df: pd.DataFrame, cfg: dict, folder: Path, stamp: str) -> Path:
    """Save a model with what is needed to use it again: the feature names in order, the runs it
    was trained on and the settings (the features must be computed with the same settings)."""
    folder.mkdir(parents=True, exist_ok=True)
    path = folder / f"{kind}_{stamp}.joblib"
    joblib.dump({"kind": kind, "model": obj, "features": columns,
                 "runs": sorted(df["run_id"].unique()), "created": dt.datetime.now().isoformat(timespec="seconds"),
                 "config": printable(cfg)}, path)
    return path

"""Settings, read from config.toml in the ml_model folder."""
from __future__ import annotations

import hashlib
import json
import tomllib
from pathlib import Path

ML_FOLDER = Path(__file__).resolve().parent.parent
DEFAULT_CONFIG = ML_FOLDER / "config.toml"


def load_config(path: str | Path | None = None) -> dict:
    """Read the settings. Paths in [paths] are made absolute, relative to the config file."""
    path = Path(path) if path else DEFAULT_CONFIG
    with open(path, "rb") as f:
        cfg = tomllib.load(f)
    base = path.resolve().parent
    cfg["paths"] = {k: (base / v).resolve() for k, v in cfg.get("paths", {}).items()}
    for section in ("runs", "windows", "features", "calibration", "health", "rul", "degradation", "model"):
        cfg.setdefault(section, {})
    return cfg


def settings_hash(cfg: dict, sections: list[str], version: int) -> str:
    """Short fingerprint of the settings that change the features, used to name the cache."""
    blob = json.dumps({s: cfg.get(s) for s in sections} | {"version": version}, sort_keys=True, default=str)
    return hashlib.sha1(blob.encode()).hexdigest()[:10]


def printable(cfg: dict) -> dict:
    """The settings with paths as text, for saving next to a model."""
    return json.loads(json.dumps(cfg, default=str))

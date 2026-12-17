"""Remaining useful life by extrapolating a health indicator (HI) to a failure threshold.

Bayesian exponential degradation model (Gebraeel et al. 2005; what MATLAB's
exponentialDegradationModel implements):

    HI(t) = phi + theta * exp(beta * t + eps),   eps ~ N(0, sigma^2)
    z(t)  = ln(HI(t) - phi) = a + b * t + eps    a = ln(theta), b = beta: a straight line in t

Each degradation history (one fan, or one run-to-threshold test) has its own (a, b). Their spread over
the training histories is the prior; a fan's own readings update it (Bayesian linear regression), so a
prediction starts at "a typical fan" and becomes that fan's own trend as its readings arrive. RUL is the
time until the trend reaches the threshold, as a median and an interval over the posterior.

Lines are fitted from the onset: each history's first reading at or above an onset level (e.g. twice
the healthy HI), with time counted from there. Before it, a fan's own unbalance and noise dominate the
HI and say nothing about the growth rate; in simulated stepped-imbalance tests, fitting from the onset
halved the RUL error. Until a fan reaches the onset there is no trend to extrapolate, and no RUL.

model = "linear" uses z = HI - phi instead of the log, for an HI that grows by fixed amounts.

Predicting needs no failed fans, only two or more histories to set the prior. Testing needs histories
that reach the threshold: each is held out in turn and predicted from the others (evaluate()).

The default HI is the 1x vibration velocity in mm/s RMS, so the failure threshold can be a vibration
severity limit such as ISO 10816-1 (class I, small machines: zone C/D boundary 4.5 mm/s).
"""
from __future__ import annotations

import fnmatch
from dataclasses import dataclass, field

import numpy as np
import pandas as pd

G0 = 9.80665  # m/s^2 per g


def order_velocity_mm_s(order_mg, shaft_hz):
    """RMS velocity (mm/s) of a shaft-order sine from its peak acceleration (mg) and frequency (Hz):
    v_rms = a_peak / (2 pi f) / sqrt(2). The factors of 1000 (mg -> g, m/s -> mm/s) cancel."""
    a = np.asarray(order_mg, float)
    f = np.asarray(shaft_hz, float)
    with np.errstate(divide="ignore", invalid="ignore"):
        v = a * G0 / (2 * np.pi * f * np.sqrt(2))
    return np.where(f > 0, v, np.nan)


@dataclass
class Trajectory:
    """One degradation history: HI readings at times t (hours from its first reading)."""
    name: str
    t: np.ndarray
    hi: np.ndarray
    runs: list = field(default_factory=list)

    def __len__(self) -> int:
        return len(self.t)

    def failure_time(self, threshold: float) -> float | None:
        """When the HI first reaches the threshold, interpolated linearly between the readings
        either side of it; None if it never does."""
        above = np.flatnonzero(self.hi >= threshold)
        if not above.size:
            return None
        k = above[0]
        if k == 0:
            return float(self.t[0])
        t0, t1, h0, h1 = self.t[k - 1], self.t[k], self.hi[k - 1], self.hi[k]
        return float(t0 + (threshold - h0) / (h1 - h0) * (t1 - t0))

    def until_failure(self, threshold: float) -> "Trajectory":
        """The readings up to and including the first one at or above the threshold."""
        above = np.flatnonzero(self.hi >= threshold)
        n = above[0] + 1 if above.size else len(self.t)
        return Trajectory(self.name, self.t[:n], self.hi[:n], list(self.runs[:n]))

    def onset_time(self, level: float | None) -> float | None:
        """Time of the first reading at or above the onset level (the first one if there is no
        onset level); None if the HI has not reached it yet."""
        if not level:
            return float(self.t[0]) if len(self.t) else None
        above = np.flatnonzero(self.hi >= level)
        return float(self.t[above[0]]) if above.size else None

    def from_onset(self, level: float | None) -> "Trajectory | None":
        """The readings from the onset on, with time counted from the onset; None before it."""
        t0 = self.onset_time(level)
        if t0 is None:
            return None
        keep = self.t >= t0
        return Trajectory(self.name, self.t[keep] - t0, self.hi[keep],
                          [r for r, k in zip(self.runs, keep) if k] if self.runs else [])


class DegradationModel:
    """threshold: failure level of the HI. kind: "exponential" or "linear". phi: HI level the
    exponential growth starts from (0, a number, or "fit" to estimate it from the training
    histories); must lie below the readings, and readings at or below it are held just above it.
    onset: HI level where degradation is taken to have started (None or 0 = from the first reading).
    Lines are fitted from each history's first reading at or above it, with time counted from there:
    readings at the healthy level show noise, not the growth rate, and bend the line."""

    def __init__(self, threshold: float, kind: str = "exponential", phi: float | str = 0.0,
                 onset: float | None = None):
        if kind not in ("exponential", "linear"):
            raise ValueError(f'model must be "exponential" or "linear", not "{kind}"')
        if phi != "fit" and kind == "exponential" and float(phi) >= threshold:
            raise ValueError("phi must be below the threshold")
        if onset and onset >= threshold:
            raise ValueError("onset must be below the threshold")
        self.threshold = float(threshold)
        self.kind = kind
        self.phi_setting = phi
        self.phi = 0.0 if phi == "fit" else float(phi)
        self.onset = float(onset) if onset else None
        self.prior_mean: np.ndarray | None = None
        self.prior_cov: np.ndarray | None = None
        self.sigma2: float | None = None
        self.histories: pd.DataFrame | None = None   # per-history fits, for the report

    @classmethod
    def from_config(cls, dcfg: dict) -> "DegradationModel":
        return cls(dcfg.get("threshold", 4.5), dcfg.get("model", "exponential"), dcfg.get("phi", 0.0),
                   dcfg.get("onset"))

    # -- the straight line ------------------------------------------------------------------------

    def _z(self, hi) -> np.ndarray:
        hi = np.asarray(hi, float)
        if self.kind == "linear":
            return hi - self.phi
        floor = 0.01 * (self.threshold - self.phi)     # noise at the healthy level can dip below phi
        return np.log(np.fmax(hi - self.phi, floor))

    def _hi(self, z) -> np.ndarray:
        z = np.asarray(z, float)
        return self.phi + (z if self.kind == "linear" else np.exp(z))

    @staticmethod
    def _design(t) -> np.ndarray:
        t = np.asarray(t, float)
        return np.column_stack([np.ones(t.size), t])

    def _ols(self, tr: Trajectory):
        X, z = self._design(tr.t), self._z(tr.hi)
        w, *_ = np.linalg.lstsq(X, z, rcond=None)
        return w, float(np.sum((z - X @ w) ** 2)), X

    # -- training ---------------------------------------------------------------------------------

    def fit(self, trajectories: list[Trajectory], min_points: int = 3) -> "DegradationModel":
        """Prior and noise level from the training histories: each from its onset to its first
        reading at or above the threshold (later readings say nothing about the way there)."""
        hist = [h.until_failure(self.threshold) for h in usable_histories(trajectories, self, min_points)]
        hist = [h for h in hist if np.ptp(h.t) > 0]
        if len(hist) < 2:
            raise ValueError(f"needs at least two histories with {max(min_points, 3)}+ readings from the "
                             f"onset to the threshold; got {len(hist)}")
        if self.phi_setting == "fit":
            self.phi = self._fit_phi(hist)
        fits = [self._ols(h) for h in hist]
        self.sigma2 = max(sum(rss for _, rss, _ in fits) / sum(len(h) - 2 for h in hist), 1e-12)
        W = np.array([w for w, _, _ in fits])
        # Spread of the histories' lines, plus how uncertain each line is from its few readings.
        # This double-counts the second part a little: a slightly wide prior, which is the safe side
        # with few histories, and keeps the covariance invertible with only two.
        estimation = np.mean([self.sigma2 * np.linalg.inv(X.T @ X) for _, _, X in fits], axis=0)
        self.prior_mean = W.mean(axis=0)
        self.prior_cov = np.cov(W.T, ddof=1) + estimation
        self.histories = pd.DataFrame({
            "history": [h.name for h in hist], "readings": [len(h) for h in hist],
            "a": W[:, 0], "b": W[:, 1],
            "onset_to_threshold": [h.failure_time(self.threshold) for h in hist]})
        return self

    def _fit_phi(self, hist: list[Trajectory]) -> float:
        """The phi under which the readings (in HI units) are most likely, each history with its own
        line. Searched below the lowest reading; far below it the model approaches a straight line."""
        hi_all = np.concatenate([h.hi for h in hist])
        lo, n = hi_all.min(), hi_all.size
        span = max(np.ptp(hi_all), 1e-9)
        candidates = lo - span * np.logspace(-3, 2, 200)
        if lo > 0:
            candidates = np.append(candidates, 0.0)
        best, best_ll = 0.0, -np.inf
        for phi in candidates:
            rss = jac = 0.0
            for h in hist:
                X, z = self._design(h.t), np.log(h.hi - phi)
                w, *_ = np.linalg.lstsq(X, z, rcond=None)
                rss += np.sum((z - X @ w) ** 2)
                jac += z.sum()                       # log-Jacobian of HI -> ln(HI - phi)
            ll = -0.5 * n * np.log(max(rss / n, 1e-300)) - jac
            if ll > best_ll:
                best, best_ll = float(phi), ll
        return best

    # -- prediction -------------------------------------------------------------------------------

    def _check_fitted(self):
        if self.prior_mean is None:
            raise RuntimeError("fit the model on training histories first")

    def posterior(self, t, hi) -> tuple[np.ndarray, np.ndarray]:
        """Mean and covariance of (a, b) for one fan given its readings so far."""
        self._check_fitted()
        t, hi = np.asarray(t, float), np.asarray(hi, float)
        ok = np.isfinite(t) & np.isfinite(hi)
        X, z = self._design(t[ok]), self._z(hi[ok])
        P0 = np.linalg.inv(self.prior_cov)
        cov = np.linalg.inv(P0 + X.T @ X / self.sigma2)
        return cov @ (P0 @ self.prior_mean + X.T @ z / self.sigma2), cov

    def predict_rul(self, t, hi, t_now: float | None = None, interval: float = 0.9,
                    n_samples: int = 4000, seed: int = 0, safe_quantile: float = 0.05) -> dict:
        """RUL in the unit of t, from one fan's readings so far (t and t_now on one clock).
        rul is the median and low/high the interval; safe is the safe_quantile quantile, the
        conservative RUL that most draws exceed. The spread includes the uncertainty of the
        fan's line and the reading noise around it (a noisy reading can cross the threshold before
        the line does). inf = the line is not rising, so it never reaches the threshold.
        started = False: the HI has not reached the onset level yet, so there is no trend to
        extrapolate and rul/low/high/safe are NaN."""
        self._check_fitted()
        t, hi = np.asarray(t, float), np.asarray(hi, float)
        if t_now is None:
            if not t.size:
                raise ValueError("give t_now when there are no readings")
            t_now = float(np.nanmax(t))
        out = {"t_now": t_now, "started": False, "rul": np.nan, "low": np.nan, "high": np.nan,
               "safe": np.nan, "p_rising": np.nan, "a": np.nan, "b": np.nan,
               "above_threshold": bool(hi.size and np.nanmax(hi) >= self.threshold)}
        fan = Trajectory("", t, hi)
        t_on = fan.onset_time(self.onset)
        if t_on is None:
            return out
        rest = fan.from_onset(self.onset)
        mean, cov = self.posterior(rest.t, rest.hi)
        rng = np.random.default_rng(seed)
        a, b = rng.multivariate_normal(mean, cov, n_samples).T
        eps = rng.normal(0.0, np.sqrt(self.sigma2), n_samples)
        zD = self._z(self.threshold)
        with np.errstate(divide="ignore", invalid="ignore"):
            t_fail = np.where(b > 0, (zD - eps - a) / b, np.inf)
        rul = np.fmax(t_fail - (t_now - t_on), 0.0)          # t_fail is counted from the onset
        q = (1 - interval) / 2
        low, med, high, safe = np.quantile(rul, [q, 0.5, 1 - q, safe_quantile], method="inverted_cdf")
        out.update(started=True, rul=float(med), low=float(low), high=float(high), safe=float(safe),
                   p_rising=float(np.mean(b > 0)), a=float(mean[0]), b=float(mean[1]))
        return out

    def snapshot_rul(self, hi_now: float, interval: float = 0.9, n_samples: int = 4000,
                     seed: int = 0, safe_quantile: float = 0.05, threshold: float | None = None) -> dict:
        """RUL from a single reading of a fan whose history is not known (checkFanRul.m, predict_snapshot_rul.py).

        predict_rul needs the fan followed from healthy: it takes the first reading above the onset
        as the moment the fan crossed it, so one reading of an already degraded fan looks like a
        slow fan ("not rising"). Here the current level places the fan on a line with the typical
        growth rate instead: RUL = (z(threshold) - eps - z(hi_now)) / b, with b drawn from the
        prior (the training histories' rates) and eps the reading noise. rul is the median and
        low/high the interval. On T1-T3, each history held out in turn: 0.70 steps mean error vs
        0.58 for the history model and 1.05 for the naive guess; the "90 %" interval held the true
        RUL 62 % of the time. It cannot tell an unusually fast or slow fan from one reading.
        safe is the safe_quantile quantile, the conservative RUL (as in predict_rul).
        threshold: instead of the model's own, e.g. a speed's threshold on the reference-speed scale
        (fanrul/speed.py: reference_level); the onset stays the model's.

        status: "below onset" (healthy range: no trend yet, RUL NaN), "degrading", or "failed"
        (at or above the threshold: RUL 0)."""
        self._check_fitted()
        hi_now = float(hi_now)
        thr = self.threshold if threshold is None else float(threshold)
        if self.onset and thr <= self.onset:
            raise ValueError(f"threshold {thr:g} must be above the onset {self.onset:g}")
        out = {"hi": hi_now, "status": "below onset", "rul": np.nan, "low": np.nan, "high": np.nan,
               "safe": np.nan, "p_rising": np.nan}
        if not np.isfinite(hi_now):
            raise ValueError("hi_now must be a number")
        if hi_now >= thr:
            out.update(status="failed", rul=0.0, low=0.0, high=0.0, safe=0.0, p_rising=1.0)
            return out
        if self.onset and hi_now < self.onset:
            return out
        rng = np.random.default_rng(seed)
        b = rng.normal(self.prior_mean[1], np.sqrt(self.prior_cov[1, 1]), n_samples)
        eps = rng.normal(0.0, np.sqrt(self.sigma2), n_samples)
        with np.errstate(divide="ignore", invalid="ignore"):
            t_fail = np.where(b > 0, (self._z(thr) - eps - self._z(hi_now)) / b, np.inf)
        rul = np.fmax(t_fail, 0.0)
        q = (1 - interval) / 2
        low, med, high, safe = np.quantile(rul, [q, 0.5, 1 - q, safe_quantile], method="inverted_cdf")
        out.update(status="degrading", rul=float(med), low=float(low), high=float(high), safe=float(safe),
                   p_rising=float(np.mean(b > 0)))
        return out

    def trend(self, t, params) -> np.ndarray:
        """The HI along the line (a, b), e.g. the posterior mean, for plotting."""
        a, b = params
        return self._hi(a + b * np.asarray(t, float))

    def describe(self) -> dict:
        """The prior in words for the report: typical HI at the onset, growth, and time from the
        onset to the threshold."""
        self._check_fitted()
        (a, b), sd = self.prior_mean, np.sqrt(np.diag(self.prior_cov))
        out = {"model": self.kind, "phi": self.phi, "onset": self.onset, "start_hi": float(self._hi(a)),
               "b": float(b), "b_sd": float(sd[1]), "noise_sd": float(np.sqrt(self.sigma2)),
               "time_to_threshold": float((self._z(self.threshold) - a) / b) if b > 0 else np.inf}
        if self.kind == "exponential":
            out["doubling_time"] = float(np.log(2) / b) if b > 0 else np.inf   # of HI - phi
        return out


def usable_histories(trajectories: list[Trajectory], model: DegradationModel,
                     min_points: int = 3) -> list[Trajectory]:
    """The histories from their onset on, with time counted from it, that have at least min_points
    (3 or more) readings from the onset to the threshold. Histories that never reach the onset are
    left out: they show no degradation to learn a rate from."""
    out = []
    for tr in trajectories:
        h = tr.from_onset(model.onset)
        if h is not None and len(h.until_failure(model.threshold)) >= max(min_points, 3):
            out.append(h)
    return out


def rul_trace(model: DegradationModel, tr: Trajectory, interval: float = 0.9,
              safe_quantile: float = 0.05) -> pd.DataFrame:
    """The RUL the model gives after each reading of one history, from the readings up to then: what
    it would have said at the time. One row per reading, up to the first one at or above the
    threshold. status: "below onset" (no trend yet, RUL NaN), "degrading" or "failed" (that reading
    reached the threshold: RUL 0). safe is the conservative RUL (predict_rul). true_rul is the time
    from the reading to the history's threshold crossing (interpolated, as in evaluate()), known
    only once the history has reached it."""
    crossing = tr.failure_time(model.threshold)
    upto = tr.until_failure(model.threshold)
    rows = []
    for k in range(len(upto)):
        p = model.predict_rul(upto.t[:k + 1], upto.hi[:k + 1], interval=interval, safe_quantile=safe_quantile)
        row = {"reading": k, "run_id": upto.runs[k] if upto.runs else "", "t": upto.t[k], "hi": upto.hi[k],
               "status": "below onset", "rul": np.nan, "low": np.nan, "high": np.nan, "safe": np.nan,
               "p_rising": np.nan,
               "true_rul": max(crossing - upto.t[k], 0.0) if crossing is not None else np.nan}
        if upto.hi[k] >= model.threshold:
            row.update(status="failed", rul=0.0, low=0.0, high=0.0, safe=0.0)
        elif p["started"]:
            row.update(status="degrading", rul=p["rul"], low=p["low"], high=p["high"], safe=p["safe"],
                       p_rising=p["p_rising"])
        rows.append(row)
    return pd.DataFrame(rows)


# -------------------------------------------------------------------------------------------------
# Testing: hold out each history that reaches the threshold
# -------------------------------------------------------------------------------------------------

def evaluate(trajectories: list[Trajectory], dcfg: dict, alpha: float = 0.2) -> dict | None:
    """Hold out each history that reaches the threshold, fit the prior on the others, and predict its
    RUL after every reading from its onset to its failure. Compared with a naive baseline that
    ignores the readings: the others' mean time from onset to threshold, minus the time so far.
    Times in the result count from each history's onset; life_used is the share of that time.

    Returns None when no history can be tested (needs one that reaches the threshold and two others).
    Errors use predictions capped at twice the longest time to threshold, so a "never" (inf) counts
    as a large but finite miss."""
    min_points = dcfg.get("min_points", 3)
    interval = dcfg.get("interval", 0.9)
    template = DegradationModel.from_config(dcfg)
    threshold = template.threshold
    usable = usable_histories(trajectories, template, min_points)
    failing = {tr.name: tr.failure_time(threshold) for tr in usable}
    failing = {k: v for k, v in failing.items() if v is not None}
    if not failing or len(usable) < 3:
        return None
    cap = 2 * max(failing.values())
    rows = []
    for tr in usable:
        if tr.name not in failing:
            continue
        T = failing[tr.name]
        others = [o for o in usable if o.name != tr.name]
        model = DegradationModel.from_config(dcfg).fit(others, min_points)
        naive_T = [failing[o.name] for o in others if o.name in failing]
        for k in np.flatnonzero(tr.t < T):
            p = model.predict_rul(tr.t[:k + 1], tr.hi[:k + 1], interval=interval)
            rows.append({"history": tr.name, "t": tr.t[k], "life_used": tr.t[k] / T if T > 0 else np.nan,
                         "true_rul": T - tr.t[k], "rul": p["rul"], "low": p["low"], "high": p["high"],
                         "naive": max(np.mean(naive_T) - tr.t[k], 0.0) if naive_T else np.nan})
    if not rows:
        return None
    r = pd.DataFrame(rows)
    err = (r["rul"].clip(upper=cap) - r["true_rul"]).abs()
    nerr = (r["naive"] - r["true_rul"]).abs()

    def at_life(frac: float, e: pd.Series) -> float:
        # per history, the last prediction made by this share of its life
        pick = r[r["life_used"] <= frac].groupby("history")["t"].idxmax()
        return float(e[pick].mean()) if len(pick) else np.nan

    good = r["true_rul"] > 0
    summary = pd.DataFrame([
        {"metric": "MAE", "model": err.mean(), "naive": nerr.mean()},
        {"metric": "RMSE", "model": np.sqrt((err ** 2).mean()), "naive": np.sqrt((nerr ** 2).mean())},
        *({"metric": f"MAE at {f:.0%} of life", "model": at_life(f, err), "naive": at_life(f, nerr)}
          for f in (0.5, 0.7, 0.9)),
        {"metric": f"within ±{alpha:.0%} of true RUL",
         "model": float((err[good] <= alpha * r.loc[good, "true_rul"]).mean()),
         "naive": float((nerr[good] <= alpha * r.loc[good, "true_rul"]).mean())},
        {"metric": f"true RUL inside the {interval:.0%} interval",
         "model": float(((r["low"] <= r["true_rul"]) & (r["true_rul"] <= r["high"])).mean()), "naive": np.nan},
    ])
    by_history = (r.assign(err=err, nerr=nerr).groupby("history", sort=False)
                    .agg(predictions=("t", "size"), MAE=("err", "mean"), naive_MAE=("nerr", "mean"))
                    .reset_index())
    by_history.insert(1, "onset_to_threshold", by_history["history"].map(failing))
    return {"rows": r, "summary": summary, "by_history": by_history}


# -------------------------------------------------------------------------------------------------
# From the feature table
# -------------------------------------------------------------------------------------------------

def indicator_name(dcfg: dict) -> str:
    """The HI's name and unit, for reports."""
    if dcfg.get("indicator", "velocity") == "velocity":
        return f"{dcfg.get('sensor', 'AccelB')} 1x velocity (mm/s)"
    return dcfg["indicator"]


def health_indicator(df: pd.DataFrame, dcfg: dict) -> pd.Series:
    """The HI of every window: the 1x velocity of [degradation] sensor, or the named feature."""
    ind = dcfg.get("indicator", "velocity")
    if ind == "velocity":
        col = f"{dcfg.get('sensor', 'AccelB')}_order1_mg"
        if col not in df:
            raise ValueError(f"[degradation] needs the feature {col} (is the sensor in [features] sensors?)")
        return pd.Series(order_velocity_mm_s(df[col], df["shaft_hz"]), index=df.index)
    if ind not in df:
        raise ValueError(f"[degradation] indicator: no feature called {ind}")
    return df[ind].astype(float)


def trajectories_from_table(df: pd.DataFrame, dcfg: dict) -> tuple[list[Trajectory], list[str]]:
    """One history per fan_id matching [degradation] fans, one reading per run (the median HI of its
    windows, so the near-identical windows of a run count once). Also a note per reason runs were
    left out."""
    notes = []
    fan_ok = df["fan_id"].astype(str).apply(lambda f: any(fnmatch.fnmatchcase(f, p) for p in dcfg.get("fans", ["*"])))
    d = df[fan_ok]
    modes = set(dcfg.get("failure_modes", []))
    if modes:
        mode_ok = d["failure_mode"].astype(str).apply(lambda s: set(s.split(";")) <= modes)
        if (~mode_ok).any():
            notes.append(f"{d.loc[~mode_ok, 'run_id'].nunique()} run(s) left out: failure mode not in "
                         f"[degradation] failure_modes")
        d = d[mode_ok]
    if d.empty:
        return [], notes
    runs = (d.assign(_hi=health_indicator(d, dcfg)).groupby("run_id", sort=False)
              .agg(fan_id=("fan_id", "first"), time=("time", "min"), rpm=("rpm_mean", "median"),
                   hi=("_hi", "median"))
              .reset_index())
    speed, tol = dcfg.get("speed_rpm", 0), dcfg.get("speed_tolerance_rpm", 50)
    if speed:
        off = ~((runs["rpm"] - speed).abs() <= tol)
        if off.any():
            notes.append(f"{int(off.sum())} run(s) left out: speed not within {tol} RPM of {speed}")
        runs = runs[~off]
    if runs["hi"].isna().any():
        notes.append(f"{int(runs['hi'].isna().sum())} run(s) left out: no HI (no tach speed?)")
        runs = runs[runs["hi"].notna()]
    out = []
    for fan, part in runs.groupby("fan_id", sort=True):
        part = part.sort_values("time")
        if dcfg.get("time", "step") == "clock":
            t = (pd.to_datetime(part["time"]) - pd.to_datetime(part["time"]).iloc[0]).dt.total_seconds() / 3600
            t = t.to_numpy(float)
        else:
            t = np.arange(len(part), dtype=float) * float(dcfg.get("step_hours", 1.0))
        out.append(Trajectory(str(fan), t, part["hi"].to_numpy(float), part["run_id"].tolist()))
    return out, notes

"""Checks of the feature maths, labels, health index and test splits on synthetic data with known
answers. No recordings or hardware needed.

  python ml_model/tests/test_pipeline.py      (or: pytest ml_model/tests)
"""
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import numpy as np
import pandas as pd

from fanrul.config import load_config
from fanrul.dataset import add_rul, failure_time_from_rule, feature_columns
from fanrul.degradation import (DegradationModel, Trajectory, evaluate, order_velocity_mm_s, rul_trace,
                                trajectories_from_table)
from fanrul.features import AccelFeatures, run_features, window_starts
from fanrul.health import HealthIndex
from fanrul.models import evaluate_fault_classifier, group_splitter
from fanrul.runs import RunData

CFG = load_config()
FS = 8000.0
N = int(CFG["windows"]["length_s"] * FS)
T = np.arange(N) / FS


def rng():
    return np.random.default_rng(0)


def test_order_amplitude_rms_and_dc():
    x = 1.0 + 0.010 * np.sin(2 * np.pi * 25.05 * T + 0.3) + rng().normal(0, 0.002, N)  # 1 g, 10 mg at 1x, 2 mg noise
    f = AccelFeatures(FS, N, CFG["features"])(x, 25.05)
    assert abs(f["order1_mg"] - 10) < 0.2, f["order1_mg"]
    assert f["order2_mg"] < 0.2
    assert abs(f["mean_g"] - 1.0) < 1e-3
    assert abs(f["rms_mg"] - np.sqrt(10 ** 2 / 2 + 2 ** 2)) < 0.2


def test_noise_kurtosis_and_band_energy():
    sigma = 0.005
    f = AccelFeatures(FS, N, CFG["features"])(rng().normal(0, sigma, N), np.nan)
    assert abs(f["kurtosis"] - 3) < 0.2 and abs(f["hf_kurtosis"] - 3) < 0.2
    expected = 1e3 * sigma * np.sqrt(1000 / (FS / 2))      # white noise: 1000 of 4000 Hz
    assert abs(f["band_1000_2000_rms_mg"] - expected) < 0.05 * expected
    assert np.isnan(f["order1_mg"])                       # no shaft speed, no orders


def test_interference_lines_are_left_out():
    feat = AccelFeatures(FS, N, CFG["features"])
    noise = rng().normal(0, 0.001, N)
    clean = feat(noise, np.nan)["band_50_500_rms_mg"]
    hum = feat(noise + 0.005 * np.sin(2 * np.pi * 60 * T), np.nan)["band_50_500_rms_mg"]
    assert abs(hum - clean) < 0.02 * clean


def test_impulses_raise_hf_kurtosis():
    x = rng().normal(0, 0.002, N)
    x[::800] += 0.05                                      # 10 impacts per second
    assert AccelFeatures(FS, N, CFG["features"])(x, np.nan)["hf_kurtosis"] > 6


def synthetic_run(seconds=30.0, rpm=1500, amp_g=0.010):
    t = np.arange(int(seconds * FS)) / FS
    r = rng()
    accel = {"AccelA": amp_g * np.sin(2 * np.pi * rpm / 60 * t) + r.normal(0, 0.001, t.size),
             "AccelB": 1.0 + r.normal(0, 0.001, t.size),
             "AccelC": r.normal(0, 0.001, t.size)}
    tt = np.arange(0.06, seconds, 1 / 8)
    tc = pd.DataFrame({"Time_s": tt, "TC_A_degC": 21.0, "TC_B_degC": 20.5, "TC_C_degC": 20.0})
    tc.loc[5, "TC_A_degC"] = 40.0                          # a one-reading spike, ignored by the median
    tp = np.arange(0.5, seconds, 0.5)
    power = pd.DataFrame({"elapsed_s": tp, "V": 120.0, "I": 1.0, "W": 50.0, "PF": 0.4, "status": ""})
    power.loc[3, "status"] = "query_failed"
    tr = np.arange(0.1, seconds, 0.2)
    rpm_df = pd.DataFrame({"elapsed_s": tr, "RPM": rpm})
    return RunData("TestRun_synthetic", FS, accel, tc, power, rpm_df, {"ambient_tc": "TC_C"})


def test_run_features_line_up():
    df = run_features(synthetic_run(), CFG)
    assert len(df) == len(window_starts(30.0, CFG["windows"]))
    assert np.allclose(df["rpm_mean"], 1500) and np.allclose(df["shaft_hz"], 25.0)
    assert np.allclose(df["AccelA_order1_mg"], 10, atol=0.2)
    assert np.allclose(df["AccelB_mean_g"], 1.0, atol=1e-3)
    assert np.allclose(df["tc_rise_TC_A_c"], 1.0) and np.allclose(df["tc_rise_TC_B_c"], 0.5)
    assert np.allclose(df["meter_W"], 50.0)


def windows_table(fans_runs_modes, n=10, rpm=1500.0):
    """Fake feature rows: (fan, run, mode, order1 level) per run, n windows each."""
    rows = []
    t0 = pd.Timestamp("2026-12-01 10:00")
    for i, (fan, run, mode, level) in enumerate(fans_runs_modes):
        r = np.random.default_rng(i)
        for w in range(n):
            rows.append({"run_id": run, "fan_id": fan, "failure_mode": mode, "severity": 0, "notes": "",
                         "start_time": t0, "calibration_date": "2026-11-17", "window": w,
                         "t_start_s": w * 2.5, "t_end_s": w * 2.5 + 5,
                         "time": t0 + pd.Timedelta(hours=i) + pd.Timedelta(seconds=w * 2.5),
                         "rpm_n": 25, "rpm_mean": rpm,
                         "AccelB_order1_mg": level * (1 + 0.03 * r.normal()),
                         "AccelB_hf_kurtosis": 3 + 0.1 * r.normal(), "AccelB_mean_g": 1.0})
    return pd.DataFrame(rows)


def test_health_index():
    healthy = windows_table([("f1", "h1", "healthy", 8.0), ("f1", "h2", "healthy", 8.0)])
    fault = windows_table([("f1", "x1", "imbalance", 120.0)])
    hi = HealthIndex.from_config(["AccelB_order1_mg", "AccelB_hf_kurtosis"], CFG["health"]).fit(healthy)
    assert np.nanmedian(hi.score(healthy)) < 2
    assert np.nanmedian(hi.score(fault)) > 10              # 15x the healthy 1x level
    assert hi.top_features(fault, 1)[0].startswith("AccelB_order1_mg")
    other_speed = fault.assign(rpm_mean=1000.0)
    assert np.isnan(hi.score(other_speed)).all()           # no healthy reference at 1000 RPM


def test_rul_from_failures_file_and_rule():
    df = windows_table([("f1", "a", "healthy", 8.0), ("f1", "b", "healthy", 50.0), ("f2", "c", "healthy", 8.0)])
    with tempfile.TemporaryDirectory() as d:
        path = Path(d) / "failures.csv"
        path.write_text("fan_id,failed_at,criterion\nf1,2026-12-01 11:00:10,bearing seized\n")
        cfg = {"paths": {"failures_file": path}, "rul": {}}
        out, failures = add_rul(df, cfg)
    f1 = out[out["fan_id"] == "f1"]
    assert set(failures) == {"f1"}
    first = f1.iloc[0]
    assert abs(first["rul_hours"] - (1 + 10 / 3600)) < 1e-6
    assert f1["after_failure"].sum() == 5                   # run b windows after 11:00:10
    assert out.loc[out["fan_id"] == "f2", "rul_hours"].isna().all()
    rule = {"feature": "AccelB_order1_mg", "threshold": 30.0, "sustain_windows": 3}
    assert failure_time_from_rule(df[df["fan_id"] == "f1"], rule) == pd.Timestamp("2026-12-01 11:00:00")


def test_splits_hold_out_fans_or_runs():
    one_fan = windows_table([("f1", "a", "healthy", 8), ("f1", "b", "imbalance", 80)])
    assert group_splitter(one_fan)[2] == "run"
    two_fans = windows_table([("f1", "a", "healthy", 8), ("f2", "b", "imbalance", 80)])
    assert group_splitter(two_fans)[2] == "fan"


def test_fault_classifier_and_feature_choice():
    df = windows_table([("f1", "h1", "healthy", 8), ("f1", "h2", "healthy", 8),
                        ("f1", "x1", "imbalance", 120), ("f1", "x2", "imbalance", 120)])
    cols = feature_columns(df, CFG)
    assert "AccelB_mean_g" not in cols and "rpm_n" not in cols and "AccelB_order1_mg" in cols
    ev = evaluate_fault_classifier(df, cols, CFG)
    assert ev["by"] == "run" and ev["balanced_accuracy"] == 1.0 and not ev["untestable"]


# -------------------------------------------------------------------------------------------------
# Degradation model
# -------------------------------------------------------------------------------------------------

def exp_histories(n=8, steps=15, b_mean=0.30, seed=1, noise=0.05):
    """HI = exp(a + b t + noise) with a, b drawn per history around known values."""
    r = np.random.default_rng(seed)
    out = []
    for j in range(n):
        a, b = r.normal(np.log(0.4), 0.1), r.normal(b_mean, 0.05)
        t = np.arange(float(steps))
        out.append(Trajectory(f"h{j}", t, np.exp(a + b * t + r.normal(0, noise, steps))))
    return out


def test_order_velocity():
    # 2026-11-17 at 1500 RPM: one wheel weight 123 mg -> 5.4 mm/s (ISO zone D); healthy 9.3 mg -> 0.41
    assert abs(order_velocity_mm_s(123.0, 25.05) - 5.419) < 0.01
    assert abs(order_velocity_mm_s(9.3, 25.05) - 0.410) < 0.01
    assert np.isnan(order_velocity_mm_s(10.0, np.nan)) and np.isnan(order_velocity_mm_s(10.0, 0.0))


def test_failure_time_and_onset():
    tr = Trajectory("x", np.arange(5.0), np.array([0.4, 0.9, 2.0, 4.0, 5.0]))
    assert abs(tr.failure_time(4.5) - 3.5) < 1e-9          # halfway between 4.0 (t=3) and 5.0 (t=4)
    assert tr.failure_time(9.0) is None
    late = tr.from_onset(0.8)
    assert late.t[0] == 0 and len(late) == 4 and tr.onset_time(0.8) == 1.0
    assert tr.from_onset(6.0) is None


def test_degradation_prior_recovers_population():
    m = DegradationModel(4.5).fit(exp_histories())
    a, b = m.prior_mean
    assert abs(a - np.log(0.4)) < 0.1 and abs(b - 0.30) < 0.05
    assert abs(np.sqrt(m.sigma2) - 0.05) < 0.02


def test_degradation_rul_adapts_to_a_fast_fan():
    m = DegradationModel(4.5).fit(exp_histories())
    t = np.arange(6.0)
    hi = np.exp(np.log(0.4) + 0.45 * t)                     # degrades 1.5x faster than the population
    true_fail = (np.log(4.5) - np.log(0.4)) / 0.45
    p = m.predict_rul(t, hi)
    assert p["started"] and abs(p["rul"] - (true_fail - 5)) < 0.5, p
    assert p["low"] <= true_fail - 5 <= p["high"]
    prior_only = m.predict_rul(t[:1], hi[:1])               # one reading: still close to a typical fan
    assert prior_only["rul"] > p["rul"] + 1


def test_degradation_beats_naive_and_flat_fan_never_fails():
    hist = exp_histories(n=6, steps=12) + [Trajectory("fast", np.arange(8.0),
                                                      np.exp(np.log(0.4) + 0.5 * np.arange(8.0)))]
    ev = evaluate(hist, {"threshold": 4.5})
    s = ev["summary"].set_index("metric")
    assert s.loc["MAE", "model"] < 0.7 * s.loc["MAE", "naive"], s
    m = DegradationModel(4.5).fit(hist)
    flat = m.predict_rul(np.arange(10.0), np.full(10, 1.0))
    assert flat["rul"] > 20                                 # no growth: very long or never (inf)


def test_degradation_before_onset_gives_no_rul():
    m = DegradationModel(4.5, onset=0.8).fit(exp_histories())
    p = m.predict_rul(np.arange(3.0), np.array([0.40, 0.42, 0.39]))
    assert not p["started"] and np.isnan(p["rul"])


def test_snapshot_rul_from_one_reading():
    m = DegradationModel(4.5, onset=0.8).fit(exp_histories())      # population rate about 0.30/step
    b = m.prior_mean[1]
    p = m.snapshot_rul(2.0)
    assert p["status"] == "degrading"
    assert abs(p["rul"] - (np.log(4.5) - np.log(2.0)) / b) < 0.1, p   # the level on a typical line
    assert p["low"] < p["rul"] < p["high"]
    assert m.snapshot_rul(3.5)["rul"] < p["rul"]                      # higher level, less life left
    healthy = m.snapshot_rul(0.4)
    assert healthy["status"] == "below onset" and np.isnan(healthy["rul"])
    failed = m.snapshot_rul(5.0)
    assert failed["status"] == "failed" and failed["rul"] == 0


def test_conservative_rul_is_the_low_quantile():
    m = DegradationModel(4.5, onset=0.8).fit(exp_histories())
    t, hi = np.arange(4.0), np.array([0.5, 0.9, 1.3, 1.9])
    p = m.predict_rul(t, hi)                                          # defaults: 90 % interval, 5 % safe
    assert p["safe"] == p["low"] and p["safe"] < p["rul"], p
    assert m.predict_rul(t, hi, safe_quantile=0.2)["safe"] > p["safe"]
    s = m.snapshot_rul(2.0)
    assert s["safe"] == s["low"] < s["rul"], s
    assert np.isnan(m.snapshot_rul(0.4)["safe"]) and m.snapshot_rul(5.0)["safe"] == 0
    trace = rul_trace(m, Trajectory("f", np.arange(10.0), np.exp(np.log(0.4) + 0.4 * np.arange(10.0))))
    deg = trace[trace["status"] == "degrading"]
    assert (deg["safe"] < deg["rul"]).all() and trace["safe"].iloc[-1] == 0


def test_rul_in_working_days():
    import predict_trajectory_rul as predict
    m = DegradationModel(4.5, onset=0.8).fit(exp_histories())
    typical = m.describe()["time_to_threshold"]
    sc = predict.rul_scale({"report": {"wear_life_working_days": 125, "conservative_quantile": 0.05}}, m)
    assert sc["days"] and abs(sc["per_unit"] - 125 / typical) < 1e-9 and sc["q"] == 0.05
    off = predict.rul_scale({"report": {"wear_life_working_days": 0}}, m)
    assert not off["days"] and off["per_unit"] == 1.0
    assert not predict.rul_scale({}, m)["days"]                       # no [report]: test steps
    try:
        predict.rul_scale({"report": {"conservative_quantile": 0.7}}, m)
        raise AssertionError("accepted a quantile above the median")
    except SystemExit:
        pass
    assert predict.days(26.9) == "26" and predict.days(np.inf) == "never" and predict.days(np.nan) == "-"
    assert predict.days_phrase(0.6) == "under 1 working day" and predict.days_phrase(1.9) == "1 working day"
    assert predict.days_phrase(52.99) == "52 working days"           # rounded down, never up
    trace = rul_trace(m, Trajectory("f", np.arange(4.0), np.array([0.5, 0.9, 1.3, 1.9])))
    line = predict.headline(m, trace, "steps", " mm/s", 0.9, sc)
    last = trace.iloc[-1]
    assert f"RUL {int(np.floor(last['safe'] * sc['per_unit']))} working days" in line, line
    assert f"median {int(np.floor(last['rul'] * sc['per_unit']))}" in line, line
    assert "steps" in predict.headline(m, trace, "steps", " mm/s", 0.9, off)


def test_degradation_linear_model():
    r = np.random.default_rng(3)
    hist = [Trajectory(f"l{j}", np.arange(10.0), 0.4 + s * np.arange(10.0) + r.normal(0, 0.05, 10))
            for j, s in enumerate(r.uniform(0.4, 0.6, 5))]
    m = DegradationModel(4.5, kind="linear").fit(hist)
    p = m.predict_rul(np.arange(4.0), 0.4 + 0.5 * np.arange(4.0))
    assert abs(p["rul"] - ((4.5 - 0.4) / 0.5 - 3)) < 0.6, p


def test_trajectories_from_table():
    # three runs per history at 1500 RPM, one thermal run and one 2000 RPM run that must be left out
    runs = [("fan01_T1", "a", "healthy", 9.3), ("fan01_T1", "b", "imbalance", 40.0),
            ("fan01_T1", "c", "imbalance", 123.0), ("fan01_T1", "d", "thermal", 9.0),
            ("fan01_T2", "e", "healthy", 9.0), ("fan01_T2", "f", "imbalance", 60.0),
            ("fan01", "g", "imbalance", 123.0)]
    df = windows_table(runs, rpm=1503.0)
    df["shaft_hz"] = df["rpm_mean"] / 60
    df.loc[df["run_id"] == "f", ["rpm_mean", "shaft_hz"]] = [2000.0, 2000.0 / 60]
    dcfg = dict(CFG["degradation"])
    trajs, notes = trajectories_from_table(df, dcfg)
    assert [t.name for t in trajs] == ["fan01_T1", "fan01_T2"]          # fan01 is not a history
    t1, t2 = trajs
    assert t1.runs == ["a", "b", "c"] and list(t1.t) == [0.0, 1.0, 2.0]
    assert abs(t1.hi[2] - order_velocity_mm_s(123.0, 1503.0 / 60)) < 0.2
    assert t2.runs == ["e"]
    assert any("speed" in n for n in notes) and any("failure mode" in n for n in notes)
    clock = trajectories_from_table(df, dcfg | {"time": "clock"})[0][0]
    assert np.allclose(clock.t, [0.0, 1.0, 2.0])                         # windows_table: runs 1 h apart


def test_rul_trace_follows_a_fan_to_the_threshold():
    m = DegradationModel(4.5, onset=0.8).fit(exp_histories())
    t = np.arange(10.0)
    tr = Trajectory("fast", t, np.exp(np.log(0.4) + 0.4 * t), [f"r{k}" for k in range(10)])
    trace = rul_trace(m, tr)
    k_fail = int(np.argmax(tr.hi >= 4.5))
    assert len(trace) == k_fail + 1 and list(trace["run_id"]) == tr.runs[:k_fail + 1]   # stops at failure
    assert trace["status"].iloc[-1] == "failed" and trace["rul"].iloc[-1] == 0
    below = trace[trace["hi"] < 0.8]
    assert len(below) == 2 and (below["status"] == "below onset").all() and below["rul"].isna().all()
    deg = trace[trace["status"] == "degrading"]
    assert np.allclose(deg["true_rul"], tr.failure_time(4.5) - deg["t"])
    err = (deg["rul"] - deg["true_rul"]).abs().to_numpy()
    assert err[-1] < 0.5 and err[-1] < err[0], err           # closer as the fan's own readings arrive
    running = rul_trace(m, Trajectory("running", t[:5], tr.hi[:5], tr.runs[:5]))
    assert len(running) == 5 and running["true_rul"].isna().all() and running["status"].iloc[-1] == "degrading"


def test_predict_loads_the_newest_degradation_model():
    import predict_trajectory_rul as predict
    from fanrul.models import save
    m = DegradationModel(4.5, onset=0.8).fit(exp_histories())
    runs = pd.DataFrame({"run_id": ["a", "b"]})
    cfg = dict(CFG) | {"degradation": dict(CFG["degradation"]) | {"step_hours": 2.0}}
    with tempfile.TemporaryDirectory() as d:
        folder = Path(d) / "models"
        for kind, stamp in [("degradation", "2026-11-20_090000"), ("degradation", "2026-11-21_090000"),
                            ("health_index", "2026-11-22_090000")]:
            save(m, kind, ["x"], runs, cfg, folder, stamp)
        path = predict.find_model(None, Path(d))
        assert path.name == "degradation_2026-11-21_090000.joblib"
        merged, differ = predict.with_model_settings(CFG, predict.load_model(path))
        assert differ == ["degradation"] and merged["degradation"]["step_hours"] == 2.0   # the model's settings
        assert merged["paths"] == CFG["paths"] and CFG["degradation"]["step_hours"] == 1.0
        assert predict.time_unit(merged["degradation"])[0] == "h"
        try:
            predict.load_model(folder / "health_index_2026-11-22_090000.joblib")
            raise AssertionError("loaded a health index as a degradation model")
        except SystemExit:
            pass


SWEEP_SPEEDS = [1000, 1050, 1100, 1150, 1250, 1300, 1350, 1400, 1450, 1500, 1550, 1600, 1650, 1700, 1750, 1850,
                1900, 1950, 2000]


def sweep_s(rpm):
    """A pretend rig's sensitivity (mm/s per g*mm): a resonance near 1300 RPM, as on 2026-12-03."""
    rpm = np.asarray(rpm, float)
    return 0.02 * (rpm / 1500) ** 2 * (1 + 3 * np.exp(-((rpm - 1300) / 110) ** 2))


def write_sweep(path, mass_g=0.8, radius_mm=60.0, residual=0.05, seed=0, extra_rows=()):
    """A recordSpeedSweep.m log: the healthy pass reads |R|, the mass pass |R + m*r*S|, with the fan's own
    unbalance R at a random angle at each speed (the sweep has no phase)."""
    r = np.random.default_rng(seed)
    head = ("recorded_at,run_id,pass,rpm_set,rpm,added_g,total_g,radius_mm,blade,sensor,accel_1x_mg,"
            "accel_1x_mm_s,spread_pct,result")
    rows = []
    for k, rpm in enumerate(SWEEP_SPEEDS):
        R = residual * np.exp(1j * r.uniform(0, 2 * np.pi))
        m = abs(R + mass_g * radius_mm * sweep_s(rpm))
        got = rpm + r.normal(0, 5)
        rows.append(f'"2026-12-03 16:{k:02d}","H{k}","healthy",{rpm},{got:.2f},0,0,,,"AccelB",1,{abs(R):.6g},2,"ok"')
        rows.append(f'"2026-12-03 15:{k:02d}","M{k}","mass",{rpm},{got:.2f},{mass_g},{mass_g},{radius_mm},1,'
                    f'"AccelB",1,{m:.6g},1,"ok"')
    Path(path).write_text("\n".join([head, *rows, *extra_rows]) + "\n")


def test_speed_correction_from_a_sweep():
    from fanrul.speed import SpeedCorrection
    with tempfile.TemporaryDirectory() as d:
        log = Path(d) / "speed_sweep_log.csv"
        write_sweep(log)
        corr = SpeedCorrection.from_sweep_log(log, 1500)
        assert corr.table["used"].all() and abs(corr.factor(1500) - 1) < 1e-12
        # One mass gives one level at 1500 RPM, at every speed (swept or between), though the raw readings
        # differ more than 3x; and the true factor lies within the bounds the sweep gives.
        true_1500 = 0.6 * 60 * sweep_s(1500)
        speeds = np.array(SWEEP_SPEEDS[:-1]) + 25
        raw = 0.6 * 60 * sweep_s(speeds)
        corrected = raw * np.array([corr.factor(s) for s in speeds])
        assert raw.max() / raw.min() > 3, raw
        assert np.all(np.abs(corrected / true_1500 - 1) < 0.10), corrected / true_1500
        for s in SWEEP_SPEEDS[::3]:
            lo, hi = corr.factor_bounds(s)
            assert lo <= sweep_s(1500) / sweep_s(s) <= hi
        w_rpm, w_f = corr.worst()
        assert abs(w_rpm - 1300) <= 60 and w_f < 1                     # the resonance reads most
        assert corr.covers(990) and not corr.covers(950) and not corr.covers(2100)   # 25 RPM past the ends

        # A speed where the mass barely shows over the fan's own unbalance is left out; "check" rows, rows
        # that were not "ok" and older repeats are ignored; another sensor is refused.
        write_sweep(log, extra_rows=[
            '"2026-12-03 17:00","X1","healthy",1700,1700,0,0,,,"AccelB",1,0.9,2,"ok"',
            '"2026-12-03 17:01","X2","check",1700,1700,0.6,0.6,60,1,"AccelB",1,9.9,1,"ok"',
            '"2026-12-03 17:02","X3","mass",1750,1750,0.8,0.8,60,1,"AccelB",1,99,1,"discarded"'])
        corr = SpeedCorrection.from_sweep_log(log, 1500)
        row = corr.table.set_index("rpm_set").loc[1700]
        assert not row["used"] and "healthy" in row["reason"] and abs(row["healthy_mm_s"] - 0.9) < 1e-9
        assert corr.table.set_index("rpm_set").loc[1750, "mass_mm_s"] < 99
        write_sweep(log, extra_rows=['"2026-12-03 17:03","X4","mass",1800,1800,0.8,0.8,60,1,"AccelA",1,1,1,"ok"'])
        try:
            SpeedCorrection.from_sweep_log(log, 1500)
            raise AssertionError("accepted a sweep of another sensor")
        except ValueError:
            pass


def test_speed_threshold_modes():
    from fanrul.speed import SpeedCorrection, SpeedError, reference_level
    m = DegradationModel(4.5, onset=0.8).fit(exp_histories())
    dcfg = {"speed_rpm": 1500, "speed_tolerance_rpm": 50}
    with tempfile.TemporaryDirectory() as d:
        write_sweep(Path(d) / "log.csv")
        corr = SpeedCorrection.from_sweep_log(Path(d) / "log.csv", 1500)
    f = corr.factor(1300)
    run = reference_level(3.0, 1300, 4.5, dcfg, corr, "running")
    assert run["corrected"] and abs(run["hi"] - 3.0 * f) < 1e-12 and abs(run["threshold"] - 4.5 * f) < 1e-12
    # "running": with the exponential model the RUL depends only on the reading against 4.5 at that speed
    p = m.snapshot_rul(run["hi"], threshold=run["threshold"])
    assert abs(p["rul"] - m.snapshot_rul(3.0)["rul"]) < 1e-9
    ref = reference_level(3.0, 1300, 4.5, dcfg, corr, "reference")
    assert ref["threshold"] == 4.5 and ref["hi"] == run["hi"]
    assert m.snapshot_rul(ref["hi"], threshold=ref["threshold"])["rul"] > p["rul"]   # 1300 reads high: more left
    w_rpm, w_f = corr.worst()
    worst = reference_level(2.0, 1500, 4.5, dcfg, corr, "worst")      # even at 1500: the resonance's limit
    assert not worst["corrected"] and worst["hi"] == 2.0 and abs(worst["threshold"] - 4.5 * w_f) < 1e-12
    assert m.snapshot_rul(worst["hi"], threshold=worst["threshold"])["rul"] < m.snapshot_rul(2.0)["rul"]
    # The onset is an imbalance level, so it is judged on the 1500 RPM scale: 0.5 mm/s at the resonance is
    # healthy, at a slow speed it is past the onset.
    assert m.snapshot_rul(**_snap(reference_level(0.5, 1300, 4.5, dcfg, corr)))["status"] == "below onset"
    slow = reference_level(0.5, 1050, 4.5, dcfg, corr)
    assert slow["hi"] > 0.8 and m.snapshot_rul(**_snap(slow))["status"] == "degrading"
    # Within the model's band, and without a speed, the reading is used as it is.
    for rpm in (1520, None):
        same = reference_level(2.0, rpm, 4.5, dcfg, corr)
        assert not same["corrected"] and same["hi"] == 2.0 and same["threshold"] == 4.5
    for bad, c in [(700, corr), (1300, None)]:
        try:
            reference_level(2.0, bad, 4.5, dcfg, c)
            raise AssertionError(f"accepted {bad} RPM")
        except SpeedError as e:
            assert f"{bad} RPM" in str(e)
    try:
        m.snapshot_rul(1.0, threshold=0.5)
        raise AssertionError("accepted a threshold below the onset")
    except ValueError:
        pass


def _snap(adj):
    return {"hi_now": adj["hi"], "threshold": adj["threshold"]}


def test_check_script_converts_the_speed():
    import subprocess
    from fanrul.models import save
    ml = Path(__file__).resolve().parent.parent
    m = DegradationModel(4.5, onset=0.8).fit(exp_histories())
    with tempfile.TemporaryDirectory() as d:
        d = Path(d)
        write_sweep(d / "log.csv")
        save(m, "degradation", ["x"], pd.DataFrame({"run_id": ["a"]}), CFG, d / "models", "2026-12-03_170000")
        text = (ml / "config.toml").read_text()
        old = 'speed_sweep_log = "../data/speed_sweep_log.csv"'
        assert old in text
        (d / "config.toml").write_text(text.replace(old, f'speed_sweep_log = "{(d / "log.csv").as_posix()}"'))

        def check(level, rpm):
            r = subprocess.run([sys.executable, str(ml / "predict_snapshot_rul.py"), "--level", str(level), "--rpm", str(rpm),
                                "--config", str(d / "config.toml"), "--output", str(d)],
                               capture_output=True, text=True)
            return r.returncode, (r.stdout + r.stderr).strip().splitlines()

        code, lines = check(3.0, 1300)
        assert code == 0 and lines[0].startswith("Speed corr.") and lines[2].startswith("Limit"), lines
        assert lines[3].startswith("RUL"), lines
        assert lines[-2].startswith("Worst speed") and "reach" in lines[-1], lines   # worst_line
        code, lines = check(2.0, 1500)                                 # the model's own speed: as before
        assert code == 0 and lines[0].startswith("RUL") and not any("Speed corr." in x for x in lines), lines
        assert lines[-2].startswith("Worst speed") and "already" in lines[-1], lines   # 2.0 is above 4.5 there
        code, lines = check(0.5, 1500)                                 # healthy: no trend, no worst line
        assert code == 0 and not any(x.startswith("Worst speed") for x in lines), lines
        code, lines = check(2.0, 700)
        assert code == 1 and lines[-1].startswith("RUL") and "outside the speed sweep" in lines[-1], lines


if __name__ == "__main__":
    tests = [(name, fn) for name, fn in sorted(globals().items()) if name.startswith("test_")]
    failed = 0
    for name, fn in tests:
        try:
            fn()
            print(f"PASS  {name}")
        except Exception as e:  # noqa: BLE001 - report every failure, then exit non-zero
            failed += 1
            print(f"FAIL  {name}: {type(e).__name__}: {e}")
    print(f"\n{len(tests) - failed}/{len(tests)} passed")
    sys.exit(1 if failed else 0)

# ML Model: Fan Health & Remaining Useful Life

Python pipeline that builds features from [`../data/`](../data/) recordings written by `recordRun.m`, scores health and fault modes, and predicts remaining useful life (RUL) without modifying raw DAQ files.

For why these models, thresholds, speed-correction conventions, and feature filters were chosen — along with data collection reasoning, small-mass detection, and empirical results — see [`../docs/01_Data_Collection.docx`](../docs/01_Data_Collection.docx), [`../docs/rul_and_ml_methodology.docx`](../docs/rul_and_ml_methodology.docx), [`../docs/02_Experimental_Results.docx`](../docs/02_Experimental_Results.docx), and [`../docs/03_Value_and_Fleet_Deployment.docx`](../docs/03_Value_and_Fleet_Deployment.docx).

## Pipeline modules at a glance

| Component | Entry points / Outputs | Inputs needed to train or score |
| --- | --- | --- |
| Feature extractor | `build_features.py` -> `output/features.csv` | Labelled runs in `../data/run_log.csv` + run CSVs |
| Health index | `train_models.py --task health` -> `output/health_scores.csv` | Multiple healthy runs per operating speed |
| Fault classifier | `train_models.py --task fault` -> `output/models/fault_*.joblib` | Repeated runs across healthy and fault classes (e.g., thermal severity 1–3 via `recordThermal.m`) |
| Degradation RUL | `train_models.py --task degradation`, `predict_trajectory_rul.py`, `predict_snapshot_rul.py` | Run-to-threshold imbalance histories (`fan01_T*` at 1500 RPM via `recordTrajectory.m`); `T1`–`T3` recorded, `T4`–`T5` pending |
| Speed correction | `check_speed_calibration.py`, used by `predict_snapshot_rul.py` -> called by `checkFanRul.m` | Paired healthy + known-mass passes in `../data/speed_sweep_log.csv` |
| Supervised RUL regressor | `train_models.py --task rul` | Multiple fans run to actual failure with failure timestamps in `../data/failures.csv` |

## Setup (once)

Create `.venv` at the **repository root** (also shared by [`../daq/analysis/check_recording.py`](../daq/README.md#analysischeck_recordingpy-check-a-recording), `recordTrajectory.m`, and `checkFanRul.m`):

```sh
python -m venv .venv
.venv\Scripts\pip install -r ml_model/requirements.txt -r daq/analysis/requirements.txt
```

(On macOS/Linux, use `.venv/bin/pip` and `.venv/bin/python`.)

## Usage

Run commands from the **repository root**:

```sh
.venv\Scripts\python ml_model/train_models.py                                 # extract new features and train all available tasks
.venv\Scripts\python ml_model/train_models.py --task health                   # single task: health | fault | rul | degradation
.venv\Scripts\python ml_model/train_models.py --rebuild                       # recompute all cached features (after editing [features]/[windows])
.venv\Scripts\python ml_model/build_features.py                               # build output/features.csv only
.venv\Scripts\python ml_model/predict_trajectory_rul.py --fan fan01_T6        # table of RUL after each step + current prediction
.venv\Scripts\python ml_model/predict_trajectory_rul.py --fan fan01_T6 --plot # save HI & RUL plot to output/predictions/ (--show opens)
.venv\Scripts\python ml_model/predict_trajectory_rul.py --fan fan01_T6 --brief # single-line output (used live by recordTrajectory.m)
.venv\Scripts\python ml_model/predict_snapshot_rul.py --level 2.30 --rpm 1498 # snapshot RUL from one AccelB 1x reading (used by checkFanRul.m)
.venv\Scripts\python ml_model/check_speed_calibration.py                      # inspect speed correction S(rpm) and check pass accuracy
.venv\Scripts\python ml_model/tests/test_pipeline.py                          # synthetic signal and pipeline unit checks
.venv\Scripts\python ml_model/tests/evaluate_rul_quantiles.py                # evaluate quantile conservatism on real histories
```

### Common CLI options

- `train_models.py`, `build_features.py`, `predict_trajectory_rul.py`, and `predict_snapshot_rul.py` accept `--config <toml>` and `--output <dir>` to isolate experiments from the default `ml_model/output/`.
- `predict_trajectory_rul.py` also accepts `--data <dir>`, `--model <path/to/degradation_*.joblib>`, and `--rebuild`.
- `predict_snapshot_rul.py` also accepts `--model <path/to/degradation_*.joblib>`.

## Outputs (`ml_model/output/`)

Generated locally (gitignored):

| Path | Contents |
| --- | --- |
| `features.csv` | Windowed feature table (labels, metadata columns, and features) |
| `health_scores.csv` | Per-window relative health score (`1` ~ nominal healthy speed band) |
| `degradation_predictions.csv` | Held-out predictions vs. true RUL in test steps |
| `models/<kind>_<time>.joblib` | Saved model artifact with feature names, training run IDs, and settings |
| `reports/report_<time>.md` | Training metrics, data quality warnings, and quantile/error summaries |
| `predictions/rul_<fan>_<time>.png` | HI trace, fitted trend, and conservative RUL plot from `predict_trajectory_rul.py --plot` |
| `cache/` | Per-run cached features keyed by settings hash (safe to delete) |

## Workflow by task

```text
../data/run_log.csv ──> run selection ([runs]) ──> g calibration ([calibration]) ──> 5 s windows ([windows])
   ──> 65 window columns ([features]) ──> feature table + labels + ../data/failures.csv
   ──> health index ([health]) | fault classifier ([model]) | RUL regressor ([rul]) | degradation RUL ([degradation])
```

### Degradation RUL (`predict_trajectory_rul.py` & `recordTrajectory.m`)

1. Ensure a trained degradation model exists in `ml_model/output/models/degradation_*.joblib` (run `.venv\Scripts\python ml_model/train_models.py --task degradation`).
2. Record stepped imbalance histories at 1500 RPM with [`recordTrajectory.m`](../daq/README.md#recordtrajectorym-guided-run-to-threshold-histories) (`cal`, then `T1`..`T5` using `fan01_T*`).
   - Planned ratios in `recordTrajectory.m`: `T1` (`1.3`), `T2` (`1.6`), `T3` (`1.2`), `T4` (`1.45`), `T5` (`1.8`).
   - After each step, `recordTrajectory.m` automatically runs `predict_trajectory_rul.py --brief` unless `S.LiveRul = false`.
3. Inspect full step-by-step history estimates with `predict_trajectory_rul.py --fan fan01_T<n> --plot`. Fans used to train the active model are flagged as in-sample.

### Single-reading fan check (`predict_snapshot_rul.py` & `checkFanRul.m`)

- Run directly via CLI with AccelB 1× (`mm/s`) and shaft speed (`RPM`):
  ```sh
  .venv\Scripts\python ml_model/predict_snapshot_rul.py --level 2.30 --rpm 1498
  ```
- At the rig, `checkFanRul` in MATLAB records 60 s into `../RUL_test/` (outside `data/`), extracts AccelB 1×, and invokes `predict_snapshot_rul.py` automatically.
- Below the `0.8 mm/s` onset (at 1500 RPM equivalent), no RUL is printed; at or above the `4.5 mm/s` failure threshold, RUL reports `0`.

### Multi-speed correction (`check_speed_calibration.py`)

- When `predict_snapshot_rul.py` receives an RPM outside `1500 ± 50`, it reads `../data/speed_sweep_log.csv`, interpolates `ln S(rpm)`, and converts the reading to its 1500 RPM equivalent (`level * S(1500) / S(rpm)`).
- Run `.venv\Scripts\python ml_model/check_speed_calibration.py` to print per-speed `S` bounds, scale factors, and the verification `"check"` pass errors.
- If the fan's physical mounting or support surface changes, re-record healthy and mass passes with [`recordSpeedSweep.m`](../daq/README.md#recordspeedsweepm-the-fan-at-every-speed) in one undisturbed session. `speed_sweep_log.csv` is read dynamically at check time (no model retraining required).

### Supervised RUL regressor (`train_models.py --task rul`)

For future multi-fan run-to-failure campaigns:

1. Record 3–5+ physical fans under identical conditions (`recordRun.m` unattended or periodic snapshots), each with a distinct `fan_id`.
2. Define failure consistently (`[rul] failure_rule` in `config.toml`), or create `../data/failures.csv` from [`failures_template.csv`](failures_template.csv):
   ```csv
   fan_id,failed_at,criterion,notes
   fan02,2027-01-15 14:30:00,AccelB 1x above 100 mg for 10 min,bearing noise audible
   ```

### Rehearsing on synthetic histories

Generate a temporary synthetic dataset (~480 MB) in `recordRun.m` format and run training/prediction without touching `../data/`:

```sh
.venv\Scripts\python ml_model/tests/generate_synthetic_histories.py --check
.venv\Scripts\python ml_model/train_models.py --config <printed_folder>/config.toml --task degradation
.venv\Scripts\python ml_model/predict_trajectory_rul.py --config <printed_folder>/config.toml --fan fan01_T6 fan01_T7 --plot
```

After retraining on new real histories (`T4`, `T5`), re-run `ml_model/tests/evaluate_rul_quantiles.py` to check empirical shortfall rates.

## Configuration (`ml_model/config.toml`)

Key sections in [`config.toml`](config.toml):

| Section | Key options | Notes |
| --- | --- | --- |
| `[paths]` | `data_dir`, `failures_file`, `speed_sweep_log` | Defaults to `../data/...` |
| `[runs]` | `start_after`, `exclude_runs` | Excludes pre-grounding-fix runs, `baseline_fan_off`, and `discarded` runs |
| `[calibration]` / `[windows]` / `[features]` | sensor calibration fallback, window length/step, spectral bands | Must match `daq/recordTrajectory.m` settings when comparing 1× levels |
| `[health]` | `min_healthy_runs`, `spread_floor` | Speed-band healthy distance baseline |
| `[degradation]` | `fans = ["*_T*"]`, `speed_rpm = 1500`, `onset_mm_s = 0.8`, `threshold_mm_s = 4.5`, `time = "step"`, `model = "exponential"` | Keep in sync with `recordTrajectory.m` and `checkFanRul.m`; use `time = "clock"` for real-time run-to-failure logs |
| `[speed]` | `threshold_at = "reference"`, `worst_line = true`, `min_ratio`, `edge_rpm` | Controls `predict_snapshot_rul.py` speed normalization (`"reference"`, `"running"`, or `"worst"`) |
| `[report]` | `wear_life_working_days = 125`, `conservative_quantile = 0.05` | Scales display output in `predict_trajectory_rul.py` and `predict_snapshot_rul.py` (`0` shows raw test steps); edit without retraining |

Generated feature columns per 5 s half-overlapping window: `order1_mg`, `order2_mg`, `order3_mg`, interference-masked `band_<lo>_<hi>_rms_mg`, `rms_mg`, `peak_mg`, `crest`, `kurtosis`, `skewness`, `hf_rms_mg`, `hf_kurtosis`, `hf_crest`, `centroid_hz`, plus `rpm_mean`, `rpm_std`, `shaft_hz`, `meter_W`, `meter_I`, `meter_PF`, `tc_ambient_c`, and `tc_rise_<name>_c` (non-diagnostic `meter_V` and `*_mean_g` are excluded from model inputs).

## Files

| File | Contents |
| --- | --- |
| [`config.toml`](config.toml) | Pipeline paths, windowing, degradation, speed correction, and report settings |
| [`train_models.py`](train_models.py), [`build_features.py`](build_features.py) | CLI entry points for model training and standalone feature export |
| [`predict_trajectory_rul.py`](predict_trajectory_rul.py) | Step-by-step RUL prediction CLI (`--brief`, `--plot`) for ongoing or complete trajectories |
| [`predict_snapshot_rul.py`](predict_snapshot_rul.py) | Single-recording snapshot RUL + speed correction CLI called by `daq/checkFanRul.m` |
| [`check_speed_calibration.py`](check_speed_calibration.py) | Inspects `S(rpm)` calibration curve and `"check"` pass errors |
| [`fanrul/__init__.py`](fanrul/__init__.py) | Package overview |
| [`fanrul/config.py`](fanrul/config.py) | Config loader, path resolution, and settings hash for caching |
| [`fanrul/runs.py`](fanrul/runs.py) | `run_log.csv` loader, filtering, and synchronized sensor file reader |
| [`fanrul/features.py`](fanrul/features.py) | Windowed vibration, electrical, and thermal feature extraction |
| [`fanrul/dataset.py`](fanrul/dataset.py) | Dataset assembly, target labeling, and data warnings |
| [`fanrul/health.py`](fanrul/health.py) | Per-speed-band healthy baseline distance index |
| [`fanrul/models.py`](fanrul/models.py) | Fault classifier, RUL regressor, evaluation, and serialization |
| [`fanrul/degradation.py`](fanrul/degradation.py) | Bayesian exponential degradation trend + `snapshot_rul` |
| [`fanrul/speed.py`](fanrul/speed.py) | Speed-sweep sensitivity curve `S(rpm)` and reference-speed normalization |
| [`tests/test_pipeline.py`](tests/test_pipeline.py) | Automated unit/integration tests on synthetic data |
| [`tests/generate_synthetic_histories.py`](tests/generate_synthetic_histories.py) | Synthetic DAQ degradation history generator for rehearsal |
| [`tests/evaluate_rul_quantiles.py`](tests/evaluate_rul_quantiles.py) | Empirical quantile calibration evaluator across `T1`–`T3` |
| [`failures_template.csv`](failures_template.csv) | Template header for `../data/failures.csv` |

## Methodology and experimental background

- **Data-collection rationale & how small blade masses (`0.03–0.043 g`) are detected:** [`docs/01_Data_Collection.docx`](../docs/01_Data_Collection.docx)
- **Model selection, prior parameters, snapshot vs. history RUL, speed correction equations, and CV design:** [`docs/rul_and_ml_methodology.docx`](../docs/rul_and_ml_methodology.docx)
- **Empirical results (`T1`–`T3` LOOCV errors, speed sweep measurements, thermal runs, and next experiments):** [`docs/02_Experimental_Results.docx`](../docs/02_Experimental_Results.docx)
- **Value to AWS and fleet deployment roadmap:** [`docs/03_Value_and_Fleet_Deployment.docx`](../docs/03_Value_and_Fleet_Deployment.docx)
- **Rig hardware & MATLAB acquisition scripts:** [`daq/README.md`](../daq/README.md)

# AWS Fan Failure Prediction Model

Hardware data-acquisition suite, ESP32 optical tachometer firmware, and Python predictive-maintenance pipeline for fan vibration, thermal, electrical, and speed monitoring and remaining-useful-life (RUL) estimation.

## Repository layout

Usage guides live inside each code directory (`README.md`); engineering rationale, architecture trade-offs, and experimental findings live in [`docs/`](docs/architecture_and_hardware.docx) as Word documents.

### Code & Data

| Directory | Contents | Guide |
| --- | --- | --- |
| [`daq/`](daq/) | MATLAB acquisition (`recordRun.m`, `liveSensorMonitor.m`, guided `recordTrajectory`/`SpeedSweep`/`Thermal`, `checkFanRul.m`, `calibrateAccelerometers.m`), hardware fakes in `tests/`, Chroma 66202 GPIB driver (`power_meter/`), and recording quality checker (`analysis/check_recording.py`) | [`daq/README.md`](daq/README.md) |
| [`ml_model/`](ml_model/) | Python feature pipeline, speed-band health index, fault classifier, Bayesian exponential degradation RUL (`train_models.py`, `predict_trajectory_rul.py`, `predict_snapshot_rul.py`, `check_speed_calibration.py`), config, and tests | [`ml_model/README.md`](ml_model/README.md) |
| [`firmware/fan-rpm-display/`](firmware/fan-rpm-display/) | PlatformIO / Arduino ESP32 optical tachometer (`PCNT`) with OLED display and USB-serial RPM stream | [`firmware/fan-rpm-display/README.md`](firmware/fan-rpm-display/README.md) |
| [`data/`](data/) | Synchronized test recordings (`runs/`) and master CSV logs (`run_log.csv`, `trajectory_log.csv`, `speed_sweep_log.csv`, `thermal_log.csv`, `calibration/`) | — |

### Documentation (`docs/`)

| Document | Focus |
| --- | --- |
| [`docs/architecture_and_hardware.docx`](docs/architecture_and_hardware.docx) | Why these sensors, NI DAQ rates & anti-alias filtering, relative thermocouple rises vs. cold-junction drift, ESP32 `PCNT` tach, Chroma ÷10 scaling, and calibration/test-isolation rules were chosen |
| [`docs/01_Data_Collection.docx`](docs/01_Data_Collection.docx) | Why and how each dataset was collected (`recordRun`, `recordTrajectory`, `recordSpeedSweep`, `recordThermal`) and how small blade masses (`0.03–0.043 g`) are detected |
| [`docs/rul_and_ml_methodology.docx`](docs/rul_and_ml_methodology.docx) | How `ml_model/` works today as a baseline and what changes in configuration, field sensors (accelerometers, thermocouples, power meters), features, and RUL modeling (`--task rul`, `time = "clock"`, `cap_hours`, `GroupKFold`) with natural run-to-failure data |
| [`docs/02_Experimental_Results.docx`](docs/02_Experimental_Results.docx) | Grounding & signal-quality fixes, `T1`–`T3` LOOCV validation results, 2026-12-01/03 speed sweeps ([`docs/figures/healthy_speeds.png`](docs/figures/healthy_speeds.png)), thermal sessions, and open work |
| [`docs/03_Value_and_Fleet_Deployment.docx`](docs/03_Value_and_Fleet_Deployment.docx) | Value to the sponsor today, why fleet scale and operating horizon make collecting run-to-failure data easy, and concrete next steps to finish training |

## Quick start

### 1. Python environment (run from repo root)

Create a single shared virtual environment `.venv` at the repository root (used by `daq/analysis/`, `ml_model/`, `daq/recordTrajectory.m`, and `daq/checkFanRul.m`):

```sh
python -m venv .venv
.venv\Scripts\pip install -r ml_model/requirements.txt -r daq/analysis/requirements.txt
```

(On macOS/Linux, replace `.venv\Scripts\` with `.venv/bin/`.) MATLAB's `pyenv` only needs `daq/power_meter/requirements.txt` (`pyvisa>=1.14`) to talk to the Chroma 66202 meter.

### 2. Acquire & check rig recordings (MATLAB, Current Folder = `daq/`)

```matlab
liveSensorMonitor         % live sensor & vibration FFT check (nothing saved)
recordRun                 % single labelled run into data/runs/ and data/run_log.csv
recordTrajectory("T1")    % guided stepped imbalance history at 1500 RPM
recordSpeedSweep("mass")  % guided multi-speed sweep for S(rpm) normalization
recordThermal             % guided alternating healthy/heated session
checkFanRul               % 60 s fan check saved to ../RUL_test/ outside data/
```

Without rig hardware connected, rehearse the guided workflows from `daq/`:

```matlab
addpath tests
rehearseTrajectory
rehearseSpeedSweep
rehearseThermal
```

### 3. Inspect recordings & run ML pipeline (CLI from repo root)

```sh
.venv\Scripts\python daq/analysis/check_recording.py                       # inspect signal quality of newest run
.venv\Scripts\python ml_model/train_models.py                             # extract features and train available models
.venv\Scripts\python ml_model/predict_trajectory_rul.py --fan fan01_T3 --plot  # step-by-step trajectory RUL
.venv\Scripts\python ml_model/predict_snapshot_rul.py --level 2.30 --rpm 1498  # snapshot RUL for one reading
.venv\Scripts\python ml_model/check_speed_calibration.py                   # print speed-sweep S(rpm) scaling
.venv\Scripts\python ml_model/tests/test_pipeline.py                       # run unit and synthetic integration checks
```

## License

Apache License 2.0 — see [`LICENSE`](LICENSE).

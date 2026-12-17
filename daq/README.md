# DAQ & Rig Recording Suite (MATLAB + Python)

Records every sensor on the fan test rig synchronously and writes labelled recordings for health monitoring and remaining-useful-life (RUL) modeling:

```text
 3× ADXL1002 accelerometers ── NI PXIe-6124 (80 kS/s ──> low-pass FIR ──> 8 kS/s) ──┐
 3× Type T thermocouples ───── NI PXIe-6363 (8 S/s) ──────────────────────────────┼──> recordRun.m ──> ../data/runs/TestRun_<date>_*
 Chroma 66202 ─── GPIB ─────── power_meter/chroma_66202.py ───────────────────────┤       │          ../data/run_log.csv (labels)
 ESP32 tach display ─── USB serial (COM port) ────────────────────────────────────┘       │
                                                                                          └──> guided & check scripts
```

For hardware selection, signal-conditioning choices, data-collection rationale, small-mass detection (`0.03–0.043 g`), and experimental findings, see the Word documents in [`../docs/`](../docs/architecture_and_hardware.docx) (especially [`../docs/01_Data_Collection.docx`](../docs/01_Data_Collection.docx)).

## Contents

- [Quick start](#quick-start)
- [One-time setup](#one-time-setup)
- [Folder layout](#folder-layout)
- [How to use each script](#how-to-use-each-script)
- [Run labels](#run-labels)
- [Settings: `daq_config.m`](#settings-daq_configm)
- [Output files](#output-files)
- [Code reference](#code-reference)
- [Architecture and experimental background](#architecture-and-experimental-background)
- [Troubleshooting](#troubleshooting)
- [Repository and sync notes](#repository-and-sync-notes)

## Quick start

Run MATLAB scripts with `daq/` as the Current Folder, and run Python commands from the repository root (with `.venv\Scripts\python` on Windows or `.venv/bin/python` on macOS/Linux):

1. Optional live sensor check (nothing is saved): run `liveSensorMonitor` in MATLAB and close the window when done.
2. Record a single labelled run: open or run `recordRun` in MATLAB, enter the run's labels in the two dialogs, and wait for completion (120 s by default).
3. Files are written to `../data/runs/` and appended to `../data/run_log.csv`.
4. Verify recording quality from the repository root:

```sh
.venv\Scripts\python daq/analysis/check_recording.py
```

| Task | Command |
| --- | --- |
| Live sensor & FFT monitor | `liveSensorMonitor` (in MATLAB, from `daq/`) |
| Record one labelled run | `recordRun` (in MATLAB, from `daq/`) |
| Guided RUL imbalance trajectory | `recordTrajectory("cal")`, then `recordTrajectory("T1")` .. `recordTrajectory("T5")` |
| Guided multi-speed sweep | `recordSpeedSweep("healthy")`, then `recordSpeedSweep("mass")` |
| Guided alternating thermal session | `recordThermal` |
| One-recording RUL check (saved outside `data/`) | `checkFanRul` |
| Rehearse guided scripts without rig hardware | `addpath tests`, then `rehearseTrajectory`, `rehearseSpeedSweep`, or `rehearseThermal` |
| Fix or update a run's labels safely | `labelRun("TestRun_<date>", ...)` |
| Recalibrate resting accelerometer zeros | `calibrateAccelerometers` |
| Check a recording's signal quality | `.venv\Scripts\python daq/analysis/check_recording.py <run>` (from repo root) |
| Compare against a fan-off baseline | `.venv\Scripts\python daq/analysis/check_recording.py <run> --baseline data/runs/<fan-off run>` |
| Train or evaluate ML models | `.venv\Scripts\python ml_model/train_models.py`, `.venv\Scripts\python ml_model/predict_trajectory_rul.py --fan <id>` — see [`../ml_model/README.md`](../ml_model/README.md) |
| Browse runs for training | Open `../data/run_log.csv` and filter by `failure_mode` |

## One-time setup

| Component | Requirement |
| --- | --- |
| NI DAQ cards | NI-DAQmx drivers and MATLAB Data Acquisition Toolbox |
| Power meter | Keysight/Agilent 82357B USB-GPIB adapter, [Keysight IO Libraries Suite](https://www.keysight.com/find/iosuite) (unplug the adapter while installing), and Python 3 with PyVISA (`pip install -r daq/power_meter/requirements.txt`) configured as MATLAB's `pyenv`. MATLAB talks to the meter via Python, so Instrument Control Toolbox is not needed |
| ESP32 tachometer | Board flashed with [`../firmware/fan-rpm-display/`](../firmware/fan-rpm-display/README.md) and Silicon Labs CP210x USB-UART driver on Windows (`COM3` on the lab PC; close any serial monitor before recording) |
| Analysis & ML environment | Create `.venv` at the **repository root**: `python -m venv .venv`, then `.venv\Scripts\pip install -r ml_model/requirements.txt -r daq/analysis/requirements.txt`. `recordTrajectory.m` and `checkFanRul.m` invoke `ml_model/` through this root `.venv` (MATLAB's system `pyenv` does not need `numpy`, `scipy`, or `pandas`) |

## Folder layout

Inside `daq/`:

```text
daq/
├── daq_config.m               all channels, calibration, rates, ports, paths, and failure modes
├── liveSensorMonitor.m        live multi-panel monitor + vibration FFT (nothing saved)
├── recordRun.m                single synchronized recording into ../data/
├── recordTrajectory.m         guided step-by-step imbalance histories (cal, T1..T5)
├── recordSpeedSweep.m         guided multi-speed sweep (healthy, mass, check passes)
├── recordThermal.m            guided alternating heated/healthy runs
├── checkFanRul.m              60 s fan check saved outside data/ + snapshot RUL printout
├── labelRun.m                 inspect or update run_log.csv labels safely
├── calibrateAccelerometers.m  measure at-rest voltages and update ZeroG in daq_config.m
├── lib/                       shared DAQ, tach, label, log, and 1× vibration helpers
├── analysis/                  check_recording.py signal-quality inspector & requirements.txt
├── power_meter/               Chroma 66202 PyVISA driver, standalone logger, requirements.txt
├── tools/adxl1002/            accelerometer-only streaming & two-point calibration tools
└── tests/                     rehearseTrajectory/SpeedSweep/Thermal + hardware mocks in fakes/
```

Generated folders and sibling directories referenced by `daq/` (paths relative to repo root):

| Path | Purpose |
| --- | --- |
| `.venv/` | Root Python virtual environment used by `daq/analysis/`, `ml_model/`, `recordTrajectory.m`, and `checkFanRul.m` (local only, gitignored) |
| `data/` | Recorded runs (`data/runs/`), master logs (`run_log.csv`, `trajectory_log.csv`, `speed_sweep_log.csv`, `thermal_log.csv`), and calibration log (`data/calibration/`) |
| `data/legacy/` | Pre-2026-11-12 recordings without anti-alias filtering/grounding — excluded from training (gitignored) |
| `data/archive/` | Superseded early runs (gitignored) |
| `ml_model/` | Feature builder, health index, classifier, and degradation RUL pipeline (writes outputs to `ml_model/output/`, gitignored) |
| `../RUL_test/` | `checkFanRul.m` check folder created **next to** the repo root so test recordings never enter `data/` or git |
| `daq/power_meter/data/` | Default output folder when `chroma_66202.py` is run standalone (gitignored) |

Keep `daq/`, `ml_model/`, and `data/` as siblings under the repository root: both MATLAB (`daq_config.m`, `recordTrajectory.m`, `checkFanRul.m`) and Python (`analysis/check_recording.py`, `ml_model/config.toml`) locate sibling directories relative to the repository root.

## How to use each script

### `liveSensorMonitor.m`: check every sensor

Shows the last 10 s of every sensor, updated roughly every 0.5 s, until you close the figure. Nothing is saved. Uses channels and calibration from `daq_config.m`.

| Panel | Shows |
| --- | --- |
| Acceleration | Each accelerometer in g, plotted as 10 ms min/max bins so spikes remain visible. Legend lists latest mean and peak-to-peak g |
| Vibration FFT | Single-sided Hann amplitude spectrum of the last `cfg.FftSeconds` (1 s -> 1 Hz resolution, mean removed, log y-axis in g), starting at 2 Hz. Reads true amplitude on a bin and up to ~15 % low between bins; flat up to 3.2 kHz (see [architecture docs](../docs/architecture_and_hardware.docx)) |
| Temperature | Thermocouple readings in °C |
| V, I, W, PF, FREQ | Chroma 66202 meter values (current-derived items scaled per [power meter settings](../docs/architecture_and_hardware.docx)) |
| RPM | Live ESP32 fan speed, or `"not connected"` |

| Quick symptom check | Likely cause |
| --- | --- |
| Thermocouple shows `NaN C` | Open, unwired, or out-of-range thermocouple |
| Accelerometer sits near `-63 g` | Open channel / 0 V input — check sensor supply and wiring |
| Gaps in meter panels | Failed VISA query (printed to MATLAB Command Window) |
| RPM says `"not connected"` | ESP32 not found (see [Troubleshooting](#troubleshooting)) |
| RPM reads `0` while spinning | Tach pulse wire not reaching ESP32 |

Top-of-script settings: `cfg.WindowSeconds` (`10`), `cfg.MaxPlotPoints` (`2000`), `cfg.FftSeconds` (`1`).

### `recordRun.m`: record a run

1. Edit top-of-script overrides if needed:
   - `cfg.Duration`: recording length in seconds (`120`, or `Inf` to record until the plot window is closed).
   - `cfg.LivePlot`: `true` enables live acceleration and 30 s temperature plots (required when `Duration = Inf`).
2. Run `recordRun` in MATLAB and fill out the two [label dialogs](#run-labels) (prefilled from the previous run). Cancelling exits before connecting to hardware.
3. The script connects to the meter and tach, streams all sensors, and appends the run to `../data/runs/` and `../data/run_log.csv`. Closing the live plot stops early and keeps what was captured.

The run aborts before saving if labels are invalid, the power meter fails its initial query, or an explicit `cfg.TachPort` fails to open (`"auto"` warns if no ESP32 is found). For unattended runs, set `cfg.AskRunLabels = false` and set `cfg.FanId`, `cfg.FailureMode`, `cfg.Severity`, and `cfg.RunNotes` directly in `recordRun.m`.

### `recordTrajectory.m`: guided run-to-threshold histories

Automates step-by-step imbalance histories (`fan01_T1`, `fan01_T2`, ...) at 1500 RPM for the degradation RUL model (`../ml_model/`). Run from MATLAB with `daq/` as the Current Folder:

```matlab
recordTrajectory("cal")    % once: single wheel weight gives M_fail (mass reaching 4.5 mm/s)
recordTrajectory("T1")     % record/resume history fan01_T1 until AccelB 1x >= 4.5 mm/s
recordTrajectory("T2")     % ... through "T5" (T1-T3 complete; T4-T5 remaining)
recordTrajectory           % print calibration and progress of all histories
```

Workflow per step:

1. Prints the planned total mass (`5 %` of `M_fail` at step 1, then each step adds the history's configured ratio times the previous added step) and asks for the weighed mass mounted at the fan's target blade and radius (values > 3× away from plan require confirmation).
2. Waits 60 s for power/speed settling while displaying live tach RPM (Cancel records immediately), requiring 1490–1520 RPM.
3. Records 60 s through `lib/acquireRun.m` with automatic labels (`fan01_T<n>`, `healthy` severity 0 at step 0, `imbalance` severity 1 thereafter, structured `notes` like `step=3; added_g=0.42; total_g=1.85; radius_mm=80; blade=1`).
4. Measures AccelB 1× via `lib/vibration1x.m` in mg and mm/s, updates a log-scale plot, and runs `ml_model/predict_trajectory_rul.py --brief` (if `.venv` and a trained `degradation_*.joblib` model exist; disable with `S.LiveRul = false`).

| Prompt / message | Action |
| --- | --- |
| `Below 4.5 mm/s: carry on with step n` | Stop fan cleanly and mount the next mass |
| `This history is complete` | First reading >= 4.5 mm/s; remove all weights before the next history |
| `STOP THE FAN NOW` | AccelB 1× > 200 mg safety limit |
| `Step 0 reads ... above 15 mg` | Leftover weight or moved hardware; inspect impeller and press Enter to re-record step 0 |
| `cannot be used by the model` | Missing tach, mean RPM > 50 RPM from 1500, short run, or log mismatch — automatically marked `discarded` and retried |
| Mass prompt `r` | Mark previous step `discarded` and re-record reusing prior mass |
| Mass prompt `q` | Stop cleanly; re-run `recordTrajectory("T<n>")` later to resume |

Advanced options: `recordTrajectory("T1", "MFail", 3.4, "RadiusMm", 80)`, `recordTrajectory("T6", "Ratio", 1.4)`. Settings at the top of `recordTrajectory.m` (`S.Sensor`, threshold, onset, analysis windows) must match `[degradation]` and `[windows]` in `ml_model/config.toml`.

`../data/trajectory_log.csv` columns: `recorded_at`, `run_id`, `fan_id`, `step`, `ratio`, `m_fail_g`, `planned_total_g`, `added_g`, `total_g`, `radius_mm`, `blade`, `sensor`, `rpm`, `accel_1x_mg`, `accel_1x_mm_s`, `spread_pct`, `result` (`calibration`, `ok`, `threshold`, `safety_stop`, `discarded`).

Rehearsal without hardware: `addpath tests`, then `rehearseTrajectory` (or `rehearseTrajectory("C:\temp\rehearsal", "Interactive", true)`).

### `recordSpeedSweep.m`: the fan at every speed

Records healthy, single-mass, and verification sweeps across fan speeds so `ml_model/predict_snapshot_rul.py` (and `checkFanRul.m`) can translate readings at other speeds to their 1500 RPM equivalent (`ml_model/check_speed_calibration.py`). Run healthy and mass passes in the **same physical setup** without moving the loose-standing fan:

```matlab
recordSpeedSweep("healthy")    % pass 1: bare impeller
recordSpeedSweep("mass")       % pass 2: one known imbalance mass
recordSpeedSweep("check")      % pass 3 (optional): second known mass at 6 check speeds
recordSpeedSweep               % print sweep status and plot 1x vs. RPM
```

- **Default speeds:** 400 to 2000 RPM in 50 RPM steps, skipping 600, 1200, and 1800 RPM (multiples of 120 RPM coincide with the 2 Hz interference line series). Check pass targets `[500 800 1000 1300 1700 2000]`.
- **Procedure:** Turn the manual speed knob until tach holds within 20 RPM for 30 s (3 min warm-up on the first speed of a session), then it records 60 s via `acquireRun.m`. At the 3 min wait prompt: Enter = keep waiting, `s` = skip speed, `q` = quit. Re-running resumes unrecorded speeds (`"Speeds", [400 450]` retries skipped points).
- **Safety:** Confirms before proceeding above `100 mg` AccelB 1× and stops the pass above `200 mg` (`"MassG"` sets a smaller mass for higher speeds in another pass). Closing the live plot stops recording immediately.
- **Labels & options:** Logged as `fan01` (`healthy` severity 0, or `imbalance` severity 1 with `sweep=mass`/`check`, `rpm_set=...`). Never pass a `"FanId"` containing `_T` (reserved for degradation histories). Options: `"Speeds"`, `"MassG"`, `"Blade"`, `"RadiusMm"`, `"FanId"`.

`../data/speed_sweep_log.csv` columns: `recorded_at`, `run_id`, `pass`, `rpm_set`, `rpm`, `added_g`, `total_g`, `radius_mm`, `blade`, `sensor`, `accel_1x_mg`, `accel_1x_mm_s`, `spread_pct`, `result` (`ok`, `safety_stop`, `discarded`, `skipped`).

Rehearsal without hardware: `addpath tests`, then `rehearseSpeedSweep`.

### `recordThermal.m`: heated and healthy runs for the fault classifier

Guides alternating healthy and heated runs in mixed order within one session while waiting for `TC_B` above `TC_C` to stabilize:

```matlab
recordThermal              % start a new session or resume the last unfinished one
recordThermal("new")       % start a fresh session
recordThermal("status")    % summarize recorded sessions and plot temperature rises
```

- **Setup:** Mount `TC_B` on the fan facing the heater path and `TC_C` in unheated ambient air (`daq_config.m` -> `TC(i).Location`), fan at 1500 RPM with bare impeller.
- **Default plan (`S.Plan = [0 1 0 3 0 3 0 1 0]`):** Alternates healthy runs (`heater=off`) with heater runs at 18 in (target severity 1) and 12 in (target severity 3). Keep the heat gun on one constant setting throughout the session.
- **Stabilization waits:**
  - First run (healthy): >= 5 min and temperature steady (`< 0.5 °C/min` over 3 min).
  - Heated runs: `TC_B - TC_C` at least `+2 °C` above the session healthy baseline and steady.
  - Cooling runs: `TC_B - TC_C` back within `1 °C` of the healthy baseline and steady.
  - All steps require 30 s within 1480–1520 RPM, then record 120 s.
- **Controls & safety:** After 45 min (or closing the monitor), Enter keeps waiting, `r` records immediately (`settled=0`), `s` skips, `q` quits. Above `47 °C` (`S.MaxTempC`, accounting for cold-junction uncertainty below the 50 °C fan rating), the script beeps and blocks recording until cooled.
- **Post-session severity check:** Verify actual `rise_c` in `../data/thermal_log.csv` against severity bands (**1** = +2 to +10 °C, **2** = +10 to +20 °C, **3** = >= +20 °C) and update any mismatched runs in `run_log.csv` via `labelRun` and in `thermal_log.csv`.

Options: `"Plan"`, `"Heater"`, `"HeaterIn"`, `"MaxTempC"`, `"FanId"`.

`../data/thermal_log.csv` columns: `recorded_at`, `session`, `plan`, `step`, `severity`, `run_id`, `heater_in`, `heater`, `fan_tc`, `fan_tc_location`, `rpm`, `wait_min`, `settled`, `base_rise_c`, `rise_c`, `drift_c`, `fan_c`, `ambient_c`, `accel_1x_mm_s`, `result`.

Rehearsal without hardware: `addpath tests`, then `rehearseThermal`.

### `checkFanRul.m`: the fan's RUL from one recording

Records 60 s outside `data/` (into `../RUL_test/` next to the repository root, refusing any path inside the repo) with no prompts, computes AccelB 1× via `lib/vibration1x.m`, and calls `ml_model/predict_snapshot_rul.py` via the root `.venv`:

```matlab
checkFanRul                    % run one 60 s check and print report
checkFanRul("Repeat", Inf)     % repeat continuously until plot closed or Ctrl+C
```

Example report:

```text
=== Fan check 2026-12-01 13:10  (TestRun_2026-12-01_131021, 60 s) ===
Speed         1502 RPM (tach)
Power         105.0 W
Temperature   max 0.6 C above ambient (TC_C 22.0 C)
Vibration     AccelB 1x 2.29 mm/s (52.0 mg)
              healthy about 0.4 mm/s, wear trend from 0.8, failure threshold 4.5
RUL           37 working days (conservative: 95% of the model's estimates are longer)
              median estimate 51 working days, from this one reading at the typical
              growth rate (0.35 +/- 0.07 per test step, from T1, T2, T3)
              ASSUMED scale: a typical fan wears from the onset to the threshold in 125 working days,
              so 1 test step = 26.4 working days ([report] in ml_model\config.toml)
              (tested on T1-T3, each held out: never longer than the true RUL; on average
              0.9 test steps = 24 working days early)
```

Warm the fan up before checking. Below 0.8 mm/s (1500 RPM equivalent), no RUL is printed; at >= 4.5 mm/s, RUL is 0; at speeds outside the active speed sweep, it reports out-of-range. Edit `[report]` (`wear_life_working_days`, `conservative_quantile`) or `[speed]` in `ml_model/config.toml` without retraining (see [`../ml_model/README.md`](../ml_model/README.md) and [`../docs/rul_and_ml_methodology.docx`](../docs/rul_and_ml_methodology.docx)).

Options: `"Repeat"`, `"Duration"` (>= 20 s), `"LivePlot"`, `"Folder"` (must stay outside repo root), `"ConfigFcn"` (for `tests/fakes/`). Delete `../RUL_test/` whenever check recordings are no longer needed.

### `labelRun.m`: show or change a run's label

Updates `../data/run_log.csv` safely without Excel formatting corruption (original `_info.txt` retains what was entered at capture time):

```matlab
labelRun                                       % display the last 10 rows of ../data/run_log.csv
labelRun("TestRun_2026-11-20_101500")          % inspect one run
labelRun("TestRun_2026-11-20_101500", "imbalance", 2)
labelRun("TestRun_2026-11-20_101500", ["imbalance" "thermal"], 2, "mass came loose at 30 min")
```

### `calibrateAccelerometers.m`: recalibrate the accelerometers

Run whenever a sensor is remounted, rewired, or its supply changes:

1. Turn the fan **off** with sensors in test orientation (`AccelB` aligned with gravity; `AccelA` and `AccelC` horizontal).
2. Run `calibrateAccelerometers` in MATLAB: it records 10 s at rest and prints rest voltage, RMS noise, current reading, and old/new `ZeroG = V_rest - ExpectedG * Sensitivity`.
3. Confirm (`y`) to update `ZeroG` and `CalibrationDate` in `daq_config.m` and append a row to `../data/calibration/accel_calibration_log.csv`.

Refuses writes if rest voltage falls outside `2.0–3.0 V` and warns if noise > `0.15 g`, drift > `0.02 g`, or offset shift > `0.5 g`. `cfg.Apply` at the top supports `"ask"` (default), `true`, or `false`.

### `analysis/check_recording.py`: check a recording

Run from the repository root using `.venv`:

```sh
.venv\Scripts\python daq/analysis/check_recording.py                                  # newest run in data/runs (or data/baselines)
.venv\Scripts\python daq/analysis/check_recording.py data/runs/TestRun_<date>         # inspect one run (stem, file, or directory)
.venv\Scripts\python daq/analysis/check_recording.py <run> --baseline <other_run>     # compare side-by-side against fan-off baseline
```

Reports: run metadata, fan-on status (> 5 W), RPM, sample gaps, meter errors/settling; accelerometer noise RMS, burst share, full-band & > 500 Hz kurtosis, crest factor, 1 kHz noise floor, 60/180 Hz mains and 134.9/210.9 Hz supply tones, and strongest spectral peaks classified by shaft-speed harmonics / electrical pickup; thermocouple mean, rise above ambient (`TC_C`), reading noise, outliers, and NaNs; and fan-off PASS/CHECK criteria (see `LIMITS` in [`analysis/check_recording.py`](analysis/check_recording.py)). Run after every wiring change.

### `tools/adxl1002/`: accelerometer-only tools

| File | Use |
| --- | --- |
| `run_adxl1002.m` | Streams the 3 accelerometers only (using `daq_config.m` channels/calibration) at direct `cfg.Rate` (8 kHz, **no anti-alias filter** — use 25–100 kS/s for spectral work) to `../data/runs/adxl1002_<date>.csv` + `_info.txt` |
| `acquireADXL1002.m` | Reusable streaming function called by `run_adxl1002.m` |
| `calibrateADXL1002.m` | Two-point (+1 g / 0 g / optional -1 g) linear fit returning `ZeroG` and `Sensitivity`: e.g. `calibrateADXL1002('plus1g.csv', {'zero_g.csv'}, {'minus1g.csv'}, 'AccelB_V')` |
| `listDaqChannels.m` | Lists every connected NI device, analog input channels, ranges, and rate limits |

### `power_meter/chroma_66202.py`: driver and standalone meter logger

Imported by `lib/acquireRun.m` and `liveSensorMonitor.m` through MATLAB `pyenv`, or invoked standalone from the CLI:

```sh
python daq/power_meter/chroma_66202.py --list
python daq/power_meter/chroma_66202.py
python daq/power_meter/chroma_66202.py --gpib-address 7 --interval 0.5 --duration 60 --items V,I,W,PF
python daq/power_meter/chroma_66202.py --measure --count 100
```

| Option | Default | Meaning |
| --- | --- | --- |
| `--resource` / `--gpib-address` | auto-detect | Explicit VISA resource (e.g. `GPIB0::7::INSTR`) or GPIB primary address |
| `--items` | `V,I,W,PF,FREQ` | Comma-separated SCPI items (max 10 per query) |
| `--interval` | `0.5` | Seconds between queries |
| `--duration` / `--count` | until Ctrl+C | Stop limit in seconds or samples |
| `--measure` | off (`FETC`) | Trigger fresh `MEAS?` per sample instead of `FETC?` |
| `--output` | `data/power_log_<date>_<time>.csv` | Output path (relative paths save into `daq/power_meter/data/`) |
| `--timeout` | `5` | VISA query timeout (s) |
| `--visa-library` | auto-detect | Custom VISA shared library path |

Available items: `V`, `VPK+`, `VPK-`, `VDC`, `THDV`, `I`, `IPK+`, `IPK-`, `IDC`, `IS`, `CFI`, `THDI`, `W`, `PF`, `VA`, `VAR`, `WDC`, `ENEG`, `FREQ`.

Note: `CURRENT_SCALE_DIVISOR = 10` divides `I`, `W`, `VA`, `VAR` by 10 to compensate for the bench 10× reading offset (see [`../docs/architecture_and_hardware.docx`](../docs/architecture_and_hardware.docx)); set `CURRENT_SCALE_DIVISOR = 1` if hardware scaling changes.

### `tests/`: rehearsals and hardware fakes

Exercises guided acquisition scripts end-to-end without physical hardware by temporarily shadowing DAQ, serial, and power meter APIs via `tests/fakes/`:

| Script | Coverage |
| --- | --- |
| `tests/rehearseTrajectory.m` | Calibration + simulated `T1` (~8 min, 20 s runs by default; supports `"Interactive", true`), validates `run_log.csv` and `trajectory_log.csv` |
| `tests/rehearseSpeedSweep.m` | Simulated healthy, mass, and check sweeps (~8 min, 13 runs, skips, off-speed retries, 100 mg warn, 200 mg stop) |
| `tests/rehearseThermal.m` | Simulated heated/healthy session (~10 min, 7 runs, off-speed retry, `MaxTempC` cutoff block) |

Run from `daq/` via `addpath tests`, then execute the rehearsal function name (each creates temporary output outside the rig dataset and removes `tests/fakes` from path afterward).

## Run labels

Every `recordRun.m` run stores validated labels in `_info.txt` and `../data/run_log.csv`:

| Label | Example | Notes |
| --- | --- | --- |
| `FailureMode` | `healthy`, `imbalance`, `imbalance;thermal` | Multi-select from `cfg.FailureModes` in `daq_config.m` |
| `Severity` | `2` | Integer `0` none, `1` mild, `2` moderate, `3` severe |
| `FanId` | `fan01` | Physical fan (or trajectory `fan01_T1`) identifier |
| `Notes` | `2 g added to blade 3` | Single-line description or `key=value;` metadata |

| Failure mode | Meaning |
| --- | --- |
| `healthy` | Nominal fan, no fault |
| `baseline_fan_off` | Fan unpowered noise reference |
| `thermal` | Overheating / raised intake temperature |
| `imbalance` | Added rotor mass / unbalance |
| `airflow_restriction` | Blocked or throttled inlet/outlet |
| `bearing` | Bearing wear or damage |
| `blade_damage` | Impeller damage or rub |
| `looseness` | Loose mount or fasteners |
| `electrical` | Supply fault |
| `unknown` | Anomalous behavior of unknown cause |
| `discarded` | Invalid / redone run excluded by ML training |

Always update labels later with `labelRun` rather than editing `run_log.csv` in Excel (which alters timestamp formats).

## Settings: `daq_config.m`

Single source of truth read by all MATLAB recording, calibration, and live-view scripts:

| Setting | Current value | Purpose |
| --- | --- | --- |
| `AccelRate` | `8000` | Saved accelerometer rate (Hz/channel) |
| `AccelOversample` | `10` | Hardware capture rate multiplier (`80 kS/s` -> Kaiser-sinc FIR down to `8 kS/s`; `1` disables filter) |
| `TCRate` | `8` | Thermocouple sample rate (Hz/channel) |
| `ChunkSeconds` | `0.5` | Read/write block interval and meter/display update period |
| `CalibrationDate` | `2026-12-03` | Updated automatically by `calibrateAccelerometers.m` |
| `AccelSupplyV` | `4.86` | Measured accelerometer supply voltage for nominal sensitivity scaling |
| `Accel` | 3 structs | `Name`, `Device`, `Channel`, `Range`, `ExpectedG`, `ZeroG`, `Sensitivity` |
| `TC` | 3 structs | `Name`, `Device`, `Channel`, `Range`, `Location` (`TC_A` & `TC_B` mounting locations) |
| `CjcTempC` | `22` | Assumed Type-T cold-junction temperature (°C) |
| `AmbientTC` | `"TC_C"` | Reference ambient channel for relative temperature rises |
| `TachPort` / `TachBaud` | `"auto"` / `115200` | Serial discovery (`""` disables tach; explicit `"COM3"` errors if absent) |
| `MeterDriverFolder` | `power_meter/` | Folder containing `chroma_66202.py` |
| `MeterResource` | `''` | Empty auto-detects GPIB `662xx` meter |
| `MeterItems` / `MeterTimeoutMs` | V,I,W,PF,FREQ / `5000` | Queried power metrics and VISA timeout |
| `FailureModes` / `SeverityLevels` | 11 / 4 | Allowed labels validated by `lib/checkRunLabels.m` |
| `DataFolder` / `RunLog` | `../data/`, `../data/run_log.csv` | Sibling dataset root and master run log |

## Output files

Written to `../data/runs/` (`../RUL_test/runs/` for `checkFanRul.m`) with prefix `TestRun_<yyyy-MM-dd_HHmmss>_<type>`:

| Suffix | Columns / Contents |
| --- | --- |
| `_accel.csv` | `Time_s`, calibrated `Accel*_g`, filtered `Accel*_V` (time aligned to PXIe-6124 sample index) |
| `_tc.csv` | `Time_s` (aligned to accel start via PC clock offset), `TC_*_degC`, `TC_*_V` |
| `_power.csv` | `timestamp`, `elapsed_s`, meter items (`V`, `I`, `W`, `PF`, `FREQ`), `status` |
| `_rpm.csv` | `elapsed_s`, `RPM` (written only when tach is connected) |
| `_info.txt` | Labels, rates, FIR decimation settings, calibration metadata, TC locations, meter parameters |

`../data/run_log.csv` appends one row per run (`run_id`, `start_time`, `fan_id`, `failure_mode`, `severity`, `notes`, `duration_s`, `fan_on`, `mean_W`, `mean_RPM`, `ambient_C`, `max_rise_C`, `calibration_date`, `tach`, `label_updated`).

## Code reference

| Module / Function | Role |
| --- | --- |
| `recordRun.m` / `lib/acquireRun.m` | Configures/validates labels, opens meter & tach, manages dual-card DAQ sessions, executes stateful Kaiser-sinc decimator (`makeDecimator`/`decimateChunk`/`flushDecimator`) removing 25-sample group delay, Type-T ITS-90 conversion (`typeT_mV2degC`), skips slow meter reads if > 1 s backlog accrues, logs run |
| `liveSensorMonitor.m` | Shares connection/filter/meter helpers with `acquireRun.m` (**keep both synchronized on changes**); adds sliding FFT (`fftAmplitude`) and spike-preserving `minMaxBins` |
| `lib/openTach.m`, `readTach.m`, `closeTach.m` | ESP32 serial auto-discovery, 3–6 s startup flush, non-blocking integer parsing, clean port release |
| `lib/askRunLabels.m`, `checkRunLabels.m`, `runLog.m` | Prefilled label dialogs, schema validation, quoted CSV append/query/update with schema check |
| `lib/vibration1x.m` | Exact MATLAB equivalent of `ml_model/fanrul` 1× tach-locked amplitude in peak mg & RMS mm/s |
| `recordTrajectory.m`, `recordSpeedSweep.m`, `recordThermal.m`, `checkFanRul.m` | Self-contained guided workflows calling `lib/acquireRun.m`, `lib/vibration1x.m`, and `lib/runLog.m`; `recordTrajectory.m` and `checkFanRul.m` invoke `ml_model/predict_trajectory_rul.py` and `ml_model/predict_snapshot_rul.py` via root `.venv` |
| `calibrateAccelerometers.m`, `labelRun.m` | Safe `daq_config.m` offset writer (`ZeroG`) and safe `run_log.csv` relabeller |

## Architecture and experimental background

Explanations of why these design and parameter choices were made live in [`../docs/`](../docs/architecture_and_hardware.docx):

- **Hardware, DAQ rates, anti-aliasing, CJC/grounding, ESP32 PCNT, and Chroma ÷10 scaling:** [`docs/architecture_and_hardware.docx`](../docs/architecture_and_hardware.docx)
- **Data-collection rationale & how small blade masses (`0.03–0.043 g`) are detected:** [`docs/01_Data_Collection.docx`](../docs/01_Data_Collection.docx)
- **Degradation RUL (`T1`–`T5`), speed sweep `S(rpm)`, `predict_snapshot_rul.py` design, and feature choices:** [`docs/rul_and_ml_methodology.docx`](../docs/rul_and_ml_methodology.docx)
- **Grounding fixes, `T1`–`T3` validation, 2026-12-01/03 speed sweeps, and thermal sessions:** [`docs/02_Experimental_Results.docx`](../docs/02_Experimental_Results.docx)
- **Value to AWS and fleet deployment roadmap:** [`docs/03_Value_and_Fleet_Deployment.docx`](../docs/03_Value_and_Fleet_Deployment.docx)
- **Training and evaluating Python models on recorded runs:** [`ml_model/README.md`](../ml_model/README.md)

## Troubleshooting

| Message or symptom | Cause and fix |
| --- | --- |
| `"No serial ports found, so fan RPM will not be recorded"` | ESP32 unplugged, missing CP210x driver (Device Manager error 28), or a serial monitor holds the port |
| `"None of the serial ports ... sent RPM numbers"` | ESP32 is not flashed with `firmware/fan-rpm-display/`, or another device occupies the port |
| RPM stays `0` while fan spins | Tach signal wire not reaching ESP32 (timeout reports `0` after 1 s without pulses) |
| `"The power meter did not answer its first query"` | Meter off, GPIB cable loose, or Keysight IO Libraries missing |
| `"No Chroma 662xx meter found"` | As above, or set explicit `MeterResource` in `daq_config.m` |
| NI resource reserved error | Another MATLAB window or DAQ session holds the card — close it |
| `"Unknown failure mode"` | Pick from dialog list or add mode to `cfg.FailureModes` in `daq_config.m` |
| `"Run cancelled"` | Label dialog cancelled; nothing was recorded |
| `"... has different columns from this version of the scripts"` | `data/run_log.csv` schema altered (often by Excel); run's original labels remain in `_info.txt` |
| `"Could not write ... (is it open in Excel?)"` | Close `data/run_log.csv` or log CSV in Excel |
| `"Writing fell behind the acquisition"` | PC overloaded; set `LivePlot = false` or close background apps |
| `"N meter readings were skipped"` | Slow GPIB meter responses; DAQ sensor files remain complete |
| Accelerometer reads near `-63 g` | Open channel / 0 V input — inspect wiring and supply |
| Thermocouple reads `NaN` | Open or disconnected thermocouple |
| `calibrateAccelerometers.m` writes nothing | Resting voltage outside `2.0–3.0 V` — check wiring and sensor supply |
| `check_recording.py`: `"No module named numpy"` | Run via repo-root `.venv\Scripts\python daq/analysis/check_recording.py` |
| `checkFanRul`: `"RUL none: the fan ran at ... RPM, outside the speed sweep (...)"` | Run within active sweep bounds (1000–2000 RPM) or record a broader sweep. `"the model only knows 1500 +/- 50 RPM"` means `[paths] speed_sweep_log` in `ml_model/config.toml` is missing/unusable |
| `"RUL none: no .venv in the project"` or `"RUL model: skipped (no .venv ...)"` | Create `.venv` at the repository root (see [One-time setup](#one-time-setup)) |
| `"No degradation model in ... Train one first"` | Run `.venv\Scripts\python ml_model/train_models.py --task degradation` from repo root |

## Repository and sync notes

- `.gitignore` at the repository root excludes local-only artifacts: `.venv/`, `ml_model/output/`, `data/archive/`, `data/legacy/`, `daq/power_meter/data/`, and `RUL_test/`.
- `.gitattributes` keeps `data/**` byte-exact (`-text`) and marks run CSVs binary in diffs (`-diff`).
- Never overwrite the lab PC's `daq_config.m` blindly when syncing changes from GitHub: preserve site-specific `ZeroG` and `CalibrationDate` values updated by `calibrateAccelerometers.m`.
- GitHub rejects files over 100 MB (a 120 s run's `_accel.csv` is ~59 MB); commit new curated runs separately from code changes.

%% Combined acquisition: NI PXIe-1082 (6363 + 6124) and Chroma 66202 power meter
% Samples at the same time:
%   - 3 ADXL1002 accelerometers  PXIe-6124 (Slot 3), calibrated to g
%   - 3 Type T thermocouples     PXIe-6363 (Slot 2), converted to deg C
%   - Chroma 66202 V, I, W, PF, FREQ over GPIB, about every 0.5 s
%   - Fan RPM from the ESP32 tach display over USB, 5 times a second (if connected)
%
% Each run writes these files to the output folder, and adds a row with its labels to
% data\run_log.csv:
%   TestRun_<date>_accel.csv  every accelerometer sample (g and raw volts)
%   TestRun_<date>_tc.csv     every thermocouple sample (deg C and raw volts)
%   TestRun_<date>_power.csv  one row per meter reading
%   TestRun_<date>_rpm.csv    one row per RPM reading (only if the tach is connected)
%   TestRun_<date>_info.txt   labels, rates, channels and calibration used
% The accelerometers are sampled faster than they are saved (AccelRate x AccelOversample),
% then low-pass filtered and reduced to AccelRate, so vibration above half the saved
% rate is removed instead of appearing at a false lower frequency (aliasing).
% The two cards run as separate DAQ sessions, so each can have its own rate. Their
% clocks are not synchronized, and the thermocouple session starts a fraction of a
% second after the accelerometer session.
% All time columns count from the accelerometer trigger, so the files line up.
% Accelerometer Time_s is exact (sample number / rate). Thermocouple Time_s adds the
% PC-measured delay between the two triggers. elapsed_s is PC time since the
% trigger, taken just before each query.
%
% The meter is read through "power_meter\chroma_66202.py" using MATLAB's Python
% link, because this MATLAB does not have the Instrument Control Toolbox.
% Recordings are saved in data\runs.
% The recording itself is lib/acquireRun.m. recordTrajectory.m records through the same
% function, guiding you step by step through the run-to-threshold imbalance histories.

clear; clc;

%% ---- Settings ----
% Channels, calibration, sample rates and the meter are set in daq_config.m, which
% liveSensorMonitor.m, calibrateAccelerometers.m and tools/adxl1002/run_adxl1002.m also use.
% Raw volts are saved, so g can be recalculated later: g = (V - ZeroG) / Sensitivity.
% TC_B and TC_C can sit at the -0.105 V limit for the first ~2.5 ms of a run while the
% inputs settle, which can affect the first sample, so check the first row when analysing.
addpath(fullfile(fileparts(mfilename('fullpath')), 'lib'));
cfg = daq_config();
cfg.Duration     = 120;   % seconds (Inf = record until you close the plot window)
cfg.OutputFolder = fullfile(cfg.DataFolder, 'runs');
cfg.LivePlot     = true;

%% ---- Run labels ----
% Each run is listed in data/run_log.csv with these labels, which the model is trained
% from. Change a label afterwards with labelRun (see labelRun.m).
cfg.AskRunLabels = true;      % true = two dialogs at the start, filled in from the last run;
                              % false = use the values below as they are (unattended runs)
cfg.FanId        = "fan01";   % one ID per physical fan
cfg.FailureMode  = "healthy"; % one or more of cfg.FailureModes in daq_config.m,
                              % e.g. "imbalance" or ["imbalance" "thermal"]
cfg.Severity     = 0;         % 0 none, 1 mild, 2 moderate, 3 severe
cfg.RunNotes     = "";        % what was done, e.g. "2 g added to blade 3"

%% ---- Run ----
acquireRun(cfg);   % lib/acquireRun.m: the recording itself, shared with recordTrajectory.m

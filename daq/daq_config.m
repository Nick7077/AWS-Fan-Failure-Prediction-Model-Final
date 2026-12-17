function cfg = daq_config()
%DAQ_CONFIG Channels, calibration and sample rates shared by every script.
%   cfg = daq_config() is read by recordRun.m, liveSensorMonitor.m, calibrateAccelerometers.m and
%   tools/adxl1002/run_adxl1002.m. This is the only place these settings live: after
%   rewiring, recalibrating or changing a rate, change them here and every script
%   follows. Each recording's _info.txt lists the values that were used.
%
%   calibrateAccelerometers.m rewrites CalibrationDate, the rest voltages and the ZeroG values
%   below. Keep their layout so it can find them.

%% ---- Sampling (shared, so recordings and the live view use the same signal chain) ----
cfg.AccelRate       = 8000;  % accelerometers, saved samples/s per channel
cfg.AccelOversample = 10;    % the card samples at AccelRate x this (80 kS/s), then the data is
                             % low-pass filtered down to AccelRate. Flat up to 0.4 x AccelRate
                             % (3.2 kHz), removed above 0.5 x AccelRate (4 kHz). 1 = no filtering.
cfg.TCRate          = 8;     % thermocouples, samples/s per channel
cfg.ChunkSeconds    = 0.5;   % read block length; also sets the meter rate (0.5 s = 2 Hz)

%% ---- Accelerometers: ADXL1002 on PXIe-6124 (Slot 3), Differential only ----
% Single-position calibration with the fan off: AccelB along gravity (+1 g), AccelA and
% AccelC horizontal (0 g). ExpectedG is what each sensor reads in that position.
% Rest voltages at calibration: ai0 2.51662 V, ai1 2.51671 V, ai2 2.51727 V.
%   ZeroG = V_rest - ExpectedG * Sensitivity,   g = (V - ZeroG) / Sensitivity
% One position cannot measure sensitivity, so it is the datasheet 40 mV/g at 5 V scaled
% to the sensor supply: 40 mV/g x AccelSupplyV / 5 V. The 47 ohm + 470 uF supply filter
% lowers the supply to about 4.86 V (assumed; measure it at the sensors to confirm).
% Calibration history: data/calibration/accel_calibration_log.csv
cfg.CalibrationDate = "2026-12-03";
cfg.AccelSupplyV    = 4.86;
cfg.Accel = [
    struct('Name', 'AccelA', 'Device', 'PXI1Slot3', 'Channel', 'ai0', 'Range', [-5 5], ...
           'ExpectedG', 0, 'ZeroG', 2.51662, 'Sensitivity', 0.0389)
    struct('Name', 'AccelB', 'Device', 'PXI1Slot3', 'Channel', 'ai1', 'Range', [-5 5], ...
           'ExpectedG', 1, 'ZeroG', 2.47781, 'Sensitivity', 0.0389)
    struct('Name', 'AccelC', 'Device', 'PXI1Slot3', 'Channel', 'ai2', 'Range', [-5 5], ...
           'ExpectedG', 0, 'ZeroG', 2.51727, 'Sensitivity', 0.0389)
];

%% ---- Type T thermocouples: PXIe-6363 (Slot 2) ----
% The 6363 only supports "Voltage", so the raw thermocouple EMF is read on the
% +/-0.1 V range and converted to temperature in software.
% Wiring (differential): TC+ -> ai1/ai2/ai3, TC- -> ai9/ai10/ai11, and a 10k-100k bias
% resistor from each TC- to AI GND for ungrounded thermocouples.
% Location is saved with each run. Fill in where TC_A and TC_B are mounted.
cfg.TC = [
    struct('Name', 'TC_A', 'Device', 'PXI1Slot2', 'Channel', 'ai1', 'Range', [-0.1 0.1], ...
           'Location', 'not recorded yet')
    struct('Name', 'TC_B', 'Device', 'PXI1Slot2', 'Channel', 'ai2', 'Range', [-0.1 0.1], ...
           'Location', 'not recorded yet')
    struct('Name', 'TC_C', 'Device', 'PXI1Slot2', 'Channel', 'ai3', 'Range', [-0.1 0.1], ...
           'Location', 'ambient air')
];
cfg.CjcTempC = 22;   % temperature assumed for the cold junction (the 6363 has no CJC sensor)
% The ambient thermocouple. Every channel shares the same cold-junction error, so a rise
% above ambient (e.g. TC_A - TC_C) is free of it even though absolute values are not.
cfg.AmbientTC = "TC_C";

%% ---- Fan tach: ESP32 running firmware/fan-rpm-display, on USB ----
% It prints the smoothed RPM (1 pulse per revolution) as one whole number per line, 5
% times a second. Windows needs the Silicon Labs CP210x driver for its COM port to appear.
% Close any serial monitor first: only one program can have the port open.
cfg.TachPort = "auto";   % "auto" = find the ESP32 by its output, "" = no tach, or e.g. "COM5"
cfg.TachBaud = 115200;

%% ---- Chroma 66202 power meter (read through "power_meter\chroma_66202.py") ----
root = fileparts(mfilename('fullpath'));
cfg.MeterDriverFolder = fullfile(root, 'power_meter');
cfg.MeterResource  = '';   % '' = find the meter automatically, or e.g. 'GPIB0::7::INSTR'
cfg.MeterItems     = ["V", "I", "W", "PF", "FREQ"];
cfg.MeterTimeoutMs = 5000;

%% ---- Run labels ----
% Every recordRun.m run is labelled with one or more of these failure modes, a severity and
% a fan ID, and listed in data/run_log.csv. Add modes here as the test plan grows; keep
% the names short, lowercase and without spaces, as they become labels for training.
cfg.FailureModes = [
    "healthy",             "no fault introduced"
    "baseline_fan_off",    "fan off: noise reference"
    "thermal",             "overheating: raised ambient or blocked cooling"
    "imbalance",           "impeller imbalance, e.g. added mass"
    "airflow_restriction", "blocked or restricted inlet or outlet"
    "bearing",             "bearing wear, contamination or damage"
    "blade_damage",        "impeller blade damage or rubbing"
    "looseness",           "loose mounting or fasteners"
    "electrical",          "supply voltage or frequency fault"
    "unknown",             "something is wrong, cause not known"
    "discarded",           "not for training: a step redone or a run known to be wrong"
];
cfg.SeverityLevels = ["none", "mild", "moderate", "severe"];   % severity 0, 1, 2, 3

%% ---- Folders ----
cfg.DataFolder = fullfile(fileparts(root), 'data');   % runs/, baselines/, calibration/, legacy/
cfg.RunLog = fullfile(cfg.DataFolder, 'run_log.csv');   % one row per run, with its labels
end

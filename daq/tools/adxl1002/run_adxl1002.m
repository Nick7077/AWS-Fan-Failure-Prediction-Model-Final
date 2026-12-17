%% ADXL1002 acquisition: NI PXIe-1082 with PXIe-6363 (Slot 2) and PXIe-6124 (Slot 3)
% Records only the accelerometers, sampled directly at cfg.Rate. Unlike recordRun.m there
% is no low-pass (anti-alias) filter here, so vibration above cfg.Rate / 2 folds back to
% false lower frequencies: use 25-100 kS/s if you look at spectra, or record with recordRun.m.
% To see every available device, pin and input range: listDaqChannels
%
% Channels and calibration come from daq_config.m in the main folder, shared with
% recordRun.m, so this tool always uses the current calibration.

clear cfg;
root = fileparts(fileparts(fileparts(mfilename('fullpath'))));   % main folder
addpath(root);   % for daq_config.m
shared = daq_config();

%% ---- Sampling ----
cfg.Rate     = 8000;    % samples/s per channel
                        %   ADXL1002 bandwidth is ~11 kHz (resonance ~21 kHz).
                        %   6363: up to 2 MS/s with 1 channel, 1 MS/s total across channels
                        %   6124: up to 4 MS/s per channel (simultaneous sampling)
cfg.Duration = 10;      % seconds (Inf = record until you close the plot window)

%% ---- Channels (from daq_config.m) ----
% acquireADXL1002 uses ZeroG and Sensitivity when they are set, otherwise Vdd/2 and
% 40 mV/g x Vdd / 5 V. The 6124 takes Differential inputs only.
cfg.Channels = shared.Accel;
[cfg.Channels.TerminalConfig] = deal('Differential');
[cfg.Channels.Vdd] = deal(shared.AccelSupplyV);

%% ---- Output ----
cfg.OutputFolder = fullfile(shared.DataFolder, 'runs');
cfg.OutputFile   = '';      % '' = auto name adxl1002_yyyyMMdd_HHmmss.csv
cfg.SaveVoltage  = true;    % also save the raw voltage columns
cfg.LivePlot     = true;

%% ---- Run ----
[csvFile, rate] = acquireADXL1002(cfg);

%% ---- Quick look at the saved file ----
T = readtable(csvFile);
figure; plot(T.Time_s, T{:, 2:1+numel(cfg.Channels)});
xlabel('Time (s)'); ylabel('Acceleration (g)'); grid on;
legend({cfg.Channels.Name}, 'Interpreter', 'none');
title(sprintf('%s  (%g S/s)', csvFile, rate), 'Interpreter', 'none');

%% ---- Two-point calibration (run this section by itself with Ctrl+Enter) ----
% calibrateAccelerometers.m in the main folder only updates ZeroG. To measure sensitivity too:
% 1. Record ~10 s with the sensing axis along gravity (+1 g), ~10 s horizontal (0 g),
%    and ideally ~10 s pointing the opposite way (-1 g), which is more accurate.
% 2. Put the file names below, name the voltage column, and run this section.
% 3. Copy the printed ZeroG and Sensitivity values into daq_config.m.
% [zeroG, sens] = calibrateADXL1002( ...
%     fullfile(shared.DataFolder, 'runs', 'adxl1002_<+1g run>.csv'), ...  % +1 g
%     {fullfile(shared.DataFolder, 'runs', 'adxl1002_<0g run>.csv')}, ... % 0 g (one or more)
%     {}, 'AccelB_V');                                                     % -1 g (optional), column

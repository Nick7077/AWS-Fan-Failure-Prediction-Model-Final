%% Recalibrate the three ADXL1002 accelerometers at rest
% Run this with the fan OFF and the sensors mounted as they are for a test:
%   AccelB sensing axis along gravity (+1 g), AccelA and AccelC horizontal (0 g).
%
% It records a few seconds at rest, takes the median voltage of each sensor and
% works out the new zero-g voltage:
%   ZeroG = V_rest - ExpectedG * Sensitivity
% The channels, ExpectedG (how each sensor is mounted) and Sensitivity come from
% daq_config.m. One position cannot measure sensitivity, so it is not changed.
%
% It then shows the old and new values and asks before writing the new ZeroG values,
% rest voltages and CalibrationDate into daq_config.m, the one file every script reads.
% Each calibration that is applied is also added to
% data\calibration\accel_calibration_log.csv.

clear; clc;

%% ---- Settings ----
cfg.Rate     = 8000;   % samples/s per channel
cfg.Duration = 10;     % seconds recorded at rest
cfg.Apply    = "ask";  % "ask" = show the results, then ask; true = write without asking;
                       % false = only show the results

% Checks on the recording
cfg.RestVoltsOK = [2.0 3.0]; % a connected sensor rests near 2.5 V; outside this nothing is written
cfg.MaxNoiseG   = 0.15;      % warn above this standard deviation (fan running or being bumped?)
                             % Sampled directly at 8 kHz with no anti-alias filter, these sensors
                             % showed 0.017-0.060 g at rest on 2026-11-17.
cfg.MaxDriftG   = 0.02;      % warn if the first and second half differ by more than this
cfg.MaxChangeG  = 0.5;       % warn if the calibration moves by more than this (sensor turned?)

%% ---- Channels, and the file that holds the calibration ----
shared = daq_config();
cfg.Accel = shared.Accel;    % includes ExpectedG, ZeroG and Sensitivity
cfg.ConfigFile = fullfile(fileparts(mfilename('fullpath')), "daq_config.m");
cfg.LogFile = fullfile(shared.DataFolder, "calibration", "accel_calibration_log.csv");

%% ---- Run ----
calibrate(cfg);

% ==========================================
% CALIBRATION
% ==========================================
function calibrate(cfg)
    names = string({cfg.Accel.Name});
    sens = [cfg.Accel.Sensitivity];
    expected = [cfg.Accel.ExpectedG];
    nA = numel(cfg.Accel);

    fprintf('Recording %g s at rest. Keep the fan off and do not touch the rig.\n', cfg.Duration);
    v = recordAtRest(cfg);

    half = floor(size(v, 1) / 2);
    vRest = median(v, 1);
    noiseG = std(v, 0, 1) ./ sens;
    driftG = (median(v(half+1:end, :), 1) - median(v(1:half, :), 1)) ./ sens;
    newZero = vRest - expected .* sens;

    oldZero = [cfg.Accel.ZeroG];               % the calibration in use now
    oldReadingG = (vRest - oldZero) ./ sens;   % what the scripts read now
    changeG = oldReadingG - expected;

    fprintf('\n%-8s %-5s %10s %10s %11s %12s %11s %11s\n', 'Sensor', 'Chan', 'Rest (V)', ...
        'Noise (g)', 'Should be', 'Reads now', 'Old ZeroG', 'New ZeroG');
    for k = 1:nA
        fprintf('%-8s %-5s %10.5f %10.4f %+9.0f g %+10.3f g %11.5f %11.5f\n', names(k), ...
            cfg.Accel(k).Channel, vRest(k), noiseG(k), expected(k), oldReadingG(k), ...
            oldZero(k), newZero(k));
    end
    fprintf('\n');

    % ---------------- Checks ----------------
    blocked = false;
    for k = 1:nA
        if vRest(k) < cfg.RestVoltsOK(1) || vRest(k) > cfg.RestVoltsOK(2)
            fprintf(2, ['%s rests at %.3f V, outside %.1f-%.1f V. Check its wiring and ' ...
                'supply. Nothing will be written.\n'], names(k), vRest(k), cfg.RestVoltsOK);
            blocked = true;
            continue
        end
        if noiseG(k) > cfg.MaxNoiseG
            fprintf(2, '%s is noisy (%.3f g). Is the fan off and the rig still?\n', ...
                names(k), noiseG(k));
        end
        if abs(driftG(k)) > cfg.MaxDriftG
            fprintf(2, '%s drifted %+.3f g during the recording.\n', names(k), driftG(k));
        end
        if abs(changeG(k)) > cfg.MaxChangeG
            fprintf(2, ['%s would move by %+.2f g. Check that it is mounted to read %+g g ' ...
                'before accepting.\n'], names(k), -changeG(k), expected(k));
        end
    end
    if blocked, return; end

    % ---------------- Apply ----------------
    if isequal(cfg.Apply, "ask")
        reply = input('Write the new ZeroG values into daq_config.m? y/n [n]: ', 's');
        apply = strcmpi(strtrim(reply), 'y');
    else
        apply = isequal(cfg.Apply, true);
    end
    if ~apply
        fprintf('Nothing was changed.\n');
        return
    end

    today = char(datetime('now', 'Format', 'yyyy-MM-dd'));
    if ~updateFile(cfg.ConfigFile, cfg.Accel, vRest, newZero, today)
        fprintf(2, 'daq_config.m was not changed, so nothing was logged.\n');
        return
    end
    appendLog(cfg.LogFile, names, vRest, noiseG, oldZero, newZero);
    fprintf('Logged to %s\n', cfg.LogFile);
end

function v = recordAtRest(cfg)
    d = daq('ni');
    d.Rate = cfg.Rate;
    for k = 1:numel(cfg.Accel)
        c = cfg.Accel(k);
        ch = addinput(d, c.Device, c.Channel, 'Voltage');
        ch.Name = c.Name;
        ch.TerminalConfig = 'Differential';
        ch.Range = c.Range;
    end
    v = read(d, seconds(cfg.Duration), 'OutputFormat', 'Matrix');   % volts, n x nA
end

% ==========================================
% WRITING THE NEW VALUES
% ==========================================
function p = zeroGPattern(c)
    % The ZeroG number in a channel row of daq_config.m, e.g.
    %   'Device', 'PXI1Slot3', 'Channel', 'ai0', ..., 'ZeroG', 2.52131
    p = ['''' c.Device ''',\s*''Channel'',\s*''' c.Channel '''.{0,200}?''ZeroG'',\s*([-+\d.eE]+)'];
end

function ok = updateFile(file, accel, vRest, newZero, today)
    % Replace every sensor's ZeroG, its rest voltage in the comment ("ai0 2.52131 V")
    % and CalibrationDate. The file is only written if each value is found exactly
    % once, so it is never half updated.
    ok = false;
    if ~isfile(file)
        warning('Not found, so not updated: %s', file);
        return
    end
    txt = fileread(file, 'Encoding', 'UTF-8');
    edits = {};
    for k = 1:numel(accel)
        c = accel(k);
        edits(end+1, :) = {zeroGPattern(c), sprintf('%.5f', newZero(k)), c.Name + " ZeroG"}; %#ok<AGROW>
        edits(end+1, :) = {[c.Channel ' (\d\.\d{3,}) V'], sprintf('%.5f', vRest(k)), ...
                           c.Name + " rest voltage"}; %#ok<AGROW>
    end
    edits(end+1, :) = {'CalibrationDate\s*=\s*"(\d{4}-\d{2}-\d{2})"', today, "CalibrationDate"};
    for e = 1:size(edits, 1)
        [txt, n] = replaceToken(txt, edits{e, 1}, edits{e, 2});
        if n ~= 1
            warning('Found %d matches for %s in %s, so the file was not updated.', ...
                n, edits{e, 3}, file);
            return
        end
    end

    fid = fopen(file, 'w', 'n', 'UTF-8');
    if fid < 0
        warning('Could not write %s (open in another program?).', file);
        return
    end
    fwrite(fid, txt, 'char');
    fclose(fid);
    clear daq_config   % make sure the next call reads the new values
    fprintf('Updated %s\n', file);
    ok = true;
end

function [txt, n] = replaceToken(txt, pattern, value)
    % Replace the bracketed part of the pattern with value, if it matches exactly once.
    ext = regexp(txt, pattern, 'tokenExtents');
    n = numel(ext);
    if n ~= 1, return; end
    e = ext{1}(1, :);
    txt = [txt(1:e(1)-1), value, txt(e(2)+1:end)];
end

function appendLog(logFile, names, vRest, noiseG, oldZero, newZero)
    folder = fileparts(logFile);
    if ~isfolder(folder), mkdir(folder); end
    isNew = ~isfile(logFile);
    fid = fopen(logFile, 'a');
    if fid < 0
        warning('Could not write the log %s', logFile);
        return
    end
    c = onCleanup(@() fclose(fid));
    if isNew
        fprintf(fid, '%s\n', strjoin(["timestamp", names + "_rest_V", names + "_noise_g", ...
            names + "_old_ZeroG_V", names + "_new_ZeroG_V"], ','));
    end
    fprintf(fid, '%s%s\n', string(datetime('now', 'Format', 'yyyy-MM-dd''T''HH:mm:ss')), ...
        sprintf(',%.6g', [vRest, noiseG, oldZero, newZero]));
end

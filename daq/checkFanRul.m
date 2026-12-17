function checkFanRul(opts)
%CHECKFANRUL Check the fan as it is running now: record 60 s and print its remaining useful life.
%   checkFanRul                  one check, no questions: records 60 s from every sensor, measures
%                                the AccelB 1x vibration the way the RUL model does, and prints the
%                                speed, power, temperatures, vibration and the RUL estimate
%   checkFanRul("Repeat", Inf)   keep checking (a report about every 75 s) until you close the plot
%                                window during a recording or press Ctrl+C
%
%   The RUL comes from this one recording: the current vibration level placed on a line with the
%   typical growth rate of the training histories (ml_model\predict_snapshot_rul.py, DegradationModel.snapshot_rul).
%   It needs no history, but it is rougher than following a fan step by step with recordTrajectory
%   (on T1-T3: 0.70 vs 0.58 steps mean error) and cannot tell an unusually fast or slow fan from
%   one reading.
%
%   The RUL is printed in whole working days, on the safe side: the conservative 5 % quantile of
%   the model's estimates, rounded down, with the median beside it. The model counts in test steps
%   (one mass increment of the test plan); the working days rest on an ASSUMED wear life of 125
%   working days from the onset to the threshold (1 step = 26.4 working days). Both are set in
%   [report] in ml_model\config.toml (wear_life_working_days = 0 prints test steps instead).
%
%   Run the fan warmed up a few minutes, at 1500 RPM (the speed the model knows) or at another speed of
%   the speed sweep (recordSpeedSweep.m; 1000-2000 RPM since 2026-12-03): ml_model\predict_snapshot_rul.py converts
%   the reading to its 1500 RPM level first, and says where the failure threshold applies ([speed] in
%   ml_model\config.toml: at 1500 RPM, the imbalance the model was tested on; python "ml_model\check_speed_calibration.py"
%   prints the correction). A "Worst speed" line adds the RUL if the fan were run at the sweep's most
%   sensitive speed from now on. Outside the sweep there is no RUL. Whatever is on the blades is
%   measured as it is.
%
%   The recordings go to RUL_test, a folder next to this project folder (on the Desktop), with its
%   own run_log.csv (fan ID "check"), so they never become training data: train_models.py reads only
%   data\run_log.csv. Delete RUL_test when you no longer need them. The model used is the newest
%   ml_model\output\models\degradation_*.joblib, run with the project's .venv.
%
%   Options, as name-value pairs:
%     "Repeat", n      checks in a row (default 1; Inf = until stopped)
%     "Duration", s    seconds recorded per check (default 60, at least 20)
%     "LivePlot", tf   the live plot while recording (default true)
%     "Folder", f      another folder for the recordings (it may not be inside this project)
%     "ConfigFcn", fn  changes daq_config's settings (for tests with tests\fakes, without the rig)

arguments
    opts.Repeat (1,1) double {mustBePositive} = 1
    opts.Duration (1,1) double = 60
    opts.LivePlot (1,1) logical = true
    opts.Folder (1,1) string = ""
    opts.ConfigFcn = []
end

% These must match recordTrajectory.m and [windows] / [degradation] in ml_model\config.toml:
S.Sensor   = "AccelB";
S.SpeedRpm = 1500;                % only used to find the 1x when the tach is missing
S.Windows  = struct('LengthS', 5, 'StepS', 2.5, 'SkipStartS', 10, 'SkipEndS', 0.5);
S.SafetyMg = 200;                 % above this, stop the fan at once (as recordTrajectory)

root = fileparts(mfilename('fullpath'));
addpath(fullfile(root, 'lib'));
if ~(opts.Duration >= 20 && isfinite(opts.Duration))
    error('checkFanRul:usage', ['Duration must be at least 20 s: the first %g s are skipped and the ' ...
        '1x is measured in %g s windows.'], S.Windows.SkipStartS, S.Windows.LengthS);
end

repoRoot = fileparts(root);
testDir = opts.Folder;
if testDir == ""
    testDir = fullfile(fileparts(repoRoot), "RUL_test");
elseif ~startsWith(testDir, ["\\", "/"]) && isempty(regexp(testDir, '^[A-Za-z]:', 'once'))
    testDir = fullfile(pwd, testDir);   % a relative folder: from the current folder
end
testDir = char(testDir);
if isInside(testDir, repoRoot)
    error('checkFanRul:folder', ['The check recordings must be outside the project, so they can ' ...
        'never be mixed with the training data: %s is inside %s.'], testDir, repoRoot);
end

cfg = daq_config();
if ~isempty(opts.ConfigFcn), cfg = opts.ConfigFcn(cfg); end
cfg.DataFolder = testDir;
cfg.RunLog = fullfile(testDir, 'run_log.csv');
cfg.OutputFolder = fullfile(testDir, 'runs');
cfg.Duration = opts.Duration;
cfg.LivePlot = opts.LivePlot;
cfg.AskRunLabels = false;
cfg.FanId = "check";
cfg.FailureMode = "unknown";
cfg.Severity = 0;
cfg.RunNotes = "checkFanRul check (not training data)";

fprintf('\nFan check: %g s from every sensor, then the RUL estimate. Recordings go to %s.\n', ...
    opts.Duration, testDir);
if opts.Repeat > 1
    fprintf('Checking %s. To stop, close the plot window during a recording, or press Ctrl+C.\n', ...
        countText(opts.Repeat));
end

fig = gobjects(0);
k = 0;
while k < opts.Repeat
    k = k + 1;
    closeIfValid(fig);
    rec = acquireRun(cfg);
    fig = rec.Figure;
    if cfg.TachPort == "auto" && startsWith(rec.Tach, "COM")
        cfg.TachPort = rec.Tach;   % open the same port directly from now on
    end
    report(root, S, cfg, rec);
    if rec.DurationS < opts.Duration - 1
        if k < opts.Repeat, fprintf('\nThe recording was stopped early, so the checks end here.\n'); end
        break
    end
end
end

% ==========================================

function report(root, S, cfg, rec)
    % Measure one check recording and print its report.
    fprintf('\n=== Fan check %s  (%s, %.0f s) ===\n', string(datetime('now', 'Format', 'yyyy-MM-dd HH:mm')), ...
        rec.RunId, rec.DurationS);
    row = runLog("find", cfg.RunLog, rec.RunId);

    % Speed and power
    fprintf('Speed         %s\n', valueText(rec.MeanRPM, '%.0f RPM (tach)', 'not measured (no tach)'));
    fprintf('Power         %s\n', valueText(rec.MeanW, '%.1f W', 'not measured'));
    if ~isempty(row) && ~isnan(row.ambient_C)
        rise = round(row.max_rise_C, 1);
        rise(rise == 0) = 0;   % print 0.0, not -0.0
        fprintf('Temperature   max %.1f C above ambient (%s %.1f C)\n', rise, cfg.AmbientTC, row.ambient_C);
    end
    if rec.MeanRPM < 100 || (isnan(rec.MeanRPM) && rec.MeanW < 5)
        fprintf('The fan is not running, so there is nothing to estimate. Start it at %d RPM and check again.\n', ...
            S.SpeedRpm);
        return
    end

    % 1x vibration, measured as the model measures it
    try
        hi = vibration1x(rec.Stem, S.Sensor, S.Windows, S.SpeedRpm);
    catch err
        fprintf(2, 'Could not measure the vibration: %s\n', err.message);
        return
    end
    if isnan(hi.MmS)
        fprintf('Vibration     no %s 1x value (recording too short, or no speed)\n', S.Sensor);
        fprintf('RUL           none: no reading to estimate from\n');
        return
    end
    steady = '';
    if hi.SpreadPct > 5
        steady = sprintf(', varying %.0f %% between windows (fan still settling?)', hi.SpreadPct);
    end
    fprintf('Vibration     %s 1x %.2f mm/s (%.1f mg)%s\n', S.Sensor, hi.MmS, hi.Mg, steady);
    fprintf('              at 1500 RPM: healthy about 0.4 mm/s, wear trend from 0.8, failure threshold 4.5\n');
    if hi.Mg > S.SafetyMg
        fprintf(2, '\n!!! %.0f mg is above the %d mg safety limit: STOP THE FAN NOW. !!!\n\n', hi.Mg, S.SafetyMg);
    end
    if ~hi.FromTach
        fprintf(2, ['No tach: the shaft speed (%.0f RPM) was estimated from the vibration spectrum, so the ' ...
            'reading below is rough.\n'], hi.Rpm);
    end
    printRul(root, hi);
end

function printRul(root, hi)
    % ml_model\predict_snapshot_rul.py with the project's .venv: a few lines, the last one saying why if there is
    % no RUL. Never stops the check.
    repoRoot = fileparts(root);
    py = fullfile(repoRoot, '.venv', 'Scripts', 'python.exe');
    if ~isfile(py)
        fprintf('RUL           none: no .venv in the project (see the README''s Python setup)\n');
        return
    end
    % As recordTrajectory's predictRul: clear the Python settings MATLAB's own Python link may set;
    % "&" because "set" fails when the variable was not set.
    cmd = sprintf(['set "PYTHONHOME=" & set "PYTHONPATH=" & set "PYTHONIOENCODING=utf-8" & ' ...
        'cd /d "%s" && ".venv\\Scripts\\python.exe" "ml_model\\predict_snapshot_rul.py" --level %.6g --rpm %.6g 2>&1'], ...
        repoRoot, hi.MmS, hi.Rpm);
    try
        [status, out] = system(cmd);
    catch err
        fprintf('RUL           none: %s\n', err.message);
        return
    end
    lines = splitlines(string(out));
    lines = lines(strtrim(lines) ~= "");
    if isempty(lines)
        fprintf('RUL           none: predict_snapshot_rul.py printed nothing (exit code %d)\n', status);
        return
    end
    if status ~= 0 && ~startsWith(lines(end), "RUL")
        fprintf('RUL           none: %s\n', strtrim(lines(end)));   % e.g. no trained model
        return
    end
    fprintf('%s\n', lines);
end

function s = valueText(v, fmt, missing)
    if isnan(v), s = missing; else, s = sprintf(fmt, v); end
end

function s = countText(n)
    if isinf(n), s = 'until stopped'; else, s = sprintf('%d times', n); end
end

function closeIfValid(f)
    if ~isempty(f) && all(isvalid(f)), close(f); end
end

function tf = isInside(p, folder)
    norm = @(s) lower(strip(strrep(string(s), '/', '\'), 'right', '\')) + "\";
    tf = startsWith(norm(p), norm(folder));
end

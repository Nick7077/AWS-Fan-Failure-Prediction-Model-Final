function folder = rehearseSpeedSweep(folder, opts)
%REHEARSESPEEDSWEEP Try recordSpeedSweep.m without the rig, through the real recording code.
%   rehearseSpeedSweep            scripted rehearsal into a new folder in tempdir, then checks
%   rehearseSpeedSweep(folder)    the same, into folder (new or empty)
%   Options: "Duration" (s per run, default 20).
%   Returns the folder, laid out like data/ (runs/, run_log.csv, speed_sweep_log.csv).
%
%   Fakes in tests/fakes stand in for the NI cards (daq), the ESP32 tach (serialport) and the
%   power meter (chroma_66202.py); they are on the path only while this runs. The pretend fan goes
%   to the speed it is asked for, but not below 430 RPM, and its AccelB 1x is
%   |9.5 mg residual + 2 mg/(g mm) x mass x radius| x (rpm / 1500)^2, with a resonance near 800 RPM.
%
%   The scripted rehearsal (about 8 minutes, 13 runs) covers: the healthy pass with a speed the
%   fan cannot reach (skipped), a run recorded off-speed (discarded) and stopping there, carrying
%   on, another off-speed run recorded again, the mass pass with its prompts and the warning above
%   100 mg, and a check pass that reaches the 200 mg safety limit and is not carried on above it.
%   Then it checks run_log.csv and speed_sweep_log.csv and errors if anything is wrong.

arguments
    folder (1,1) string = ""
    opts.Duration (1,1) double = 20
end

here = fileparts(mfilename('fullpath'));
main = fileparts(here);
fakes = fullfile(here, 'fakes');
if folder == ""
    folder = string(fullfile(tempdir, "sweep_rehearsal_" + string(datetime('now', 'Format', 'yyyyMMdd_HHmmss'))));
end
if isfolder(folder) && numel(dir(folder)) > 2
    error('%s is not empty: give a new or empty folder.', folder);
end
if ~isfolder(folder), mkdir(folder); end
fprintf('Rehearsal in %s\n', folder);

addpath(main);
addpath(fullfile(main, 'lib'));
addpath(fakes);                      % daq, serialport and serialportlist are now the fakes
forgetMeterModule(fakes);            % import the fake chroma_66202, not a real one already loaded
restore = onCleanup(@() leave(fakes));
fakeRig("reset");

common = {"ConfigFcn", @(cfg) rehearsalConfig(cfg, folder, fakes), "Recorder", @fakeRecord, ...
    "SpeedFcn", @setSpeed, "Duration", opts.Duration, "HoldSeconds", 2, "WarmupSeconds", 4, ...
    "MaxWaitSeconds", 3};

% Healthy pass: 400 is out of reach (s = skip), 1500 is recorded off-speed (discarded), q stops
fakeRig("set", "OffSpeedAt", 1500);
recordSpeedSweep("healthy", common{:}, "Speeds", [400 450 800 1500 2000], "Answers", ["", "s", "q"]);
% Carry on: 400 is offered again (asked for by "Speeds") and skipped, 2000 is off-speed once (Enter
% = record it again)
fakeRig("set", "OffSpeedAt", 2000);
recordSpeedSweep("healthy", common{:}, "Speeds", [400 450 800 1500 2000], "Answers", ["", "s", ""]);
% Mass pass: blade 1 (Enter), 60 mm, 0.5 g fixed; 800 RPM is above 100 mg (Enter = go on)
recordSpeedSweep("mass", common{:}, "Speeds", [450 800 1500 2000], "Answers", ["", "60", "0.5", ""]);
% Check pass: 1.2 g; 1500 RPM is above 100 mg (Enter = go on), 2000 RPM above the 200 mg limit
recordSpeedSweep("check", common{:}, "Speeds", [1000 1500 2000], "Answers", ["", "60", "1.2", ""]);
% Asked for again with a speed above the limit: nothing is recorded (a stray prompt would get q)
recordSpeedSweep("check", common{:}, "Speeds", [1500 2050], "Answers", "q");
recordSpeedSweep("status", common{:});

checkRehearsal(folder);
end

% ==========================================
% THE PRETEND FAN
% ==========================================
function cfg = rehearsalConfig(cfg, folder, fakes)
    cfg.DataFolder = char(folder);
    cfg.RunLog = fullfile(cfg.DataFolder, 'run_log.csv');
    cfg.MeterDriverFolder = fakes;
    cfg.MeterResource = '';
    cfg.TachPort = "auto";
end

function setSpeed(rpm)
    % "Set the fan by hand": the pretend fan goes to rpm + 4, but not below 430 RPM (so 400 is out
    % of reach and 450 is not). At the speed in OffSpeedAt (once), the recording's tach reads 60 RPM
    % high, so that run is discarded.
    actual = max(rpm, 430) + 4;
    fakeRig("set", "Rpm", actual);
    rig = fakeRig();
    if isfield(rig, 'OffSpeedAt') && rig.OffSpeedAt == rpm
        fakeRig("set", "RpmQueue", [actual, actual + 60]);   % the wait, then the recording
        fakeRig("set", "OffSpeedAt", NaN);
    end
end

function rec = fakeRecord(cfg)
    % Set the pretend fan's 1x from the mass in the notes and its speed, then record through acquireRun.
    kv = notesValues(cfg.RunNotes);
    rig = fakeRig();
    fakeRig("set", "AccelB1xMg", pretend1x(valueOr(kv, "total_g", 0), valueOr(kv, "radius_mm", 60), ...
        valueOr(kv, "blade", 1), rig.Rpm));
    rec = acquireRun(cfg);
end

function a = pretend1x(m, r, blade, rpm)
    a = abs(9.5i + 2.0 * m * r * exp(2i * pi * (blade - 1) / 7)) * (rpm / 1500)^2 * ...
        (1 + 5 * exp(-((rpm - 800) / 60)^2));
end

function kv = notesValues(notes)
    kv = struct();
    for part = strtrim(split(string(notes), ";"))'
        tok = regexp(part, '^(\w+)=(.*)$', 'tokens', 'once');
        if ~isempty(tok), kv.(tok{1}) = string(tok{2}); end
    end
end

function x = valueOr(kv, name, default)
    x = default;
    if isfield(kv, name) && ~isnan(str2double(kv.(name))), x = str2double(kv.(name)); end
end

function forgetMeterModule(fakes)
    try
        py.sys.modules.pop('chroma_66202', py.None);
        while count(py.sys.path, fakes) > 0
            py.sys.path.remove(fakes);
        end
    catch
        % No Python: acquireRun will say so.
    end
end

function leave(fakes)
    rmpath(fakes);
    forgetMeterModule(fakes);
    if isappdata(groot, 'FakeRigState'), rmappdata(groot, 'FakeRigState'); end
end

% ==========================================
% CHECKS
% ==========================================
function checkRehearsal(folder)
    n = 0;
    rows = runLog("all", fullfile(folder, 'run_log.csv'));
    mode = [rows.failure_mode];
    n = n + check(all([rows.fan_id] == "fan01"), "every run is fan01 (no _T: not an RUL history)");
    healthy = rows(mode == "healthy");
    n = n + check(isequal(arrayfun(@(r) rpmSet(r.notes), healthy), [450 800 1500 2000]), ...
        "healthy runs at 450, 800, 1500, 2000 RPM");
    n = n + check(all([healthy.severity] == 0), "healthy runs: severity 0");
    gone = rows(mode == "discarded");
    n = n + check(numel(gone) == 2 && all(startsWith([gone.notes], "discarded (speed ")), ...
        sprintf("2 discarded off-speed runs, found %d", numel(gone)));
    mass = rows(mode == "imbalance" & contains([rows.notes], "sweep=mass"));
    n = n + check(numel(mass) == 4 && all(endsWith([mass.notes], "total_g=0.5; radius_mm=60; blade=1")), ...
        "4 mass-pass runs with 0.5 g at 60 mm on blade 1 in the notes");
    chk = rows(mode == "imbalance" & contains([rows.notes], "sweep=check"));
    n = n + check(numel(chk) == 3 && all([chk.severity] == 1), "3 check-pass runs, imbalance severity 1");

    T = readSweepLog(fullfile(folder, 'speed_sweep_log.csv'));
    H = T(T.pass == "healthy", :);
    n = n + check(isequal(sort(H.rpm_set(H.result == "ok"))', [450 800 1500 2000]), "healthy pass: 4 speeds ok");
    n = n + check(sum(H.rpm_set == 400 & H.result == "skipped") == 2, "400 RPM skipped twice (out of reach)");
    n = n + check(isequal(sort(H.rpm_set(H.result == "discarded"))', [1500 2000]), "the off-speed runs are logged as discarded");
    M = T(T.pass == "mass" & T.result == "ok", :);
    n = n + check(isequal(sort(M.rpm_set)', [450 800 1500 2000]), "mass pass: 4 speeds ok");
    K = T(T.pass == "check", :);
    n = n + check(isequal(K.result', ["ok" "ok" "safety_stop"]) && K.rpm_set(end) == 2000, ...
        "check pass: 1000 and 1500 ok, safety stop at 2000");
    n = n + check(~any(T.rpm_set > 2000), "nothing recorded above the safety stop");
    kept = T(ismember(T.result, ["ok", "safety_stop"]), :);
    n = n + check(all(abs(kept.rpm - kept.rpm_set - 4) < 3), "measured speeds match the pretend fan");
    expect = arrayfun(@(i) pretend1x(kept.total_g(i), max(kept.radius_mm(i), 0), max(kept.blade(i), 1), ...
        kept.rpm_set(i) + 4), (1:height(kept))');
    err = abs(kept.accel_1x_mg - expect) ./ expect;
    n = n + check(max(err) < 0.05, sprintf("measured 1x matches the pretend fan (worst %.1f %%)", 100 * max(err)));
    n = n + check(K.accel_1x_mg(end) > 200, "the safety stop read above 200 mg");
    for id = kept.run_id'
        stem = fullfile(folder, 'runs', id);
        ok = all(arrayfun(@(e) isfile(stem + e), ["_accel.csv", "_tc.csv", "_power.csv", "_rpm.csv", "_info.txt"]));
        n = n + check(ok, id + ": all five files");
    end
    fprintf('\nRehearsal passed: %d checks. Files in %s\n', n, folder);
end

function r = rpmSet(notes)
    r = str2double(regexp(notes, 'rpm_set=(\d+)', 'tokens', 'once'));
end

function n = check(ok, what)
    if ~ok
        error('rehearseSpeedSweep:failed', 'Rehearsal check failed: %s', what);
    end
    n = 1;
end

function T = readSweepLog(file)
    lines = readlines(file, "EmptyLineRule", "skip");
    names = cellstr(split(strtrim(lines(1)), ",")');
    text = ismember(names, {'recorded_at', 'run_id', 'pass', 'sensor', 'result'});
    types = repmat({'double'}, size(names));
    types(text) = {'string'};
    o = delimitedTextImportOptions('NumVariables', numel(names), 'VariableNames', names, ...
        'VariableTypes', types, 'DataLines', [2 Inf], 'Delimiter', ',');
    o = setvaropts(o, names(text), 'QuoteRule', 'remove');
    T = readtable(file, o);
end

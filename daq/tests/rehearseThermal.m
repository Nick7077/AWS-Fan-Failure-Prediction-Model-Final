function folder = rehearseThermal(folder, opts)
%REHEARSETHERMAL Try recordThermal.m without the rig, through the real recording code.
%   rehearseThermal            scripted rehearsal into a new folder in tempdir, then checks
%   rehearseThermal(folder)    the same, into folder (new or empty)
%   Options: "Duration" (s per run, default 20: AccelB 1x needs a window from 10 s in).
%   Returns the folder, laid out like data/ (runs/, run_log.csv, thermal_log.csv).
%
%   Fakes in tests/fakes stand in for the NI cards (daq), the ESP32 tach (serialport) and the
%   power meter (chroma_66202.py); they are on the path only while this runs. The pretend heater
%   warms TC_B (fakeRig("heat")) towards 0.3 C above the room with the heater off, 8 C at severity 1
%   and 16 C at severity 3, with a 20 s time constant, so the waits are short: 2 s blocks, the rate
%   fitted over 20 s, steady below 3 C/min.
%
%   The scripted rehearsal (about 10 minutes, 7 runs) covers: a new session with the heater and
%   TC_B's location asked (the comma typed in the heater is dropped), the warm-up healthy run, a heater
%   run, stopping at "switch the heater off", carrying on, a heater run at a distance typed in whose
%   first recording is off-speed (discarded) and recorded again, cooling back, then a second
%   session whose heater run goes above the temperature limit: "record now" is refused and the step
%   is skipped. Then it checks run_log.csv, thermal_log.csv and the files, and errors if anything is
%   wrong.

arguments
    folder (1,1) string = ""
    opts.Duration (1,1) double = 20
end

here = fileparts(mfilename('fullpath'));
main = fileparts(here);
fakes = fullfile(here, 'fakes');
if folder == ""
    folder = string(fullfile(tempdir, "thermal_rehearsal_" + string(datetime('now', 'Format', 'yyyyMMdd_HHmmss'))));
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
fakeRig("set", "HeatTauS", 20);
fakeRig("set", "OffSpeedOnce", true);
fakeRig("heat", 0.3);                % the running fan's own warmth

common = {"ConfigFcn", @(cfg) rehearsalConfig(cfg, folder, fakes), "HeaterFcn", @heater, ...
    "Duration", opts.Duration, "BlockSeconds", 2, "SlopeSeconds", 20, "SettleRate", 3, ...
    "WarmupSeconds", 10, "HoldSeconds", 3};

% Session 1: heater (comma dropped), TC_B's location, ready; warm-up healthy run; heater at 18 in
% (Enter); q at "switch the heater off"
recordThermal("run", common{:}, "MaxWaitSeconds", 150, "Plan", [0 1 0 3 0], ...
    "Answers", ["test heater, high", "motor housing", "", "", "q"]);
% Carry on (Enter), ready (heater off); healthy run after cooling; heater at 14 in, its first run
% off-speed (Enter = record again); heater off; the last healthy run
recordThermal("run", common{:}, "MaxWaitSeconds", 150, "Answers", ["", "", "14", "", ""]);
% Session 2, limit 30 C: heater and location as before (Enter), ready; warm-up healthy run; heater
% at 12 in goes above 30 C: after 45 s, r is refused, s skips; heater off
recordThermal("new", common{:}, "MaxWaitSeconds", 45, "MaxTempC", 30, "Plan", [0 3], ...
    "Answers", ["", "", "", "", "r", "s", ""]);
recordThermal("status", common{:});

checkRehearsal(folder);
end

% ==========================================
% THE PRETEND HEATER
% ==========================================
function cfg = rehearsalConfig(cfg, folder, fakes)
    cfg.DataFolder = char(folder);
    cfg.RunLog = fullfile(cfg.DataFolder, 'run_log.csv');
    cfg.MeterDriverFolder = fakes;
    cfg.MeterResource = '';
    cfg.TachPort = "auto";
    names = string({cfg.TC.Name});
    cfg.TC(names == "TC_B").Location = 'not recorded yet';
end

function heater(sev)
    % The person at the rig has placed the heater (sev 1-3) or switched it off (0). The first time
    % at severity 3, the recording's tach reads 60 RPM high, so that run is discarded.
    rises = [0.3 8 12 16];
    fakeRig("heat", rises(sev + 1));
    rig = fakeRig();
    if sev == 3 && rig.OffSpeedOnce
        fakeRig("set", "RpmQueue", [rig.Rpm, rig.Rpm + 60]);   % the wait, then the recording
        fakeRig("set", "OffSpeedOnce", false);
    end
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
    notes = [rows.notes];
    n = n + check(numel(rows) == 7, sprintf("7 runs in run_log.csv, found %d", numel(rows)));
    n = n + check(all([rows.fan_id] == "fan01"), "every run is fan01 (no _T: not an RUL history)");
    healthy = rows(mode == "healthy");
    n = n + check(numel(healthy) == 4 && all([healthy.severity] == 0) && all(endsWith([healthy.notes], "heater=off")), ...
        "4 healthy runs, severity 0, heater=off in the notes");
    hot = rows(mode == "thermal");
    n = n + check(isequal(sort([hot.severity]), [1 3]), "2 thermal runs, severity 1 and 3");
    n = n + check(any(endsWith(notes, "heater_in=18; heater=test heater high")) && ...
        any(endsWith(notes, "heater_in=14; heater=test heater high")), ...
        "heater runs noted at 18 in and at the 14 in typed, heater without its comma");
    gone = rows(mode == "discarded");
    n = n + check(isscalar(gone) && startsWith(gone.notes, "discarded (speed ") && contains(gone.notes, "was thermal severity 3"), ...
        "1 discarded off-speed run, was thermal severity 3");
    n = n + check(all(startsWith(notes(mode ~= "discarded"), "thermal_session=")), "notes start with thermal_session=");

    T = readThermalLog(fullfile(folder, 'thermal_log.csv'));
    sessions = unique(T.session, 'stable');
    n = n + check(numel(sessions) == 2, "2 sessions in thermal_log.csv");
    A = T(T.session == sessions(1), :);
    n = n + check(isequal(A.step', [1 2 3 4 4 5]) && isequal(A.result', ["ok" "ok" "ok" "discarded" "ok" "ok"]), ...
        "session 1: steps 1-5, step 4 discarded once then ok");
    n = n + check(all(A.plan == "0 1 0 3 0"), "session 1 keeps its plan when carried on");
    okA = A(A.result == "ok", :);
    base = okA.rise_c(1);
    n = n + check(abs(base - 0.3) < 0.5 && all(okA.base_rise_c == base), ...
        sprintf("healthy level from the first run, %.2f C, in every row", base));
    n = n + check(all(okA.rise_c(okA.severity == 0) <= base + 1.3), "healthy runs after heat cooled back within ~1 C");
    r1 = okA.rise_c(okA.severity == 1);
    r3 = okA.rise_c(okA.severity == 3);
    n = n + check(r1 > 6.5 && r1 < 8.5, sprintf("severity 1 run settled near 8 C (%.2f)", r1));
    n = n + check(r3 > 14 && r3 < 16.5, sprintf("severity 3 run settled near 16 C (%.2f)", r3));
    n = n + check(isequal(okA.heater_in(okA.severity > 0)', [18 14]), "heater distances 18 and 14 in the log");
    n = n + check(all(okA.settled == 1) && all(abs(okA.rpm - 1502) < 3), "every kept run settled, at the pretend fan's speed");
    n = n + check(all(abs(okA.accel_1x_mm_s - 0.42) < 0.05), ...
        "AccelB 1x of every kept run is the pretend fan's 9.5 mg = 0.42 mm/s (no mass warning)");
    n = n + check(all(T.heater == "test heater high") && all(T.fan_tc_location == "motor housing"), ...
        "heater and TC_B location in every row");
    B = T(T.session == sessions(2), :);
    n = n + check(isequal(B.step', [1 2]) && isequal(B.result', ["ok" "skipped"]), "session 2: healthy ok, heater step skipped");
    n = n + check(all(B.fan_c(B.result == "ok") < 30), "nothing recorded above the 30 C limit");
    for id = T.run_id(T.result == "ok")'
        stem = fullfile(folder, 'runs', id);
        ok = all(arrayfun(@(e) isfile(stem + e), ["_accel.csv", "_tc.csv", "_power.csv", "_rpm.csv", "_info.txt"]));
        n = n + check(ok, id + ": all five files");
    end
    info = fileread(fullfile(folder, 'runs', T.run_id(1) + "_info.txt"));
    n = n + check(contains(info, "TC_B, PXI1Slot2, ai2, [-0.1 0.1], motor housing"), "TC_B's location in _info.txt");
    fprintf('\nRehearsal passed: %d checks. Files in %s\n', n, folder);
end

function n = check(ok, what)
    if ~ok
        error('rehearseThermal:failed', 'Rehearsal check failed: %s', what);
    end
    fprintf('  ok  %s\n', what);
    n = 1;
end

function T = readThermalLog(file)
    lines = readlines(file, "EmptyLineRule", "skip");
    names = cellstr(split(strtrim(lines(1)), ",")');
    text = ismember(names, {'recorded_at', 'session', 'plan', 'run_id', 'heater', 'fan_tc', 'fan_tc_location', 'result'});
    types = repmat({'double'}, size(names));
    types(text) = {'string'};
    o = delimitedTextImportOptions('NumVariables', numel(names), 'VariableNames', names, ...
        'VariableTypes', types, 'DataLines', [2 Inf], 'Delimiter', ',');
    o = setvaropts(o, names(text), 'QuoteRule', 'remove');
    T = readtable(file, o);
end

function folder = rehearseTrajectory(folder, opts)
%REHEARSETRAJECTORY Try recordTrajectory.m without the rig, through the real recording code.
%   rehearseTrajectory                scripted rehearsal into a new folder in tempdir, then checks
%   rehearseTrajectory(folder)        the same, into folder (new or empty)
%   rehearseTrajectory(folder, "Interactive", true)
%                                     you type the answers as at the rig: the calibration, then
%                                     T1, then the status (q stops a step; run it again to go on)
%   Options: "Duration" (s per run, default 20), "SettleSeconds" (default 3).
%   Returns the folder, which holds runs/, run_log.csv and trajectory_log.csv like data/.
%
%   Fakes in tests/fakes stand in for the NI cards (daq), the ESP32 tach (serialport) and the
%   power meter (chroma_66202.py); they are on the path only while this runs. The pretend fan's
%   AccelB 1x follows the mass in each run's notes, |9.5 mg residual + 0.41 mg/(g mm) x mass x
%   radius| at the blade's angle, so one 4.1 g weight at 80 mm gives about 136 mg as on 2026-11-17.
%
%   The scripted rehearsal (about 8 minutes) covers the calibration, history T1 up to the
%   threshold, a redone step, a mass typed 10x too big, stopping with q and carrying on, a run
%   recorded outside the script (offered for discarding) and the tach reading off-speed. Then
%   it checks run_log.csv and trajectory_log.csv and errors if anything is wrong.

arguments
    folder (1,1) string = ""
    opts.Interactive (1,1) logical = false
    opts.Duration (1,1) double = 20
    opts.SettleSeconds (1,1) double = 3
end

here = fileparts(mfilename('fullpath'));
main = fileparts(here);
fakes = fullfile(here, 'fakes');
if folder == ""
    folder = string(fullfile(tempdir, "fan_rehearsal_" + string(datetime('now', 'Format', 'yyyyMMdd_HHmmss'))));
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
    "Duration", opts.Duration, "SettleSeconds", opts.SettleSeconds};

if opts.Interactive
    recordTrajectory("cal", common{:});
    recordTrajectory("T1", common{:});
    recordTrajectory("status", common{:});
    return
end

% Calibration: blade 1 (Enter), radius 80 mm, W = 4.1 g
recordTrajectory("cal", common{:}, "Answers", ["", "80", "4.1"]);
% T1: blade and radius as offered, step 0, steps 1-2, redo step 2 with the same mass, step 3, stop
recordTrajectory("T1", common{:}, "Answers", ["", "", "", "0.15", "0.2", "r", "", "0.26", "q"]);
% A run recorded outside the script with this history's fan ID (e.g. recordRun.m by mistake)
cfg = rehearsalConfig(daq_config(), folder, fakes);
cfg.OutputFolder = fullfile(folder, 'runs');
cfg.Duration = opts.Duration;
cfg.LivePlot = false;
cfg.AskRunLabels = false;
cfg.FanId = "fan01_T1";
cfg.FailureMode = "imbalance";
cfg.Severity = 1;
cfg.RunNotes = "recorded with recordRun.m by mistake";
fakeRecord(cfg);
% Carry on: discard that run (Enter), step 4 with the tach off-speed at first (Enter = settle
% again), step 5 typed as 4.4 g and not confirmed, then 0.44 g, steps 6-8, leave when complete
fakeRig("set", "RpmQueue", 1460);
recordTrajectory("T1", common{:}, "Answers", ["", "0.34", "", "4.4", "0.44", "0.44", "0.57", "0.74", "0.97", ""]);
recordTrajectory("status", common{:});

checkRehearsal(folder);
end

% ==========================================
function cfg = rehearsalConfig(cfg, folder, fakes)
    cfg.DataFolder = char(folder);
    cfg.RunLog = fullfile(cfg.DataFolder, 'run_log.csv');
    cfg.MeterDriverFolder = fakes;
    cfg.MeterResource = '';
    cfg.TachPort = "auto";
end

function rec = fakeRecord(cfg)
    % Set the pretend fan's 1x from the mass in the notes, then record through acquireRun.
    kv = notesValues(cfg.RunNotes);
    m = valueOr(kv, "total_g", 0);
    r = valueOr(kv, "radius_mm", 80);
    b = valueOr(kv, "blade", 1);
    fakeRig("set", "AccelB1xMg", rigAmplitude(m, r, b));
    rec = acquireRun(cfg);
end

function a = rigAmplitude(m, r, blade)
    a = abs(9.5i + 0.4137 * m * r * exp(2i * pi * (blade - 1) / 7));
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
    fan = [rows.fan_id];
    mode = [rows.failure_mode];

    cal = rows(fan == "fan01_cal");
    n = n + check(isscalar(cal) && cal.failure_mode == "imbalance" && cal.severity == 1, ...
        "one calibration run, imbalance severity 1");
    n = n + check(cal.notes == "step=cal; added_g=4.1; total_g=4.1; radius_mm=80; blade=1", ...
        "calibration notes: " + cal.notes);

    kept = rows(fan == "fan01_T1" & mode ~= "discarded");
    gone = rows(fan == "fan01_T1" & mode == "discarded");
    n = n + check(numel(kept) == 9, sprintf("9 kept T1 runs (steps 0-8), found %d", numel(kept)));
    n = n + check(numel(gone) == 2, sprintf("2 discarded T1 runs (redone step 2, outside run), found %d", numel(gone)));
    n = n + check(all(startsWith([gone.notes], "discarded (")), "discarded runs keep their old label in the notes");
    n = n + check(kept(1).failure_mode == "healthy" && kept(1).severity == 0, "step 0 is healthy, severity 0");
    n = n + check(all([kept(2:end).failure_mode] == "imbalance") && all([kept(2:end).severity] == 1), ...
        "steps 1-8 are imbalance, severity 1");
    steps = zeros(1, numel(kept));  added = steps;  total = steps;
    for i = 1:numel(kept)
        tok = regexp(kept(i).notes, '^step=(\d+); added_g=([\d.]+); total_g=([\d.]+); radius_mm=80; blade=1$', 'tokens', 'once');
        n = n + check(~isempty(tok), "notes in key=value form: " + kept(i).notes);
        steps(i) = str2double(tok{1});  added(i) = str2double(tok{2});  total(i) = str2double(tok{3});
    end
    n = n + check(isequal(steps, 0:8), "steps 0 to 8 in recording order");
    n = n + check(max(abs(cumsum(added) - total)) < 1e-6, "total_g is the running sum of added_g");
    n = n + check(isequal(added, [0 0.15 0.2 0.26 0.34 0.44 0.57 0.74 0.97]), "masses as typed (4.4 was not confirmed)");

    T = readTable(fullfile(folder, 'trajectory_log.csv'));
    H = T(T.fan_id == "fan01_T1" & T.result ~= "discarded", :);
    n = n + check(isequal(H.run_id', [kept.run_id]), "trajectory_log.csv lists the same kept runs as run_log.csv");
    n = n + check(H.result(end) == "threshold" && all(H.result(1:end-1) == "ok"), "only the last step reached the threshold");
    n = n + check(H.accel_1x_mm_s(end) >= 4.5 && H.accel_1x_mm_s(end-1) < 4.5, "threshold at 4.5 mm/s");
    n = n + check(all(diff(H.accel_1x_mm_s(2:end)) > 0), "1x grows with every step");
    redone = T(T.fan_id == "fan01_T1" & T.result == "discarded" & T.step == 2, :);
    n = n + check(height(redone) == 1 && redone.added_g == 0.2, "the redone step 2 is logged as discarded");
    expect = arrayfun(@(m) rigAmplitude(m, 80, 1), H.total_g);
    err = abs(H.accel_1x_mg - expect) ./ expect;
    n = n + check(max(err) < 0.05, sprintf("measured 1x matches the pretend fan (worst %.1f %%)", 100 * max(err)));
    c = T(T.result == "calibration", :);
    n = n + check(abs(c.m_fail_g - 4.1 * 4.5 / c.accel_1x_mm_s) < 1e-3, "M_fail = W x 4.5 / reading");
    for id = [kept.run_id]
        stem = fullfile(folder, 'runs', id);
        ok = all(arrayfun(@(e) isfile(stem + e), ["_accel.csv", "_tc.csv", "_power.csv", "_rpm.csv", "_info.txt"]));
        n = n + check(ok, id + ": all five files");
    end
    fprintf('\nRehearsal passed: %d checks. Files in %s\n', n, folder);
end

function n = check(ok, what)
    if ~ok
        error('rehearseTrajectory:failed', 'Rehearsal check failed: %s', what);
    end
    n = 1;
end

function T = readTable(file)
    lines = readlines(file, "EmptyLineRule", "skip");
    names = cellstr(split(strtrim(lines(1)), ",")');
    text = ismember(names, {'recorded_at', 'run_id', 'fan_id', 'sensor', 'result'});
    types = repmat({'double'}, size(names));
    types(text) = {'string'};
    o = delimitedTextImportOptions('NumVariables', numel(names), 'VariableNames', names, ...
        'VariableTypes', types, 'DataLines', [2 Inf], 'Delimiter', ',');
    T = readtable(file, o);
end

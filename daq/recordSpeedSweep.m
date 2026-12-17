function recordSpeedSweep(what, opts)
%RECORDSPEEDSWEEP Guided speed sweep for the RUL model's speed correction (speed set by hand).
%   The RUL model was trained at 1500 RPM only, and the rig's response to the same imbalance
%   changes strongly with speed (resonances). This records the fan at every speed from 400 to
%   2000 RPM, healthy and with one known mass, so that response can be measured at each speed
%   and readings at any speed corrected to their 1500 RPM equivalent.
%
%   recordSpeedSweep("healthy")   pass 1: no mass on the impeller
%   recordSpeedSweep("mass")      pass 2: one known mass (about 0.4 g at the calibration radius)
%   recordSpeedSweep("check")     pass 3, optional: a second mass (about 0.6 g) at six speeds, to
%                                 check that the correction gives the same imbalance at every speed
%   recordSpeedSweep              where the sweep stands, and the plot of 1x against speed
%
%   For each speed it asks you to set the fan to it by hand and shows the tach until the speed has
%   held within 20 RPM for 30 s (3 min at the first speed of a session, so the fan warms up). Then
%   it records 60 s through the same code as recordRun.m, measures AccelB 1x exactly as the model
%   does, and plots it. Speeds go up from 400 RPM in 50 RPM steps, leaving out 600, 1200 and 1800:
%   at multiples of 120 RPM the shaft speed falls on the rig's 2 Hz electrical lines. A speed the
%   fan cannot reach can be skipped. q stops, and the same command carries on where it stopped.
%
%   The runs are ordinary labelled runs of fan01: healthy, or imbalance severity 1, with
%   sweep=<pass>, rpm_set=<speed> and the mass in the notes. So they also train the fault
%   classifier and the health index at every speed; the RUL model leaves them out (its histories
%   are the fan01_T* runs at 1500 RPM). data/speed_sweep_log.csv lists them, one row per speed.
%
%   Safety: the imbalance force grows with speed squared, and resonances amplify it. Above 100 mg
%   of AccelB 1x it asks before going faster; above 200 mg (recordTrajectory's limit) it ends the
%   pass and leaves out its higher speeds. Close the live plot window to end a recording at once.
%
%   Options, as name-value pairs:
%     "Speeds", rpm        speeds for this pass instead of the plan, e.g. to retry a skipped one
%     "MassG", g           planned mass of the "mass" or "check" pass (default 0.4 / 0.6 g)
%     "Blade", b, "RadiusMm", mm    instead of being asked when a pass starts
%     "FanId", id          fan ID of the runs (default "fan01"; never one with "_T", which the RUL
%                          model would take for a run-to-threshold history)
%   For rehearsals without the rig (tests/rehearseSpeedSweep.m): "Answers" (what to type, in
%   order), "ConfigFcn" (changes daq_config's settings), "Recorder" (instead of acquireRun),
%   "SpeedFcn" (called with each target speed, to move the pretend fan), "Duration",
%   "HoldSeconds", "WarmupSeconds", "MaxWaitSeconds", "LivePlot".

arguments
    what (1,1) string = "status"
    opts.Speeds (1,:) double = zeros(1, 0)
    opts.MassG (1,1) double = NaN
    opts.Blade (1,1) double = NaN
    opts.RadiusMm (1,1) double = NaN
    opts.FanId (1,1) string = ""
    opts.Answers (1,:) string = strings(1, 0)
    opts.ConfigFcn = []
    opts.Recorder = []
    opts.SpeedFcn = []
    opts.Duration (1,1) double = NaN
    opts.HoldSeconds (1,1) double = NaN
    opts.WarmupSeconds (1,1) double = NaN
    opts.MaxWaitSeconds (1,1) double = NaN
    opts.LivePlot (1,1) logical = true
end

%% ---- Settings ----
S.FanId          = "fan01";                    % the physical fan: the same ID as its other runs
S.Speeds         = setdiff(400:50:2000, 120 * (1:20));   % 30 speeds: 600, 1200, 1800 left out
S.CheckSpeeds    = [500 800 1000 1300 1700 2000];        % the check pass (800: near a resonance)
S.MassG          = 0.4;                        % planned mass of the "mass" pass (g)
S.CheckMassG     = 0.6;                        % planned mass of the "check" pass (g)
S.RpmTol         = 20;                         % the tach must hold within this of the target
S.AcceptTol      = 25;                         % a run whose mean speed is further off is recorded
                                               % again (it would leave its 50 RPM band, [health])
S.HoldSeconds    = 30;                         % steady this long before recording
S.WarmupSeconds  = 180;                        % at the first speed of a session instead
S.MaxWaitSeconds = 180;                        % then ask: keep waiting, skip the speed, or stop
S.Duration       = 60;                         % seconds recorded per speed
S.LivePlot       = true;                       % recordRun's live plot during each recording
% These must match recordTrajectory.m and [degradation] / [windows] in ml_model/config.toml:
S.Sensor         = "AccelB";
S.Windows        = struct('LengthS', 5, 'StepS', 2.5, 'SkipStartS', 10, 'SkipEndS', 0.5);
S.WarnMg         = 100;                        % above this, ask before going faster
S.SafetyMg       = 200;                        % above this, end the pass: stop the fan

%% ---- Setup ----
root = fileparts(mfilename('fullpath'));
addpath(fullfile(root, 'lib'));
if opts.FanId ~= "", S.FanId = opts.FanId; end
if contains(S.FanId, "_T")
    error('recordSpeedSweep:usage', ['Fan ID %s contains "_T": the RUL model would take these runs for ' ...
        'a run-to-threshold history. Use a plain ID such as "fan01".'], S.FanId);
end
for name = ["Duration", "HoldSeconds", "WarmupSeconds", "MaxWaitSeconds"]
    if ~isnan(opts.(name)), S.(name) = opts.(name); end
end
S.LivePlot = opts.LivePlot;
cfg = daq_config();
if ~isempty(opts.ConfigFcn), cfg = opts.ConfigFcn(cfg); end
cfg.OutputFolder = fullfile(cfg.DataFolder, 'runs');
cfg.Duration = S.Duration;
cfg.LivePlot = S.LivePlot;
cfg.AskRunLabels = false;            % the labels are filled in below

C.S = S;
C.cfg = cfg;
C.Log = string(fullfile(cfg.DataFolder, 'speed_sweep_log.csv'));
C.TrajLog = string(fullfile(cfg.DataFolder, 'trajectory_log.csv'));
C.Recorder = @acquireRun;
if ~isempty(opts.Recorder), C.Recorder = opts.Recorder; end
C.SpeedFcn = opts.SpeedFcn;
% Typed answers come from the keyboard, or in order from opts.Answers in a rehearsal.
C.Input = containers.Map({'answers', 'next', 'figure'}, {opts.Answers, 0, []});
C.Scripted = ~isempty(opts.Answers);

w = lower(strtrim(what));
try
    if w == "" || w == "status"
        showStatus(C);
    elseif any(w == ["healthy", "mass", "check"])
        runPass(C, w, opts);
    else
        error('recordSpeedSweep:usage', ['Use recordSpeedSweep("healthy"), ("mass") or ("check"), or ' ...
            'recordSpeedSweep for the status.']);
    end
catch err
    if err.identifier == "recordSpeedSweep:quit"
        fprintf('\n%s\n', err.message);
    else
        rethrow(err);
    end
end
end

% ==========================================
% ONE PASS: every planned speed with the same mass (or none)
% ==========================================
function runPass(C, pass, opts)
    S = C.S;
    T = readLog(C);
    P = T(T.pass == pass, :);
    plan = S.Speeds;
    if pass == "check", plan = S.CheckSpeeds; end
    explicit = ~isempty(opts.Speeds);
    if explicit
        plan = opts.Speeds;
        if any(~(plan >= 100 & plan <= 3000))
            error('recordSpeedSweep:usage', 'Give speeds in RPM, between 100 and 3000.');
        end
        odd = plan(mod(plan, 120) == 0);
        if ~isempty(odd)
            fprintf(2, ['Note: %s RPM is a multiple of 120 RPM, so its 1x falls on the rig''s 2 Hz electrical ' ...
                'lines.\n'], speedList(odd));
        end
    end
    plan = unique(round(plan));                  % ascending
    done = P.rpm_set(ismember(P.result, ["ok", "safety_stop"]));
    todo = plan(~ismember(plan, done));
    if ~explicit                                 % skipped speeds are retried only when asked for
        todo = todo(~ismember(todo, P.rpm_set(P.result == "skipped")));
    end
    stops = P.rpm_set(P.result == "safety_stop");
    if ~isempty(stops)
        above = todo(todo > min(stops));
        if ~isempty(above)
            fprintf(2, ['\nThis pass reached the %d mg safety limit at %d RPM, so its higher speeds (%s RPM) are ' ...
                'left out:\nthe force grows with speed. Record them with a smaller mass ("MassG") in a pass ' ...
                'that has not reached the limit.\n'], S.SafetyMg, min(stops), speedList(above));
        end
        todo = todo(todo < min(stops));
    end

    fprintf('\n=== Speed sweep, %s pass: %d of %d speeds to record ===\n', pass, numel(todo), numel(plan));
    if isempty(todo)
        fprintf('Nothing left to record in this pass.\n');
        nextStep(pass);
        plotSweep(C, NaN);
        return
    end
    fprintf('Speeds: %s RPM\n', speedList(todo));
    [mass, blade, radius] = passMass(C, pass, P, opts);
    plotSweep(C, NaN);

    warm = false;
    k = 1;
    while k <= numel(todo)
        target = todo(k);
        holdFor = S.HoldSeconds;
        if ~warm, holdFor = S.WarmupSeconds; end
        [C, status] = waitForSpeed(C, pass, target, holdFor, warm);
        if status == "skip"
            appendLog(C, logRow(pass, target, [], [], mass, radius, blade, S.Sensor, "skipped"));
            fprintf('%d RPM skipped. recordSpeedSweep("%s", "Speeds", %d) records it later.\n', target, pass, target);
            k = k + 1;
            continue
        end
        warm = true;

        [C, rec, hi, bad] = recordAt(C, pass, target, mass, blade, radius);
        if bad ~= ""
            appendLog(C, logRow(pass, target, rec, hi, mass, radius, blade, S.Sensor, "discarded"));
            discardRunLog(C, rec.RunId, bad);
            a = askLine(C, sprintf("Enter = record %d RPM again, s = skip it, q = stop for now: ", target));
            if lower(a) == "q", stopHere(pass); end
            if lower(a) == "s"
                appendLog(C, logRow(pass, target, [], [], mass, radius, blade, S.Sensor, "skipped"));
                k = k + 1;
            end
            continue
        end

        result = "ok";
        if hi.Mg > S.SafetyMg, result = "safety_stop"; end
        appendLog(C, logRow(pass, target, rec, hi, mass, radius, blade, S.Sensor, result));
        report(C, pass, target, hi);
        plotSweep(C, target);
        if result == "safety_stop"
            fprintf(2, '\n!!! %.0f mg is above the %d mg safety limit: STOP THE FAN NOW. !!!\n', hi.Mg, S.SafetyMg);
            error('recordSpeedSweep:quit', ['The %s pass ends here (its reading at %d RPM is kept): the speeds ' ...
                'above it are not safe with this mass.'], pass, target);
        end
        if hi.Mg > S.WarnMg && k < numel(todo)
            a = askLine(C, sprintf(['%.0f mg is above %d mg (the safety limit is %d mg), and the force grows with ' ...
                'speed. Enter = go on to %d RPM, q = stop for now: '], hi.Mg, S.WarnMg, S.SafetyMg, todo(k + 1)));
            if lower(a) == "q", stopHere(pass); end
        end
        k = k + 1;
    end
    fprintf('\nThe %s pass is complete.\n', pass);
    nextStep(pass);
end

function [mass, blade, radius] = passMass(C, pass, P, opts)
    % The mass on the fan for this pass: none, the one the pass already used, or a new one.
    S = C.S;
    if pass == "healthy"
        mass = 0;  blade = NaN;  radius = NaN;
        fprintf('\nStop the fan, remove every mass from the impeller, then start the fan again.\n');
        a = askLine(C, "Press Enter once the fan is running with no mass on [q = stop]: ");
        if lower(a) == "q", stopHere(pass); end
        return
    end
    used = P(P.total_g > 0, :);
    if height(used) > 0                          % carrying on: the mass should still be there
        mass = used.total_g(end);  blade = used.blade(end);  radius = used.radius_mm(end);
        fprintf('\nThis pass uses %s g on blade %d at %g mm: it should still be on the fan.\n', num(mass), blade, radius);
        a = askLine(C, "Press Enter once the fan is running with it [q = stop]: ");
        if lower(a) == "q", stopHere(pass); end
        return
    end
    planned = S.MassG;
    if pass == "check", planned = S.CheckMassG; end
    if ~isnan(opts.MassG), planned = opts.MassG; end
    [calBlade, calRadius] = calibrationSpot(C);
    blade = pick(opts.Blade, @() askNumber(C, "Blade for the mass", calBlade, @isBlade));
    radius = pick(opts.RadiusMm, @() askNumber(C, "Radius of the mass (mm)", calRadius, @isRadius));
    fprintf('\nStop the fan and wait until it stands still.\n');
    if pass == "check", fprintf('Take off the mass pass''s mass.\n'); end
    fprintf('Weigh about %s g and fix it on blade %d at %g mm with glue and tape. Guard on. Then start the fan.\n', ...
        num(planned), blade, radius);
    while true
        mass = askNumber(C, "Mass you fixed (g), then Enter once the fan is running", NaN, @(x) x > 0 && x < 20);
        if mass <= 3 * planned && mass >= planned / 3, return; end
        b = askLine(C, sprintf("%s g is far from the planned %s g. Type it again to confirm: ", num(mass), num(planned)));
        if str2double(b) == mass, return; end
        fprintf('Not confirmed.\n');
    end
end

function [blade, radius] = calibrationSpot(C)
    % Blade and radius of the last calibration in trajectory_log.csv (only read), as defaults.
    blade = 1;  radius = NaN;
    if ~isfile(C.TrajLog), return; end
    lines = readlines(C.TrajLog, "EmptyLineRule", "skip");
    cols = split(strip(lines(1)), ",")';
    iB = find(cols == "blade");  iR = find(cols == "radius_mm");  iRes = find(cols == "result");
    if isempty(iB) || isempty(iR) || isempty(iRes), return; end
    for k = numel(lines):-1:2
        f = strip(erase(split(lines(k), ","), '"'));
        if numel(f) >= iRes && f(iRes) == "calibration"
            radius = str2double(f(iR));
            if isfinite(str2double(f(iB))), blade = str2double(f(iB)); end
            return
        end
    end
end

% ==========================================
% WAIT FOR THE SPEED, RECORD, MEASURE
% ==========================================
function [C, status] = waitForSpeed(C, pass, target, holdFor, warm)
    % Ask for the speed, then wait until the tach has held it. status: "ok" or "skip".
    S = C.S;
    status = "ok";
    fprintf('\n--- %d RPM ---\nSet the fan to %d RPM by hand. Recording starts once the tach has held %d-%d RPM for %g s.\n', ...
        target, target, target - S.RpmTol, target + S.RpmTol, holdFor);
    if ~warm
        fprintf('(First speed of this session: %g s, so the fan warms up.)\n', holdFor);
    end
    if ~isempty(C.SpeedFcn), C.SpeedFcn(target); end
    while true
        try
            tach = openTach(C.cfg.TachPort, C.cfg.TachBaud);
        catch err
            fprintf(2, 'Could not open the tach: %s\n', err.message);
            tach = struct('Device', [], 'Name', "not connected", 'Buffer', '');
        end
        if isempty(tach.Device)
            fprintf(2, ['No tach: the speed cannot be set or checked, and runs without RPM are not used. Plug in ' ...
                'the ESP32 (COM3) and close any serial monitor.\n']);
            a = askLine(C, "Enter = try again, s = skip this speed, q = stop for now: ");
        else
            if C.cfg.TachPort == "auto", C.cfg.TachPort = tach.Name; end   % open it directly from now on
            [held, rpm, tach] = holdSpeed(tach, target, S.RpmTol, holdFor, S.MaxWaitSeconds);
            closeTach(tach);
            if held
                fprintf('Holding %.0f RPM.\n', rpm);
                return
            end
            if isnan(rpm)
                fprintf(2, 'The tach sent no readings. Is the fan turning?\n');
            else
                fprintf(2, 'The tach reads %.0f RPM, not %d-%d RPM.\n', rpm, target - S.RpmTol, target + S.RpmTol);
            end
            a = askLine(C, "Enter = keep waiting, s = skip this speed (e.g. the fan cannot reach it), q = stop for now: ");
        end
        if lower(a) == "q", stopHere(pass); end
        if lower(a) == "s", status = "skip"; return; end
    end
end

function [held, rpm, tach] = holdSpeed(tach, target, tol, holdFor, maxWait)
    % Wait until every tach reading has been within tol of target for holdFor seconds in a row.
    % Gives up after holdFor + maxWait seconds, or when Cancel is pressed on the progress window.
    held = false;  rpm = NaN;  since = NaN;
    try
        h = waitbar(0, 'Waiting for the speed', 'Name', sprintf('Set the fan to %d RPM', target), ...
            'CreateCancelBtn', @(src, ~) setappdata(ancestor(src, 'figure'), 'stop', true));
        setappdata(h, 'stop', false);
    catch
        h = [];
    end
    cleanup = onCleanup(@() deleteIfValid(h));
    t0 = tic;
    shown = -Inf;
    while toc(t0) < holdFor + maxWait
        pause(0.5);
        [r, tach] = readTach(tach);
        if ~isempty(r)
            rpm = r(end);
            if any(abs(r - target) > tol)
                since = NaN;                     % left the band: start the count again
            end
            if abs(r(end) - target) <= tol && isnan(since)
                since = toc(t0);
            end
        end
        steady = 0;
        if ~isnan(since), steady = toc(t0) - since; end
        if steady >= holdFor
            held = true;
            return
        end
        text = sprintf('Target %d RPM (+/- %d)    tach %s RPM    steady %.0f of %.0f s', target, tol, ...
            string(round(rpm)), steady, holdFor);
        if ~isempty(h)
            if ~isvalid(h) || getappdata(h, 'stop'), return; end
            waitbar(min(1, steady / holdFor), h, text);
        elseif toc(t0) - shown >= 10
            fprintf('  %s\n', text);
            shown = toc(t0);
        end
    end
end

function deleteIfValid(h)
    if ~isempty(h) && isvalid(h), delete(h); end
end

function [C, rec, hi, bad] = recordAt(C, pass, target, mass, blade, radius)
    % Record one run at this speed and measure its 1x. bad is "" for a usable run, or why not.
    S = C.S;
    cfg = C.cfg;
    cfg.FanId = S.FanId;
    if pass == "healthy"
        cfg.FailureMode = "healthy";
        cfg.Severity = 0;
        cfg.RunNotes = string(sprintf('sweep=healthy; rpm_set=%d; total_g=0', target));
    else
        cfg.FailureMode = "imbalance";
        cfg.Severity = 1;
        cfg.RunNotes = string(sprintf('sweep=%s; rpm_set=%d; added_g=%s; total_g=%s; radius_mm=%s; blade=%d', ...
            pass, target, num(mass), num(mass), num(radius), blade));
    end
    closeAcquisitionFigure(C);
    fprintf('%s  Recording %g s: %s, %s, severity %d, "%s"\n', string(datetime('now', 'Format', 'HH:mm')), ...
        S.Duration, cfg.FanId, cfg.FailureMode, cfg.Severity, cfg.RunNotes);
    hi = struct('Mg', NaN, 'MmS', NaN, 'Rpm', NaN, 'ShaftHz', NaN, 'Windows', 0, 'SpreadPct', NaN, ...
        'FromTach', false, 'DurationS', 0);
    try
        rec = C.Recorder(cfg);
    catch err
        fprintf(2, '\nThe recording failed: %s\n', err.message);
        rec = struct('RunId', "", 'Logged', false, 'Figure', []);
        bad = "the recording failed";
        return
    end
    m = C.Input;
    m('figure') = rec.Figure; %#ok<NASGU> (a handle: seen everywhere)
    try
        hi = vibration1x(rec.Stem, S.Sensor, S.Windows, target);
    catch err
        fprintf(2, 'Could not measure %s: %s\n', rec.RunId, err.message);
    end
    bad = "";
    if ~rec.Logged
        bad = "not listed in run_log.csv";
    elseif hi.DurationS < S.Duration - 1
        bad = sprintf("cut short at %.0f s", hi.DurationS);
    elseif ~hi.FromTach
        bad = "no RPM recorded";
    elseif isnan(hi.MmS)
        bad = "no 1x value";
    elseif abs(hi.Rpm - target) > S.AcceptTol
        bad = sprintf("speed %.0f RPM, more than %d from %d", hi.Rpm, S.AcceptTol, target);
    end
    if bad ~= ""
        fprintf(2, '\n%s cannot be used (%s), so it is marked discarded.\n', rec.RunId, bad);
    end
end

function report(C, pass, target, hi)
    S = C.S;
    fprintf('%d RPM (tach %.0f): %s 1x = %.1f mg = %.2f mm/s (%d windows, spread %.1f %%)\n', target, hi.Rpm, ...
        S.Sensor, hi.Mg, hi.MmS, hi.Windows, hi.SpreadPct);
    if hi.SpreadPct > 10
        fprintf(2, '  Unsteady: the windows differ by %.0f %%. Is the speed drifting, or the mass loose?\n', hi.SpreadPct);
    end
    if pass == "healthy", return; end
    T = readLog(C);
    H = T(T.pass == "healthy" & T.rpm_set == target & T.result == "ok", :);
    if height(H) == 0, return; end
    ratio = hi.MmS / H.accel_1x_mm_s(end);
    fprintf('  %.1f x the healthy reading at this speed (%.2f mm/s).\n', ratio, H.accel_1x_mm_s(end));
    if ratio < 3
        fprintf(2, ['  The mass barely shows above the fan''s own unbalance at %d RPM, so the speed correction ' ...
            'will be rough here.\n'], target);
    end
end

function nextStep(pass)
    switch pass
        case "healthy"
            fprintf('Next: recordSpeedSweep("mass"). It asks for the mass (about %s g) and where it goes.\n', num(0.4));
        case "mass"
            fprintf(['Next, optional: recordSpeedSweep("check"), with a second mass at six speeds. Otherwise stop ' ...
                'the fan and take the mass off.\n']);
        otherwise
            fprintf('Stop the fan and take the mass off. The sweep is complete.\n');
    end
end

% ==========================================
% STATUS AND PLOT
% ==========================================
function showStatus(C)
    S = C.S;
    T = readLog(C);
    fprintf('\nSpeed sweep in %s\n', C.Log);
    fprintf('  Pass      Planned  Recorded  Skipped  Left   Mass\n');
    next = "";
    for pass = ["healthy", "mass", "check"]
        plan = S.Speeds;
        if pass == "check", plan = S.CheckSpeeds; end
        P = T(T.pass == pass, :);
        got = unique(P.rpm_set(ismember(P.result, ["ok", "safety_stop"])));
        skipped = setdiff(unique(P.rpm_set(P.result == "skipped")), got);
        left = setdiff(plan, [got(:); skipped(:)]);
        stops = P.rpm_set(P.result == "safety_stop");
        if ~isempty(stops), left = left(left < min(stops)); end
        massText = "-";
        used = P(P.total_g > 0, :);
        if height(used) > 0
            massText = sprintf("%s g, blade %d, %g mm", num(used.total_g(end)), used.blade(end), used.radius_mm(end));
        end
        fprintf('  %-8s  %7d  %8d  %7d  %4d   %s\n', pass, numel(plan), numel(got), numel(skipped), numel(left), massText);
        if ~isempty(skipped)
            fprintf('            skipped: %s RPM\n', speedList(skipped));
        end
        if ~isempty(stops)
            fprintf('            safety limit reached at %d RPM: higher speeds left out\n', min(stops));
        end
        if next == "" && ~isempty(left) && pass ~= "check"
            next = pass;
        end
    end
    if next ~= ""
        fprintf('\nNext: recordSpeedSweep("%s")\n', next);
    end
    plotSweep(C, NaN);
end

function plotSweep(C, current)
    % 1x against speed for each pass, on a log scale: resonances show as peaks.
    try
        S = C.S;
        T = readLog(C);
        T = T(ismember(T.result, ["ok", "safety_stop"]), :);
        fig = findobj(groot, 'Type', 'figure', 'Tag', 'recordSpeedSweep');
        if isempty(fig)
            fig = figure('Tag', 'recordSpeedSweep', 'Name', 'Speed sweep', 'NumberTitle', 'off');
        end
        clf(fig);
        ax = axes(fig);
        hold(ax, 'on');
        for pass = ["healthy", "mass", "check"]
            P = sortrows(T(T.pass == pass, :), 'rpm_set');
            if height(P) == 0, continue; end
            name = pass;
            if pass ~= "healthy", name = sprintf("%s (%s g)", pass, num(P.total_g(end))); end
            plot(ax, P.rpm, P.accel_1x_mm_s, '-o', 'LineWidth', 1.5, 'DisplayName', name);
        end
        latest = T(T.rpm_set == current, :);
        if ~isnan(current) && height(latest) > 0
            plot(ax, latest.rpm(end), latest.accel_1x_mm_s(end), 'kx', 'MarkerSize', 12, 'LineWidth', 2, ...
                'DisplayName', 'last reading');
        end
        yline(ax, 4.5, 'r--', '4.5 mm/s', 'HandleVisibility', 'off');
        ax.YScale = 'log';
        xlim(ax, [min(S.Speeds) - 50, max(S.Speeds) + 50]);
        grid(ax, 'on');
        xlabel(ax, 'Fan speed (RPM, tach)');
        ylabel(ax, sprintf('%s 1x velocity (mm/s RMS)', S.Sensor));
        title(ax, 'Speed sweep: the same mass gives a different 1x at each speed');
        if height(T) > 0, legend(ax, 'Location', 'northwest', 'Interpreter', 'none'); end
        drawnow;
    catch err
        fprintf(2, 'Could not draw the sweep plot: %s\n', err.message);
    end
end

function closeAcquisitionFigure(C)
    m = C.Input;   % a handle, so the change is seen everywhere
    f = m('figure');
    if ~isempty(f) && all(isvalid(f)), close(f); end
    m('figure') = []; %#ok<NASGU>
end

% ==========================================
% DISCARDING A RUN
% ==========================================
function discardRunLog(C, runId, reason)
    % Relabel the run "discarded", keeping its old label in the notes, so the model leaves it
    % out ([runs] exclude_failure_modes in ml_model/config.toml). labelRun can undo it.
    if strlength(runId) == 0, return; end
    row = runLog("find", C.cfg.RunLog, runId);
    if isempty(row) || row.failure_mode == "discarded", return; end
    changes = struct('failure_mode', "discarded", 'severity', 0, ...
        'notes', "discarded (" + reason + "), was " + row.failure_mode + " severity " + row.severity + ": " + row.notes, ...
        'label_updated', string(datetime('now', 'Format', 'yyyy-MM-dd''T''HH:mm:ss')));
    withRetry(C, @() runLog("update", C.cfg.RunLog, runId, changes), C.cfg.RunLog);
    fprintf('%s is now labelled "discarded" in run_log.csv, so the model leaves it out.\n', runId);
end

% ==========================================
% SWEEP LOG: data/speed_sweep_log.csv, one row per recorded (or skipped) speed
% ==========================================
function [cols, types] = logColumns()
    cols = ["recorded_at", "run_id", "pass", "rpm_set", "rpm", "added_g", "total_g", "radius_mm", "blade", ...
        "sensor", "accel_1x_mg", "accel_1x_mm_s", "spread_pct", "result"];
    types = repmat("double", size(cols));
    types(ismember(cols, ["recorded_at", "run_id", "pass", "sensor", "result"])) = "string";
end

function row = logRow(pass, target, rec, hi, mass, radius, blade, sensor, result)
    % result: ok, safety_stop (kept, and the pass ends), discarded or skipped.
    runId = "";
    if ~isempty(rec), runId = rec.RunId; end
    if isempty(hi)
        hi = struct('Rpm', NaN, 'Mg', NaN, 'MmS', NaN, 'SpreadPct', NaN);
    end
    row = struct('recorded_at', string(datetime('now', 'Format', 'yyyy-MM-dd HH:mm')), ...
        'run_id', runId, 'pass', pass, 'rpm_set', target, 'rpm', hi.Rpm, 'added_g', mass, ...
        'total_g', mass, 'radius_mm', radius, 'blade', blade, 'sensor', sensor, 'accel_1x_mg', hi.Mg, ...
        'accel_1x_mm_s', hi.MmS, 'spread_pct', hi.SpreadPct, 'result', result);
end

function T = readLog(C)
    [cols, types] = logColumns();
    if ~isfile(C.Log)
        T = table('Size', [0 numel(cols)], 'VariableTypes', cellstr(types), 'VariableNames', cellstr(cols));
        return
    end
    lines = readlines(C.Log, "EmptyLineRule", "skip");
    if isempty(lines) || strtrim(lines(1)) ~= strjoin(cols, ",")
        error(['%s does not have the columns this script writes. Rename it (it is your log sheet: keep ' ...
            'it) and start again.'], C.Log);
    end
    o = delimitedTextImportOptions('NumVariables', numel(cols), 'VariableNames', cellstr(cols), ...
        'VariableTypes', cellstr(types), 'DataLines', [2 Inf], 'Delimiter', ',', ...
        'EmptyLineRule', 'skip', 'ExtraColumnsRule', 'ignore');
    o = setvaropts(o, cellstr(cols(types == "string")), 'QuoteRule', 'remove', 'WhitespaceRule', 'trim');
    T = readtable(C.Log, o);
    for c = cols(types == "string")
        T.(c)(ismissing(T.(c))) = "";
    end
end

function appendLog(C, row)
    T = readLog(C);
    T = [T; struct2table(row, 'AsArray', true)];
    writeLog(C, T);
end

function writeLog(C, T)
    [cols, types] = logColumns();
    text = strjoin(cols, ",") + newline;
    for i = 1:height(T)
        f = strings(1, numel(cols));
        for j = 1:numel(cols)
            v = T.(cols(j))(i);
            if types(j) == "string"
                f(j) = """" + replace(string(v), """", """""") + """";
            elseif ~isnan(v)
                f(j) = string(sprintf('%.6g', v));
            end
        end
        text = text + strjoin(f, ",") + newline;
    end
    withRetry(C, @() writeFile(C.Log, text), C.Log);
end

function writeFile(file, text)
    folder = fileparts(file);
    if ~isfolder(folder), mkdir(folder); end
    fid = fopen(file, 'w', 'n', 'UTF-8');
    if fid < 0, error('Could not write %s.', file); end
    c = onCleanup(@() fclose(fid));
    fwrite(fid, char(text), 'char');
end

function withRetry(C, fcn, file)
    % A log open in Excel cannot be written: ask to close it rather than lose the reading.
    while true
        try
            fcn();
            return
        catch err
            fprintf(2, '\nCould not write %s: %s\n', file, err.message);
            a = askLine(C, "Close it (e.g. in Excel), then Enter = try again, q = stop: ");
            if lower(a) == "q"
                error('recordSpeedSweep:quit', 'Stopped before %s was written. Check it before going on.', file);
            end
        end
    end
end

% ==========================================
% ASKING
% ==========================================
function a = askLine(C, prompt)
    % One typed answer, trimmed. In a rehearsal the answers come from opts.Answers.
    if C.Scripted
        m = C.Input;
        answers = m('answers');
        i = m('next') + 1;
        if i > numel(answers)
            error('recordSpeedSweep:quit', 'Rehearsal: no answers left, stopped here.');
        end
        m('next') = i; %#ok<NASGU>
        a = answers(i);
        fprintf('%s%s\n', prompt, a);
    else
        a = string(input(char(prompt), 's'));
    end
    a = strtrim(a);
end

function x = askNumber(C, label, default, valid)
    % A number, with Enter = default (if there is one). q stops.
    while true
        prompt = label;
        if ~isnan(default), prompt = prompt + " [" + num(default) + "]"; end
        a = askLine(C, prompt + ": ");
        if lower(a) == "q", error('recordSpeedSweep:quit', 'Stopped. Nothing was recorded.'); end
        if a == "" && ~isnan(default), x = default; return; end
        x = str2double(a);
        if isfinite(x) && valid(x), return; end
        fprintf('That is not a valid value.\n');
    end
end

function x = pick(given, askFcn)
    x = given;
    if isnan(x), x = askFcn(); end
end

function tf = isBlade(x)
    tf = x >= 1 && x == round(x) && x <= 99;
end

function tf = isRadius(x)
    tf = x > 0 && x < 500;
end

function stopHere(pass)
    % Leave the script; the top level prints the message. Everything recorded is already saved.
    error('recordSpeedSweep:quit', 'Stopped. Carry on with recordSpeedSweep("%s").', pass);
end

function s = speedList(v)
    s = strjoin(string(v(:)'), " ");
end

function s = num(x)
    % Compact number for notes and prompts: 0.42, 1.85, 12.35
    s = string(sprintf('%.4g', x));
end

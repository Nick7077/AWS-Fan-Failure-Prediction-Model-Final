function recordThermal(what, opts)
%RECORDTHERMAL Guided thermal session for the fault classifier: heated and healthy runs, alternated.
%   The fault classifier needs runs of the fan overheating (failure mode "thermal") and healthy runs
%   recorded the same way, in mixed order: on 2026-11-17 the fan got warmer with every run, so the
%   classifier learned the run order instead of the heat. This guides one session of a heater at a
%   marked distance from the running fan, alternated with healthy runs, and waits on the
%   thermocouples instead of the clock.
%
%   recordThermal            start a session, or carry on the last one if it is unfinished
%   recordThermal("new")     start a new session even if the last one is unfinished
%   recordThermal("status")  the sessions so far, and a plot of each run's temperature rise
%
%   The plan, one run per step (0 = healthy, heater off; 1 and 3 = heater at 18 and 12 in):
%     0 1 0 3 0 3 0 1 0
%   Before each step it asks you to place the heater (or take it away), then shows the
%   thermocouples until the step's condition holds, then records 120 s through the same code as
%   recordRun.m:
%     first run of a session   the fan's temperature steady (and at least 5 min of waiting)
%     heater runs              TC_B at least 2 C warmer than in the session's first healthy run,
%                              and steady
%     healthy runs after heat  TC_B back within 1 C of the session's first healthy run, and steady
%   Steady = changing less than 0.5 C/min over the last 3 min. Temperatures are TC_B's rise above
%   the ambient TC_C, as in the model's tc_rise features, in 10 s medians (which drop the EC fan's
%   spikes). The tach must also hold 1500 +/- 20 RPM for 30 s. If the condition does not hold within
%   45 min, or you close the thermocouple window, it asks: Enter = keep waiting, r = record now
%   anyway (noted settled=0), s = skip the step, q = stop. The same command carries on later.
%
%   Safety: the fan is rated for 50 C ambient air (R3G190-RD47-04 datasheet: -25 to 50 C). Above
%   S.MaxTempC on the fan's thermocouple (47 C, because the thermocouples can read 2-3 C low) it
%   beeps, says to move the heater back, and does not record.
%
%   Labels: fan01, "thermal" with the heater step's severity, or "healthy" severity 0. Notes:
%   thermal_session=<id>; step=<k>; heater_in=<distance>; heater=<what and its setting> (healthy
%   runs: heater=off). data/thermal_log.csv lists every step. A run that cannot be used (cut short,
%   no tach, speed more than 25 RPM off) is relabelled discarded and can be recorded again.
%
%   Options, as name-value pairs:
%     "Plan", severities      steps of a new session, e.g. [0 1 0 1 0]: 0-3, starting with 0
%     "Heater", text          the heater and its setting, instead of being asked
%     "HeaterIn", [d1 d2 d3]  heater distance (in) offered for severity 1, 2, 3 (default 18 15 12)
%     "MaxTempC", C           the fan thermocouple's limit (default 47)
%     "FanId", id             default "fan01"; never one with "_T" (the RUL model's histories)
%   For rehearsals without the rig (tests/rehearseThermal.m): "Answers" (what to type, in order),
%   "ConfigFcn" (changes daq_config's settings), "Recorder" (instead of acquireRun), "HeaterFcn"
%   (called with a step's severity once the heater is placed, 0 = heater off), "Duration",
%   "BlockSeconds", "SlopeSeconds", "SettleRate", "WarmupSeconds", "HoldSeconds",
%   "MaxWaitSeconds", "LivePlot".

arguments
    what (1,1) string = "run"
    opts.Plan (1,:) double = zeros(1, 0)
    opts.Heater (1,1) string = ""
    opts.HeaterIn (1,:) double = zeros(1, 0)
    opts.MaxTempC (1,1) double = NaN
    opts.FanId (1,1) string = ""
    opts.Answers (1,:) string = strings(1, 0)
    opts.ConfigFcn = []
    opts.Recorder = []
    opts.HeaterFcn = []
    opts.Duration (1,1) double = NaN
    opts.BlockSeconds (1,1) double = NaN
    opts.SlopeSeconds (1,1) double = NaN
    opts.SettleRate (1,1) double = NaN
    opts.WarmupSeconds (1,1) double = NaN
    opts.HoldSeconds (1,1) double = NaN
    opts.MaxWaitSeconds (1,1) double = NaN
    opts.LivePlot (1,1) logical = true
end

%% ---- Settings ----
S.FanId          = "fan01";                  % the physical fan: the same ID as its other runs
S.Plan           = [0 1 0 3 0 3 0 1 0];      % severity per step: 0 = healthy (heater off), 1-3 = heater
S.HeaterIn       = [18 15 12];               % heater distance from the fan (in) for severity 1, 2, 3
S.SpeedRpm       = 1500;                     % fan speed of every run (set by hand)
S.RpmTol         = 20;                       % the tach must hold within this of SpeedRpm ...
S.HoldSeconds    = 30;                       % ... for this long before recording
S.AcceptTol      = 25;                       % a run whose mean speed is further off is recorded again
                                             % (it would leave its 50 RPM band, [health] in config.toml)
S.Duration       = 120;                      % seconds recorded per step
S.FanTC          = "TC_B";                   % the thermocouple on the fan, facing the heater
S.BlockSeconds   = 10;                       % thermocouple readings are combined into medians this long
S.SlopeSeconds   = 180;                      % the rate of change is fitted over this long
S.SettleRate     = 0.5;                      % steady: changing less than this (C/min)
S.MinHeatRise    = 2;                        % a heater run needs the rise this far above the healthy level (C)
S.CoolTol        = 1;                        % a healthy run after heat waits until within this of it (C)
S.WarmupSeconds  = 300;                      % the first wait of each sitting lasts at least this long
S.MaxWaitSeconds = 2700;                     % then ask: keep waiting, record now, skip or stop
S.MaxTempC       = 47;                       % limit on the fan's thermocouple: the fan is rated for 50 C
                                             % ambient (R3G190-RD47-04 datasheet), and the thermocouples
                                             % can read 2-3 C low (no cold-junction sensor)
S.LivePlot       = true;                     % the thermocouple window while waiting, recordRun's while recording
% These must match recordTrajectory.m and [degradation] / [windows] in ml_model/config.toml. Here they
% only check that no mass was left on the impeller:
S.Sensor         = "AccelB";
S.Windows        = struct('LengthS', 5, 'StepS', 2.5, 'SkipStartS', 10, 'SkipEndS', 0.5);
S.OnsetMmS       = 0.8;

%% ---- Setup ----
root = fileparts(mfilename('fullpath'));
addpath(fullfile(root, 'lib'));
if opts.FanId ~= "", S.FanId = opts.FanId; end
if contains(S.FanId, "_T")
    error('recordThermal:usage', ['Fan ID %s contains "_T": the RUL model would take these runs for a ' ...
        'run-to-threshold history. Use a plain ID such as "fan01".'], S.FanId);
end
for name = ["Duration", "BlockSeconds", "SlopeSeconds", "SettleRate", "WarmupSeconds", "HoldSeconds", ...
        "MaxWaitSeconds", "MaxTempC"]
    if ~isnan(opts.(name)), S.(name) = opts.(name); end
end
if ~isempty(opts.HeaterIn)
    if numel(opts.HeaterIn) ~= 3 || any(~(opts.HeaterIn > 0))
        error('recordThermal:usage', 'Give "HeaterIn" as three distances in inches, for severity 1, 2 and 3.');
    end
    S.HeaterIn = opts.HeaterIn;
end
S.LivePlot = opts.LivePlot;
cfg = daq_config();
if ~isempty(opts.ConfigFcn), cfg = opts.ConfigFcn(cfg); end
cfg.OutputFolder = fullfile(cfg.DataFolder, 'runs');
cfg.Duration = S.Duration;
cfg.LivePlot = S.LivePlot;
cfg.AskRunLabels = false;            % the labels are filled in below
names = string({cfg.TC.Name});
if ~any(names == S.FanTC) || ~any(names == cfg.AmbientTC) || S.FanTC == cfg.AmbientTC
    error('recordThermal:usage', ['S.FanTC (%s) and the ambient thermocouple (%s, daq_config.m) must be two ' ...
        'of the thermocouples in daq_config.m: %s.'], S.FanTC, cfg.AmbientTC, strjoin(names, ", "));
end

C.S = S;
C.cfg = cfg;
C.Log = string(fullfile(cfg.DataFolder, 'thermal_log.csv'));
C.Recorder = @acquireRun;
if ~isempty(opts.Recorder), C.Recorder = opts.Recorder; end
C.HeaterFcn = opts.HeaterFcn;
% Typed answers come from the keyboard, or in order from opts.Answers in a rehearsal.
C.Input = containers.Map({'answers', 'next', 'figure'}, {opts.Answers, 0, []});
C.Scripted = ~isempty(opts.Answers);

w = lower(strtrim(what));
try
    switch w
        case {"run", ""}
            runSession(C, false, opts);
        case "new"
            runSession(C, true, opts);
        case "status"
            showStatus(C);
        otherwise
            error('recordThermal:usage', ['Use recordThermal to start or carry on a session, ' ...
                'recordThermal("new") for a new one, or recordThermal("status").']);
    end
catch err
    if err.identifier == "recordThermal:quit"
        fprintf('\n%s\n', err.message);
    else
        rethrow(err);
    end
end
end

% ==========================================
% ONE SESSION: the plan's steps, in order
% ==========================================
function runSession(C, forceNew, opts)
    S = C.S;
    T = readLog(C);
    [sess, plan, done] = lastSession(T);
    resume = false;
    if sess ~= "" && ~forceNew
        left = setdiff(1:numel(plan), done);
        if ~isempty(left)
            fprintf('\nThermal session %s is unfinished: %d of its %d steps left, from step %d (%s).\n', ...
                sess, numel(left), numel(plan), left(1), stepName(plan(left(1)), S));
            a = askLine(C, "Enter = carry on with it, n = start a new session, q = stop: ");
            if lower(a) == "q", error('recordThermal:quit', 'Stopped. Nothing was recorded.'); end
            resume = lower(a) ~= "n";
        end
    end
    if resume
        P = T(T.session == sess, :);
        heater = P.heater(end);
        location = P.fan_tc_location(end);
        base = sessionBase(P);
        if ~isempty(opts.Plan)
            fprintf('(The "Plan" option is for new sessions: this one keeps its own plan.)\n');
        end
    else
        plan = S.Plan;
        if ~isempty(opts.Plan), plan = opts.Plan; end
        checkPlan(plan);
        sess = string(datetime('now', 'Format', 'yyyy-MM-dd_HHmmss'));
        done = zeros(1, 0);
        base = NaN;
        lastHeater = "";
        lastLocation = "";
        if height(T) > 0
            lastHeater = T.heater(end);
            lastLocation = T.fan_tc_location(end);
        end
        fprintf('\n=== New thermal session %s ===\n', sess);
        heater = clean(opts.Heater);
        if heater == ""
            heater = askText(C, "What heats the fan, and its setting (for the notes, e.g. 1500 W space heater on high)", ...
                lastHeater);
        end
        location = fanTcLocation(C, lastLocation);
    end
    C.cfg = withLocation(C.cfg, S.FanTC, location);
    steps = setdiff(1:numel(plan), done);    % ascending
    introduce(C, sess, plan, steps, heater, location);

    first = true;
    n = numel(plan);
    for k = steps
        sev = plan(k);
        dist = NaN;
        if sev == 0
            fprintf('\n--- Step %d of %d: healthy (heater off) ---\n', k, n);
            if first
                fprintf(['Have the fan running at %d RPM with nothing on the impeller, the heater OFF and away ' ...
                    'from the fan, and %s in room air, away from where the heater blows.\n'], S.SpeedRpm, C.cfg.AmbientTC);
                askGo(C, "Press Enter when ready [q = stop]: ");
                heaterSet(C, 0);
            end
            kind = "cool";
            if isnan(base), kind = "warmup"; end
        else
            fprintf('\n--- Step %d of %d: heater, severity %d ---\n', k, n, sev);
            if first
                fprintf(['Have the fan running at %d RPM with nothing on the impeller, and %s in room air, away ' ...
                    'from where the heater blows.\n'], S.SpeedRpm, C.cfg.AmbientTC);
            end
            dist = askHeater(C, sev, heater);
            heaterSet(C, sev);
            kind = "heat";
        end
        minWait = 0;
        if first, minWait = S.WarmupSeconds; end
        first = false;

        while true                               % until this step is recorded or skipped
            [C, w] = waitSteady(C, k, n, kind, base, minWait);
            if w.Status == "skip"
                appendLog(C, logRow(C, sess, plan, k, [], [], w, dist, heater, location, base, "skipped"));
                fprintf('Step %d skipped.\n', k);
                break
            end
            [C, rec, r, bad] = recordStep(C, sess, k, sev, dist, heater, w);
            if bad == ""
                if kind == "warmup", base = r.Rise; end
                appendLog(C, logRow(C, sess, plan, k, rec, r, w, dist, heater, location, base, "ok"));
                report(C, sev, r, base, kind);
                break
            end
            appendLog(C, logRow(C, sess, plan, k, rec, r, w, dist, heater, location, base, "discarded"));
            discardRunLog(C, rec.RunId, bad);
            a = askLine(C, sprintf("Enter = record step %d again, s = skip it, q = stop for now: ", k));
            if lower(a) == "q", stopHere(); end
            if lower(a) == "s"
                appendLog(C, logRow(C, sess, plan, k, [], [], w, dist, heater, location, base, "skipped"));
                break
            end
            minWait = 0;
        end

        if sev > 0 && (k == n || plan(min(k + 1, n)) == 0)
            fprintf('\nSwitch the heater off and move it away from the fan. Leave the fan running.\n');
            askGo(C, "Press Enter once the heater is off and away [q = stop]: ");
            heaterSet(C, 0);
        end
    end
    finish(C, sess);
end

function checkPlan(plan)
    if isempty(plan) || any(~ismember(plan, 0:3)) || plan(1) ~= 0 || ~any(plan > 0)
        error('recordThermal:usage', ['A plan is one severity per step, 0-3 (0 = healthy, heater off), ' ...
            'starting with 0 and with at least one heater step, e.g. [0 1 0 3 0].']);
    end
end

function introduce(C, sess, plan, steps, heater, location)
    S = C.S;
    parts = strings(1, numel(plan));
    for i = 1:numel(plan), parts(i) = stepName(plan(i), S); end
    fprintf('\nThermal session %s, %d steps: %s\n', sess, numel(plan), strjoin(parts, ", "));
    if steps(1) > 1, fprintf('Carrying on from step %d.\n', steps(1)); end
    fprintf('Heater: %s.  %s: %s.  %s: room air.\n', heater, S.FanTC, location, C.cfg.AmbientTC);
    fprintf(['Each step waits on the thermocouples, then records %g s at %d RPM. Heating up and cooling ' ...
        'back can take\ntens of minutes per heater step: leave the fan running all session.\n'], S.Duration, S.SpeedRpm);
end

function s = stepName(sev, S)
    if sev == 0
        s = "healthy";
    else
        s = string(sprintf('heater %s in (severity %d)', num(S.HeaterIn(sev)), sev));
    end
end

function dist = askHeater(C, sev, heater)
    % Where the heater is for this step: the planned distance, or the one typed.
    S = C.S;
    d0 = S.HeaterIn(sev);
    fprintf(['Put the heater %s in from the fan (its mark for severity %d), aimed at the fan, set as before ' ...
        '(%s). Switch it on.\n'], num(d0), sev, heater);
    while true
        a = askLine(C, sprintf("Enter once it is on at %s in, or type the distance (in) it is at [q = stop]: ", num(d0)));
        if lower(a) == "q", stopHere(); end
        if a == "", dist = d0; return; end
        dist = str2double(a);
        if isfinite(dist) && dist > 0 && dist < 200, return; end
        fprintf('Type a distance in inches, e.g. 15.\n');
    end
end

function heaterSet(C, sev)
    % Rehearsals only: tell the pretend heater what the person at the rig has just done.
    if ~isempty(C.HeaterFcn), C.HeaterFcn(sev); end
end

function location = fanTcLocation(C, lastLocation)
    % Where the fan's thermocouple is: from daq_config.m, or asked (it goes into each run's _info.txt).
    S = C.S;
    names = string({C.cfg.TC.Name});
    location = strtrim(string(C.cfg.TC(names == S.FanTC).Location));
    if location ~= "" && lower(location) ~= "not recorded yet"
        return
    end
    fprintf(['Where %s is mounted is not in daq_config.m (its Location). It goes into every run''s _info.txt; ' ...
        'put it in daq_config.m too.\n'], S.FanTC);
    location = askText(C, sprintf("Where is %s on the fan (e.g. motor housing, heater side)", S.FanTC), lastLocation);
end

function cfg = withLocation(cfg, name, location)
    names = string({cfg.TC.Name});
    cfg.TC(names == name).Location = char(location);
end

function finish(C, sess)
    S = C.S;
    T = readLog(C);
    P = T(T.session == sess & T.result == "ok", :);
    fprintf('\nThermal session %s is finished: %d runs.\n', sess, height(P));
    fprintf('  Step  Run                         Label         %s rise (C)  Settled\n', S.FanTC);
    for i = 1:height(P)
        label = "healthy";
        if P.severity(i) > 0, label = "thermal " + P.severity(i); end
        settled = "yes";
        if P.settled(i) == 0, settled = "no"; end
        fprintf('  %4d  %-26s  %-12s  %13.1f  %s\n', P.step(i), P.run_id(i), label, P.rise_c(i), settled);
    end
    fprintf(['Switch the heater off if it is on. The runs are in data/run_log.csv (fan %s, thermal and healthy), ' ...
        'ready for\nthe fault classifier (ml_model/train_models.py).\n'], S.FanId);
    plotStatus(C);
end

% ==========================================
% WAIT ON THE THERMOCOUPLES AND THE TACH
% ==========================================
function [C, w] = waitSteady(C, k, n, kind, base, minWait)
    % Show the thermocouples and the tach until this step's condition holds. w.Status: "ok" (it
    % holds), "now" (record anyway) or "skip". kind: "warmup", "heat" or "cool".
    S = C.S;
    cfg = C.cfg;
    names = string({cfg.TC.Name});
    iF = find(names == S.FanTC, 1);
    iA = find(names == cfg.AmbientTC, 1);
    nT = numel(names);
    lo = S.SpeedRpm - S.RpmTol;
    hi = S.SpeedRpm + S.RpmTol;
    w = struct('Status', "ok", 'Settled', true, 'Rise', NaN, 'Slope', NaN, 'FanC', NaN, 'AmbC', NaN, ...
        'Rpm', NaN, 'WaitMin', 0);
    steady = sprintf('changing less than %.1f C/min over %s', S.SettleRate, durText(S.SlopeSeconds));
    switch kind
        case "warmup"
            goal = sprintf('the fan''s temperature to settle (%s)', steady);
        case "heat"
            if isnan(base)
                goal = sprintf('the heater to warm %s at least %.0f C above where it starts, and to settle (%s)', ...
                    S.FanTC, S.MinHeatRise, steady);
            else
                goal = sprintf('the heater to warm %s to at least %.1f C above %s, and to settle (%s)', ...
                    S.FanTC, base + S.MinHeatRise, cfg.AmbientTC, steady);
            end
        otherwise
            goal = sprintf(['the fan to cool back: %s at most %.1f C above %s (the session''s healthy level + ' ...
                '%.0f C), and settled (%s)'], S.FanTC, base + S.CoolTol, cfg.AmbientTC, S.CoolTol, steady);
    end
    fprintf('Waiting for %s,\nand the tach at %d-%d RPM for %.0f s.', goal, lo, hi, S.HoldSeconds);
    if minWait > 0, fprintf(' At least %s, so the fan warms up.', durText(minWait)); end
    if S.LivePlot, fprintf(' Close the thermocouple window to stop waiting early.'); end
    fprintf('\n');

    closeAcquisitionFigure(C);
    [C, tach] = openTachOrAsk(C);
    closeTachOnExit = onCleanup(@() closeTach(tach));
    [d, rate] = openTcSession(cfg);
    stopOnExit = onCleanup(@() stopQuietly(d));
    start(d, 'continuous');
    fig = monitorFigure(C);
    title1 = sprintf('Step %d of %d: waiting for %s', k, n, kind);

    t0 = tic;
    done = 0;
    raw = zeros(0, nT);
    rawT = zeros(0, 1);
    blockEnd = S.BlockSeconds;
    B = struct('t', zeros(0, 1), 'temp', zeros(0, nT), 'rise', zeros(0, 1));
    since = NaN;          % when the tach last came into the band
    lastRpm = NaN;
    lastPrint = -Inf;
    lastBeep = -Inf;
    askAt = S.MaxWaitSeconds;
    ambWarned = false;
    ref = base;           % the level a heater run must rise above
    while true
        pause(min(1, S.BlockSeconds / 2));
        el = toc(t0);
        % Thermocouples, converted as acquireRun.m does, combined into BlockSeconds medians.
        m = d.NumScansAvailable;
        if m > 0
            v = read(d, m, 'OutputFormat', 'Matrix');
            m = size(v, 1);
            raw = [raw; typeT_mV2degC(1000 * v, cfg.CjcTempC)]; %#ok<AGROW>
            rawT = [rawT; (done + (0:m-1)') / rate]; %#ok<AGROW>
            done = done + m;
        end
        newBlock = false;
        while ~isempty(rawT) && rawT(end) >= blockEnd
            in = rawT < blockEnd;
            if any(in)
                x = raw(in, :);
                B.t(end + 1, 1) = (blockEnd - S.BlockSeconds / 2) / 60;
                B.temp(end + 1, :) = median(x, 1, 'omitnan');
                B.rise(end + 1, 1) = median(x(:, iF) - x(:, iA), 'omitnan');
                newBlock = true;
            end
            raw = raw(~in, :);
            rawT = rawT(~in);
            blockEnd = blockEnd + S.BlockSeconds;
        end
        % Tach: every reading must stay in the band for HoldSeconds.
        [r, tach] = readTach(tach);
        if ~isempty(r)
            lastRpm = r(end);
            if any(abs(r - S.SpeedRpm) > S.RpmTol), since = NaN; end
            if abs(r(end) - S.SpeedRpm) <= S.RpmTol && isnan(since), since = el; end
        end
        if isempty(tach.Device), since = NaN; end
        heldFor = 0;
        if ~isnan(since), heldFor = el - since; end

        st = thermalState(B, iF, iA, S);
        if kind == "heat" && isnan(ref) && ~isempty(B.rise) && isfinite(B.rise(1))
            ref = B.rise(1);
        end
        why = strings(1, 0);
        if el < minWait
            why(end + 1) = sprintf("warm-up %s of %s", durText(el), durText(minWait)); %#ok<AGROW>
        end
        if isnan(st.Slope)
            why(end + 1) = sprintf("collecting %s of readings", durText(S.SlopeSeconds)); %#ok<AGROW>
        elseif ~(abs(st.Slope) <= S.SettleRate)
            why(end + 1) = sprintf("changing %+.2f C/min", st.Slope); %#ok<AGROW>
        end
        if kind == "cool" && ~(st.Rise <= base + S.CoolTol)
            why(end + 1) = sprintf("rise %.1f C, at most %.1f wanted", st.Rise, base + S.CoolTol); %#ok<AGROW>
        elseif kind == "heat" && ~(st.Rise >= ref + S.MinHeatRise)
            why(end + 1) = sprintf("rise %.1f C, at least %.1f wanted", st.Rise, ref + S.MinHeatRise); %#ok<AGROW>
        end
        if isempty(tach.Device)
            why(end + 1) = "no tach"; %#ok<AGROW>
        elseif heldFor < S.HoldSeconds
            why(end + 1) = sprintf("speed %s RPM (%d-%d for %.0f s)", rpmText(lastRpm), lo, hi, S.HoldSeconds); %#ok<AGROW>
        end
        hot = st.FanC > S.MaxTempC;
        if hot
            why(end + 1) = sprintf("%s above the %.0f C limit", S.FanTC, S.MaxTempC); %#ok<AGROW>
        end

        if isempty(why)
            fprintf('Ready after %.1f min: %s %.1f C, rise %.1f C (%+.2f C/min), %s RPM.\n', el / 60, S.FanTC, ...
                st.FanC, st.Rise, st.Slope, rpmText(lastRpm));
            break
        end
        if hot && el - lastBeep >= 30
            beep;
            fprintf(2, ['!!! %s reads %.1f C, above the %.0f C limit (the fan is rated for 50 C ambient). Move the ' ...
                'heater further away or turn it down. Nothing is recorded above the limit. !!!\n'], S.FanTC, st.FanC, S.MaxTempC);
            lastBeep = el;
        end
        if kind == "heat" && ~ambWarned && size(B.temp, 1) > 1 && B.temp(end, iA) - B.temp(1, iA) > 1.5
            fprintf(2, ['%s has warmed %.1f C since this step started: keep it out of the heater''s air, or the ' ...
                'rise above it will read low.\n'], cfg.AmbientTC, B.temp(end, iA) - B.temp(1, iA));
            ambWarned = true;
        end
        if newBlock && el - lastPrint >= 60
            fprintf('  %s  %s %s C, rise %s C (%s C/min), %s %s C, %s RPM | %s\n', ...
                string(datetime('now', 'Format', 'HH:mm')), S.FanTC, fmt1(st.FanC), fmt1(st.Rise), ...
                fmtSlope(st.Slope), cfg.AmbientTC, fmt1(st.AmbC), rpmText(lastRpm), strjoin(why, "; "));
            lastPrint = el;
        end
        if newBlock
            drawMonitor(fig, B, names, iF, iA, kind, base, ref, S, title1, strjoin(why, "; "));
        end

        closed = S.LivePlot && (isempty(fig) || ~isvalid(fig));
        if closed || el >= askAt
            if closed
                fprintf('\nThe thermocouple window was closed.\n');
            else
                fprintf('\nStill waiting after %s: %s.\n', durText(el), strjoin(why, "; "));
            end
            answer = "";
            while answer == ""
                a = lower(askLine(C, "Enter = keep waiting, r = record now anyway, s = skip this step, q = stop for now: "));
                if a == "q"
                    stopHere();
                elseif a == "s"
                    answer = "skip";
                elseif a == "r" && hot
                    fprintf('%s is above the %.0f C limit: move the heater back first.\n', S.FanTC, S.MaxTempC);
                elseif a == "r"
                    answer = "now";
                elseif a == ""
                    answer = "wait";
                end
            end
            if answer ~= "wait"
                w.Status = answer;
                w.Settled = false;
                break
            end
            askAt = toc(t0) + S.MaxWaitSeconds;
            if closed, fig = monitorFigure(C); end
        end
    end
    w.Rise = st.Rise;
    w.Slope = st.Slope;
    w.FanC = st.FanC;
    w.AmbC = st.AmbC;
    w.Rpm = lastRpm;
    w.WaitMin = toc(t0) / 60;
end

function st = thermalState(B, iF, iA, S)
    % The latest temperatures (median of the last 3 blocks) and the rise's rate of change (a line
    % through the last SlopeSeconds of blocks, C/min; NaN until there are that many).
    st = struct('Rise', NaN, 'Slope', NaN, 'FanC', NaN, 'AmbC', NaN);
    nb = numel(B.t);
    if nb == 0, return; end
    last = max(1, nb - 2):nb;
    st.Rise = median(B.rise(last), 'omitnan');
    st.FanC = median(B.temp(last, iF), 'omitnan');
    st.AmbC = median(B.temp(last, iA), 'omitnan');
    need = max(3, round(S.SlopeSeconds / S.BlockSeconds));
    if nb < need, return; end
    sel = nb - need + 1:nb;
    ok = isfinite(B.rise(sel));
    if nnz(ok) >= 0.8 * need
        p = polyfit(B.t(sel(ok)), B.rise(sel(ok)), 1);
        st.Slope = p(1);
    end
end

function [C, tach] = openTachOrAsk(C)
    % The tach is needed: the model leaves out runs without RPM.
    while true
        try
            tach = openTach(C.cfg.TachPort, C.cfg.TachBaud);
        catch err
            fprintf(2, 'Could not open the tach: %s\n', err.message);
            tach = struct('Device', [], 'Name', "not connected", 'Buffer', '');
        end
        if ~isempty(tach.Device)
            if C.cfg.TachPort == "auto", C.cfg.TachPort = tach.Name; end   % open it directly from now on
            return
        end
        fprintf(2, ['No tach: runs without RPM are not used. Plug in the ESP32 (COM3) and close any serial ' ...
            'monitor.\n']);
        a = askLine(C, "Enter = try again, q = stop for now: ");
        if lower(a) == "q", stopHere(); end
    end
end

function [d, rate] = openTcSession(cfg)
    % The thermocouple card only, set up as acquireRun.m's openSession does. Released when the
    % wait ends, so acquireRun can open it.
    d = daq('ni');
    d.Rate = cfg.TCRate;
    d.ErrorOccurredFcn = @(~, evt) fprintf(2, 'DAQ error: %s\n', evt.Error.message);
    for k = 1:numel(cfg.TC)
        c = cfg.TC(k);
        ch = addinput(d, c.Device, c.Channel, 'Voltage');
        ch.Name = c.Name;
        ch.TerminalConfig = 'Differential';
        ch.Range = c.Range;
    end
    rate = d.Rate;
end

function stopQuietly(d)
    try
        stop(d);
    catch
        % Nothing more can be done.
    end
end

function fig = monitorFigure(C)
    fig = [];
    if ~C.S.LivePlot, return; end
    fig = findobj(groot, 'Type', 'figure', 'Tag', 'recordThermalMonitor');
    if isempty(fig)
        fig = figure('Tag', 'recordThermalMonitor', 'Name', 'Thermocouples (close to stop waiting)', ...
            'NumberTitle', 'off');
    end
    clf(fig);
end

function drawMonitor(fig, B, names, iF, iA, kind, base, ref, S, title1, status)
    % Top: every thermocouple. Bottom: the fan's rise above ambient, with the step's target.
    if isempty(fig) || ~isvalid(fig) || isempty(B.t), return; end
    try
        clf(fig);
        tl = tiledlayout(fig, 2, 1);
        ax1 = nexttile(tl);
        plot(ax1, B.t, B.temp, '.-');
        yline(ax1, S.MaxTempC, 'r--', sprintf('limit %g', S.MaxTempC), 'HandleVisibility', 'off');
        legend(ax1, names, 'Interpreter', 'none', 'Location', 'northwest');
        ylabel(ax1, 'Temperature (deg C, 10 s medians)');
        grid(ax1, 'on');
        ax2 = nexttile(tl);
        plot(ax2, B.t, B.rise, 'k.-');
        if isfinite(base)
            yline(ax2, base, 'b:', 'healthy level');
        end
        if kind == "cool" && isfinite(base)
            yline(ax2, base + S.CoolTol, 'b--', 'at most');
        elseif kind == "heat" && isfinite(ref)
            yline(ax2, ref + S.MinHeatRise, 'r--', 'at least');
        end
        xlabel(ax2, 'Minutes waiting');
        ylabel(ax2, sprintf('%s - %s (deg C)', names(iF), names(iA)), 'Interpreter', 'none');
        grid(ax2, 'on');
        title(tl, sprintf('%s\n%s', title1, status), 'Interpreter', 'none');
        drawnow limitrate;
    catch
        % The window can be closed while it is drawn; the wait goes on.
    end
end

% ==========================================
% RECORD AND MEASURE
% ==========================================
function [C, rec, r, bad] = recordStep(C, sess, k, sev, dist, heater, w)
    % Record one run and measure its temperature rise. bad is "" for a usable run, or why not.
    S = C.S;
    cfg = C.cfg;
    cfg.FanId = S.FanId;
    notes = sprintf("thermal_session=%s; step=%d", sess, k);
    if sev > 0
        cfg.FailureMode = "thermal";
        cfg.Severity = sev;
        notes = notes + sprintf("; heater_in=%s; heater=%s", num(dist), heater);
    else
        cfg.FailureMode = "healthy";
        cfg.Severity = 0;
        notes = notes + "; heater=off";
    end
    if ~w.Settled, notes = notes + "; settled=0"; end
    cfg.RunNotes = notes;
    closeAcquisitionFigure(C);
    fprintf('%s  Recording %g s: %s, %s, severity %d, "%s"\n', string(datetime('now', 'Format', 'HH:mm')), ...
        S.Duration, cfg.FanId, cfg.FailureMode, cfg.Severity, cfg.RunNotes);
    r = struct('Rise', NaN, 'Drift', NaN, 'FanC', NaN, 'AmbC', NaN, 'MmS', NaN, 'Rpm', NaN);
    try
        rec = C.Recorder(cfg);
    catch err
        fprintf(2, '\nThe recording failed: %s\n', err.message);
        rec = struct('RunId', "", 'Logged', false, 'Figure', [], 'MeanRPM', NaN, 'DurationS', 0);
        bad = "the recording failed";
        return
    end
    m = C.Input;
    m('figure') = rec.Figure; %#ok<NASGU> (a handle: seen everywhere)
    r.Rpm = rec.MeanRPM;
    try
        [r.Rise, r.Drift, r.FanC, r.AmbC] = runTemperature(rec.Stem, S.FanTC, cfg.AmbientTC);
    catch err
        fprintf(2, 'Could not read the temperatures of %s: %s\n', rec.RunId, err.message);
    end
    try
        hi = vibration1x(rec.Stem, S.Sensor, S.Windows, S.SpeedRpm);
        r.MmS = hi.MmS;
    catch err
        fprintf(2, 'Could not measure %s 1x of %s: %s\n', S.Sensor, rec.RunId, err.message);
    end
    bad = "";
    if ~rec.Logged
        bad = "not listed in run_log.csv";
    elseif rec.DurationS < S.Duration - 1
        bad = sprintf("cut short at %.0f s", rec.DurationS);
    elseif isnan(rec.MeanRPM)
        bad = "no RPM recorded";
    elseif abs(rec.MeanRPM - S.SpeedRpm) > S.AcceptTol
        bad = sprintf("speed %.0f RPM, more than %d from %d", rec.MeanRPM, S.AcceptTol, S.SpeedRpm);
    elseif isnan(r.Rise)
        bad = "no temperature rise";
    end
    if bad ~= ""
        fprintf(2, '\n%s cannot be used (%s), so it is marked discarded.\n', rec.RunId, bad);
    end
end

function [rise, drift, fanC, ambC] = runTemperature(stem, fanTc, ambTc)
    % The run's median rise of fanTc above ambTc, how much it changed from the first to the last 20 s,
    % and the median of each thermocouple, from the run's _tc.csv.
    file = stem + "_tc.csv";
    fid = fopen(file, 'r');
    if fid < 0, error('Could not open %s.', file); end
    header = fgetl(fid);
    fclose(fid);
    cols = string(strsplit(strtrim(header), ','));
    iF = find(cols == fanTc + "_degC", 1);
    iA = find(cols == ambTc + "_degC", 1);
    if isempty(iF) || isempty(iA)
        error('%s has no %s_degC or %s_degC column.', file, fanTc, ambTc);
    end
    x = readmatrix(file, 'NumHeaderLines', 1);
    t = x(:, 1);
    dT = x(:, iF) - x(:, iA);
    rise = median(dT, 'omitnan');
    fanC = median(x(:, iF), 'omitnan');
    ambC = median(x(:, iA), 'omitnan');
    span = min(20, (t(end) - t(1)) / 3);
    drift = median(dT(t >= t(end) - span), 'omitnan') - median(dT(t <= t(1) + span), 'omitnan');
end

function report(C, sev, r, base, kind)
    S = C.S;
    fprintf('%s rise above %s %.1f C (%+.1f C during the run), %s %.1f C, %.0f RPM, %s 1x %s mm/s\n', ...
        S.FanTC, C.cfg.AmbientTC, r.Rise, r.Drift, S.FanTC, r.FanC, r.Rpm, S.Sensor, fmtNum(r.MmS, '%.2f'));
    if kind == "warmup"
        fprintf('  The session''s healthy level is %.1f C: heater runs must be warmer, later healthy runs within %g C of it.\n', ...
            base, S.CoolTol);
    elseif sev > 0 && isfinite(base)
        fprintf('  %.1f C above the session''s healthy level (%.1f C).\n', r.Rise - base, base);
    end
    if abs(r.Drift) > 2 * S.SettleRate * S.Duration / 60
        fprintf(2, '  The temperature was still changing during the run.\n');
    end
    if r.MmS > S.OnsetMmS
        fprintf(2, '  %s 1x is above the RUL model''s %.1f mm/s onset: is a mass still on the impeller?\n', ...
            S.Sensor, S.OnsetMmS);
    end
    if r.FanC > S.MaxTempC
        fprintf(2, '  %s reached %.1f C during the run, above the %.0f C limit: move the heater further away.\n', ...
            S.FanTC, r.FanC, S.MaxTempC);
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
% STATUS AND PLOT
% ==========================================
function showStatus(C)
    T = readLog(C);
    fprintf('\nThermal sessions in %s\n', C.Log);
    if height(T) == 0
        fprintf('  None yet. Start one with recordThermal.\n');
        return
    end
    fprintf('  Session            Steps  Recorded  Skipped  Left  Heater\n');
    for s = unique(T.session, 'stable')'
        P = T(T.session == s, :);
        plan = planOf(P);
        ok = unique(P.step(P.result == "ok"));
        skipped = setdiff(unique(P.step(P.result == "skipped")), ok);
        left = setdiff(1:numel(plan), [ok(:); skipped(:)]);
        fprintf('  %-17s  %5d  %8d  %7d  %4d  %s\n', s, numel(plan), numel(ok), numel(skipped), numel(left), P.heater(end));
    end
    K = T(T.result == "ok", :);
    counts = "healthy " + sum(K.severity == 0);
    for sev = 1:3
        if any(K.severity == sev), counts = counts + ", thermal severity " + sev + ": " + sum(K.severity == sev); end
    end
    fprintf('Runs recorded: %s\n', counts);
    [sess, plan, done] = lastSession(T);
    left = setdiff(1:numel(plan), done);
    if isempty(left)
        fprintf('\nNext: recordThermal starts a new session.\n');
    else
        fprintf('\nNext: recordThermal carries on session %s from step %d (%s).\n', sess, left(1), ...
            stepName(plan(left(1)), C.S));
    end
    plotStatus(C);
end

function plotStatus(C)
    % Each run's rise above ambient, in the order recorded, coloured by severity.
    try
        T = readLog(C);
        K = T(T.result == "ok", :);
        if height(K) == 0, return; end
        fig = findobj(groot, 'Type', 'figure', 'Tag', 'recordThermal');
        if isempty(fig)
            fig = figure('Tag', 'recordThermal', 'Name', 'Thermal sessions', 'NumberTitle', 'off');
        end
        clf(fig);
        ax = axes(fig);
        hold(ax, 'on');
        x = (1:height(K))';
        colors = [0 0.447 0.741; 0.929 0.694 0.125; 0.85 0.325 0.098; 0.635 0.078 0.184];
        for sev = 0:3
            sel = K.severity == sev;
            if ~any(sel), continue; end
            name = "healthy";
            if sev > 0, name = "thermal, severity " + sev; end
            plot(ax, x(sel), K.rise_c(sel), 'o', 'MarkerFaceColor', colors(sev + 1, :), 'MarkerEdgeColor', 'k', ...
                'MarkerSize', 8, 'DisplayName', name);
        end
        starts = find([true; K.session(2:end) ~= K.session(1:end-1)]);
        for s = reshape(starts(2:end), 1, [])   % (a scalar's 2:end is 1x0: transposed, a loop runs once)
            xline(ax, s - 0.5, 'k:', 'HandleVisibility', 'off');
        end
        xlabel(ax, 'Run, in the order recorded (dotted lines separate sessions)');
        ylabel(ax, sprintf('%s rise above %s (deg C, run median)', C.S.FanTC, C.cfg.AmbientTC), 'Interpreter', 'none');
        title(ax, 'Thermal sessions');
        legend(ax, 'Location', 'northwest');
        grid(ax, 'on');
        drawnow;
    catch err
        fprintf(2, 'Could not draw the thermal plot: %s\n', err.message);
    end
end

% ==========================================
% THERMAL LOG: data/thermal_log.csv, one row per recorded, discarded or skipped step
% ==========================================
function [cols, types] = logColumns()
    cols = ["recorded_at", "session", "plan", "step", "severity", "run_id", "heater_in", "heater", "fan_tc", ...
        "fan_tc_location", "rpm", "wait_min", "settled", "base_rise_c", "rise_c", "drift_c", "fan_c", ...
        "ambient_c", "accel_1x_mm_s", "result"];
    types = repmat("double", size(cols));
    types(ismember(cols, ["recorded_at", "session", "plan", "run_id", "heater", "fan_tc", "fan_tc_location", ...
        "result"])) = "string";
end

function row = logRow(C, sess, plan, k, rec, r, w, dist, heater, location, base, result)
    % result: ok, discarded or skipped.
    runId = "";
    if ~isempty(rec), runId = rec.RunId; end
    if isempty(r)
        r = struct('Rise', NaN, 'Drift', NaN, 'FanC', NaN, 'AmbC', NaN, 'MmS', NaN, 'Rpm', NaN);
    end
    row = struct('recorded_at', string(datetime('now', 'Format', 'yyyy-MM-dd HH:mm')), 'session', sess, ...
        'plan', strjoin(string(plan), " "), 'step', k, 'severity', plan(k), 'run_id', runId, ...
        'heater_in', dist, 'heater', heater, 'fan_tc', C.S.FanTC, 'fan_tc_location', location, ...
        'rpm', r.Rpm, 'wait_min', w.WaitMin, 'settled', double(w.Settled), 'base_rise_c', base, ...
        'rise_c', r.Rise, 'drift_c', r.Drift, 'fan_c', r.FanC, 'ambient_c', r.AmbC, ...
        'accel_1x_mm_s', r.MmS, 'result', result);
end

function [sess, plan, done] = lastSession(T)
    % The last session in the log, its plan, and the steps recorded or skipped.
    sess = "";
    plan = zeros(1, 0);
    done = zeros(1, 0);
    if height(T) == 0, return; end
    sess = T.session(end);
    P = T(T.session == sess, :);
    plan = planOf(P);
    done = unique(P.step(ismember(P.result, ["ok", "skipped"])))';
end

function plan = planOf(P)
    plan = str2double(split(strtrim(P.plan(1))))';
end

function base = sessionBase(P)
    b = P.base_rise_c(P.result == "ok" & isfinite(P.base_rise_c));
    base = NaN;
    if ~isempty(b), base = b(1); end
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
    % A log open in Excel cannot be written: ask to close it rather than lose the step.
    while true
        try
            fcn();
            return
        catch err
            fprintf(2, '\nCould not write %s: %s\n', file, err.message);
            a = askLine(C, "Close it (e.g. in Excel), then Enter = try again, q = stop: ");
            if lower(a) == "q"
                error('recordThermal:quit', 'Stopped before %s was written. Check it before going on.', file);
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
            error('recordThermal:quit', 'Rehearsal: no answers left, stopped here.');
        end
        m('next') = i; %#ok<NASGU>
        a = answers(i);
        fprintf('%s%s\n', prompt, a);
    else
        a = string(input(char(prompt), 's'));
    end
    a = strtrim(a);
end

function askGo(C, prompt)
    a = askLine(C, prompt);
    if lower(a) == "q", stopHere(); end
end

function t = askText(C, label, default)
    % A few words for the notes, with Enter = default (if there is one). q stops.
    while true
        prompt = label;
        if default ~= "", prompt = prompt + " [" + default + "]"; end
        a = askLine(C, prompt + ": ");
        if lower(a) == "q", error('recordThermal:quit', 'Stopped. Nothing was recorded.'); end
        if a == "" && default ~= "", t = default; return; end
        t = clean(a);
        if t ~= "", return; end
        fprintf('Type a few words.\n');
    end
end

function t = clean(text)
    % Text for the key=value notes and the log: no ; , = or quotes.
    t = regexprep(string(text), '[;,="]', ' ');
    t = strtrim(regexprep(t, '\s+', ' '));
end

function stopHere()
    % Leave the script; the top level prints the message. Everything recorded is already saved.
    error('recordThermal:quit', ['Stopped. Everything recorded is saved, and recordThermal carries on with the ' ...
        'steps left. Switch the heater off if it is on.']);
end

function s = num(x)
    % Compact number for notes and prompts: 18, 14.5
    s = string(sprintf('%.4g', x));
end

function s = fmt1(x)
    s = fmtNum(x, '%.1f');
end

function s = fmtNum(x, fmt)
    if isnan(x), s = "-"; else, s = string(sprintf(fmt, x)); end
end

function s = durText(seconds)
    % 30 s, 2.5 min, 45 min
    if seconds < 90
        s = string(sprintf('%.0f s', seconds));
    else
        s = string(sprintf('%.3g min', seconds / 60));
    end
end

function s = fmtSlope(x)
    if isnan(x), s = "-"; else, s = string(sprintf('%+.2f', x)); end
end

function s = rpmText(x)
    if isnan(x), s = "-"; else, s = string(round(x)); end
end

% ==========================================
% TYPE T THERMOCOUPLE CONVERSION (NIST ITS-90): the same as acquireRun.m's
% ==========================================
function T = typeT_mV2degC(mV, cjcTempC)
% Cold junction compensation: add the EMF the cold junction "subtracts"
c = [0 3.8748106364e-2 3.3292227880e-5 2.0618243404e-7 -2.1882256846e-9 ...
     1.0997880928e-11 -3.0815758772e-14 4.5479135290e-17 -2.7512901673e-20];
E = mV + polyval(fliplr(c), cjcTempC);

% Inverse polynomials: -200..0 C and 0..400 C
dNeg = [0 2.5949192e1 -2.1316967e-1 7.9018692e-1 4.2527777e-1 ...
        1.3304473e-1 2.0241446e-2 1.2668171e-3];
dPos = [0 2.592800e1 -7.602961e-1 4.637791e-2 -2.165394e-3 ...
        6.048144e-5 -7.293422e-7];
T = polyval(fliplr(dPos), E);
neg = E < 0;
T(neg) = polyval(fliplr(dNeg), E(neg));
T(E < -5.603 | E > 20.872) = NaN; % outside Type T range (open/unwired TC)
end

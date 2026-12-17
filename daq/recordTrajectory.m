function recordTrajectory(what, opts)
%RECORDTRAJECTORY Guided recording of the run-to-threshold imbalance histories (RUL model).
%   Follows the stepped plan in docs/rul_and_ml_methodology.docx and does the bookkeeping for you:
%
%   recordTrajectory("cal")   Calibration run fan01_cal: one weight W at the marked radius.
%                             Its AccelB 1x gives M_fail = W x 4.5 / reading (mm/s), the mass
%                             that takes the fan to the failure threshold.
%   recordTrajectory("T1")    History fan01_T1 (T1 to T5): step 0 healthy, then more mass at
%                             every step until AccelB 1x reaches 4.5 mm/s. Run it again to
%                             carry on where it stopped.
%   recordTrajectory          Where things stand: the calibration and every history so far.
%
%   For each step it shows the planned total mass and how much to add, asks for the mass you
%   weighed and fixed (type it once the fan is running again), waits 60 s while checking the
%   tach reads 1490-1520 RPM, and records 60 s through the same code as recordRun.m, with the fan
%   ID, failure mode, severity and key=value notes filled in (no dialogs). Then it prints
%   AccelB 1x in mg and mm/s against 4.5 mm/s, measured exactly as the model measures it, and
%   says whether to add the next mass or stop. If the .venv and a trained degradation model
%   exist (README), it then prints the model's RUL for the history so far (S.LiveRul).
%
%   At the mass prompt, r = redo the last step (its run is relabelled "discarded" in
%   run_log.csv, so the model leaves it out) and q = stop for now. Each step is saved as soon
%   as it is recorded, in data/trajectory_log.csv (the log sheet), so q, Ctrl+C or restarting
%   MATLAB loses nothing.
%
%   Options, as name-value pairs:
%     "MFail", g        mass to failure to use instead of the calibration (give "RadiusMm" too)
%     "Ratio", r        step ratio for a history after T5, e.g. recordTrajectory("T6", "Ratio", 1.4)
%     "Blade", b, "RadiusMm", mm    instead of being asked when a history starts
%   For rehearsals without the rig (see tests/rehearseTrajectory.m): "Answers" (what to type,
%   in order), "ConfigFcn" (changes daq_config's settings), "Recorder" (instead of
%   acquireRun), "SettleSeconds", "Duration".

arguments
    what (1,1) string = "status"
    opts.MFail (1,1) double = NaN
    opts.Ratio (1,1) double = NaN
    opts.Blade (1,1) double = NaN
    opts.RadiusMm (1,1) double = NaN
    opts.Answers (1,:) string = strings(1, 0)
    opts.ConfigFcn = []
    opts.Recorder = []
    opts.SettleSeconds (1,1) double = NaN
    opts.Duration (1,1) double = NaN
end

%% ---- Settings ----
S.FanBase       = "fan01";                  % fan IDs: fan01_cal, fan01_T1, ...
S.Ratios        = [1.3 1.6 1.2 1.45 1.8];   % T1..T5: each step adds this x the previous step's mass
S.FirstShare    = 0.05;                     % the first step is 5 % of M_fail
S.MinMassG      = 0.03;                     % the smallest mass you can make and weigh (solder wire cut
                                            % to length: 1.5 g at 60 mm read 7.9 mm/s, so M_fail ~ 0.85 g)
S.Duration      = 60;                       % seconds recorded per step
S.SettleSeconds = 60;                       % seconds to wait after restarting (power settles in 20-50 s)
S.SpeedRpm      = 1500;                     % test speed, the same for every history
S.RpmBand       = [1490 1520];              % the tach must read within this before recording
S.LivePlot      = true;                     % recordRun's live plot during each recording
S.LiveRul       = true;                     % after each step, print the RUL model's prediction for this
                                            % history (ml_model/predict_trajectory_rul.py --brief; needs .venv and a model)
% These must match [degradation] and [windows] in ml_model/config.toml:
S.Sensor        = "AccelB";
S.ThresholdMmS  = 4.5;                      % failure: a history ends at its first reading at or above this
S.OnsetMmS      = 0.8;                      % the model fits each history from its first reading at or above this
S.ModelRpmTol   = 50;                       % the model leaves out runs further than this from SpeedRpm
S.Windows       = struct('LengthS', 5, 'StepS', 2.5, 'SkipStartS', 10, 'SkipEndS', 0.5);
% Stop rules
S.SafetyMg      = 200;                      % above this, stop the fan at once
S.HealthyMaxMg  = 15;                       % step 0 above this: a mass is still on or something moved

%% ---- Setup ----
root = fileparts(mfilename('fullpath'));
addpath(fullfile(root, 'lib'));
if ~isnan(opts.SettleSeconds), S.SettleSeconds = opts.SettleSeconds; end
if ~isnan(opts.Duration), S.Duration = opts.Duration; end
cfg = daq_config();
if ~isempty(opts.ConfigFcn), cfg = opts.ConfigFcn(cfg); end
cfg.OutputFolder = fullfile(cfg.DataFolder, 'runs');
cfg.Duration = S.Duration;
cfg.LivePlot = S.LivePlot;
cfg.AskRunLabels = false;            % the labels are filled in below

C.S = S;
C.cfg = cfg;
C.Root = root;
C.Log = string(fullfile(cfg.DataFolder, 'trajectory_log.csv'));
C.Recorder = @acquireRun;
if ~isempty(opts.Recorder), C.Recorder = opts.Recorder; end
% Typed answers come from the keyboard, or in order from opts.Answers in a rehearsal.
C.Input = containers.Map({'answers', 'next', 'figure'}, {opts.Answers, 0, []});
C.Scripted = ~isempty(opts.Answers);

w = lower(strtrim(what));
try
    if w == "" || w == "status"
        showStatus(C);
    elseif any(w == ["cal", "calibrate", "calibration"])
        calibrate(C, opts);
    else
        tok = regexp(w, '^(?:.*_)?t?(\d+)$', 'tokens', 'once');
        if isempty(tok)
            error('recordTrajectory:usage', ['Use recordTrajectory("cal"), recordTrajectory("T1") ' ...
                '... ("T5"), or recordTrajectory for the status.']);
        end
        k = str2double(tok{1});
        ratio = opts.Ratio;
        if isnan(ratio)
            if k < 1 || k > numel(S.Ratios)
                error('recordTrajectory:usage', ['T%d has no ratio in the plan: give one, e.g. ' ...
                    'recordTrajectory("T%d", "Ratio", 1.4).'], k, k);
            end
            ratio = S.Ratios(k);
        end
        if ~(ratio > 1)
            error('recordTrajectory:usage', 'The step ratio must be above 1 (got %g).', ratio);
        end
        runHistory(C, k, ratio, opts);
    end
catch err
    if err.identifier == "recordTrajectory:quit"
        fprintf('\n%s\n', err.message);
    else
        rethrow(err);
    end
end
end

% ==========================================
% CALIBRATION: one weight -> mass to failure
% ==========================================
function calibrate(C, opts)
    S = C.S;
    fanId = S.FanBase + "_cal";
    T = readTrajLog(C);
    prev = T(T.result == "calibration", :);
    fprintf('\n=== Calibration run %s ===\n', fanId);
    fprintf(['One small wheel weight W at the marked radius. Its AccelB 1x reading v gives the mass that\n' ...
        'reaches the threshold: M_fail = W x %g mm/s / v (the same as W x 102 / A in mg at 1500 RPM).\n'], ...
        S.ThresholdMmS);
    blade = 1;  radius = NaN;
    if height(prev) > 0
        last = prev(end, :);
        blade = last.blade;  radius = last.radius_mm;
        fprintf('The last calibration (%s) gave M_fail = %.2f g at %g mm. A new one replaces it for new histories.\n', ...
            last.recorded_at, last.m_fail_g, last.radius_mm);
    end
    blade = pick(opts.Blade, @() askNumber(C, "Blade for the weight", blade, @isBlade));
    radius = pick(opts.RadiusMm, @() askNumber(C, "Radius of the marked spot (mm)", radius, @isRadius));

    fprintf(['\nStop the fan and wait until it stands still. Weigh one small wheel weight, then fix it on\n' ...
        'blade %d at %g mm with glue and tape. Guard on. Restart the fan at %d RPM.\n'], blade, radius, S.SpeedRpm);
    W = NaN;
    while true
        if isnan(W)
            W = askNumber(C, "Its mass W (g), then Enter once the fan is running [q = stop]", NaN, @(x) x > 0 && x < 100);
        end
        notes = sprintf('step=cal; added_g=%s; total_g=%s; radius_mm=%s; blade=%d', ...
            num(W), num(W), num(radius), blade);
        labels = struct('FanId', fanId, 'FailureMode', "imbalance", 'Severity', 1, 'Notes', string(notes));
        [C, rec, hi, bad] = recordStep(C, labels);
        if bad == "", break; end
        discardStep(C, rec.RunId, bad);
        fprintf('Recording the calibration again with the same weight.\n');
    end

    v = hi.MmS;
    mFail = W * S.ThresholdMmS / v;
    first = S.FirstShare * mFail;
    appendTrajLog(C, logRow(rec, hi, fanId, NaN, NaN, mFail, NaN, W, W, radius, blade, S.Sensor, "calibration"));
    fprintf('\nCalibration: W = %s g gave AccelB 1x = %.1f mg = %.2f mm/s at %.0f RPM\n', num(W), hi.Mg, v, hi.Rpm);
    fprintf('  M_fail = %s g x %g / %.2f = %.2f g at %g mm (%.2f x W)\n', num(W), S.ThresholdMmS, v, mFail, radius, mFail / W);
    fprintf('  First step = %.0f %% of M_fail = %.2f g\n', 100 * S.FirstShare, first);
    if hi.Mg > S.SafetyMg
        fprintf(2, '\n!!! %.0f mg is above the %d mg safety limit: STOP THE FAN NOW. !!!\n', hi.Mg, S.SafetyMg);
    end
    if v < 2 * S.OnsetMmS
        fprintf(2, ['  The weight raised 1x very little (healthy is about 0.4 mm/s). It may be cancelling the ' ...
            'fan''s own unbalance:\n  try another blade, or check the weight is still there, and calibrate again.\n']);
    end
    if first < S.MinMassG
        fprintf(2, ['  The first step (%.2f g) is below the %g g you can make and weigh. Move nearer the hub:\n' ...
            '  at about %.0f mm the first step is %g g. Calibrate again at the new radius.\n'], ...
            first, S.MinMassG, radius * first / S.MinMassG, S.MinMassG);
    end
    fprintf('\nStop the fan and remove the weight. Next: recordTrajectory("T1")\n');
    closeAcquisitionFigure(C);
end

% ==========================================
% ONE HISTORY: healthy, then growing mass until the threshold
% ==========================================
function runHistory(C, k, ratio, opts)
    S = C.S;
    fanId = S.FanBase + "_T" + k;
    handleOrphans(C, fanId);
    T = readTrajLog(C);
    H = keptRows(T, fanId);

    if height(H) == 0
        [mFail, radius, source] = massToFailure(T, opts);
        blade = pick(opts.Blade, @() askNumber(C, "Blade for this history", k, @isBlade));
        r = pick(opts.RadiusMm, @() askNumber(C, "Radius of the masses (mm)", radius, @isRadius));
        if r ~= radius
            source = source + sprintf(", scaled to %g mm (x %.3g)", r, radius / r);
            mFail = mFail * radius / r;   % imbalance grows with mass x radius
            radius = r;
        end
    else
        mFail = H.m_fail_g(end);  ratio = H.ratio(end);
        blade = H.blade(end);  radius = H.radius_mm(end);
        source = "as when this history started";
    end
    [totals, adds, expected] = schedule(mFail, ratio, S.FirstShare);

    fprintf('\n=== %s: each step adds %g x the previous step''s mass ===\n', fanId, ratio);
    fprintf('M_fail %.2f g (%s). Blade %d, radius %g mm, %d RPM.\n', mFail, source, blade, radius, S.SpeedRpm);
    fprintf('Planned masses (prepare them now; a step''s add = its total minus the total so far):\n');
    fprintf('  Step   Plan      Total g   Add g\n');
    fprintf('     0   healthy     0.00       -\n');
    for j = 1:expected + 1
        mark = "";
        if j == expected, mark = "   <- expected to reach " + S.ThresholdMmS + " mm/s"; end
        if j == expected + 1, mark = "   (spare: carry on until a reading reaches the threshold)"; end
        fprintf('  %4d   %4.0f %%   %8.2f  %6.2f%s\n', j, 100 * totals(j) / mFail, totals(j), adds(j), mark);
    end
    if height(H) == 0 && adds(1) < S.MinMassG
        fprintf(2, '  Step 1 (%.2f g) is below the %g g you can weigh: consider a radius nearer the hub.\n', ...
            adds(1), S.MinMassG);
    end
    if height(H) > 0
        fprintf('\nRecorded so far: %d step(s).\n', height(H));
        printHistory(H, S);
    end
    plotHistories(C, fanId);

    while true
        T = readTrajLog(C);
        H = keptRows(T, fanId);
        if height(H) > 0 && any(H.result(end) == ["threshold", "safety_stop"])
            fprintf('\n%s is complete: step %d reached %.2f mm/s.\n', fanId, H.step(end), H.accel_1x_mm_s(end));
            a = askLine(C, "Enter = leave, r = redo its last step: ");
            if lower(a) == "r"
                discardStep(C, H.run_id(end), "redone");
                continue
            end
            return
        end

        if height(H) == 0
            step = 0;  soFar = 0;
        else
            step = H.step(end) + 1;  soFar = H.total_g(end);
        end
        retry = T(T.fan_id == fanId & T.result == "discarded" & T.step == step, :);
        [added, redo] = askStepMass(C, fanId, step, soFar, totals, mFail, blade, radius, H, retry);
        if redo
            discardStep(C, H.run_id(end), "redone");
            continue
        end
        total = round(soFar + added, 4);

        notes = sprintf('step=%d; added_g=%s; total_g=%s; radius_mm=%s; blade=%d', ...
            step, num(added), num(total), num(radius), blade);
        labels = struct('FanId', fanId, 'FailureMode', "imbalance", 'Severity', 1, 'Notes', string(notes));
        if step == 0
            labels.FailureMode = "healthy";
            labels.Severity = 0;
        end
        [C, rec, hi, bad] = recordStep(C, labels);
        planned = 0;
        if step > 0, planned = totals(step); end
        if bad ~= ""
            appendTrajLog(C, logRow(rec, hi, fanId, step, ratio, mFail, planned, added, total, radius, blade, S.Sensor, "discarded"));
            discardRunLog(C, rec.RunId, bad);
            fprintf('Record step %d again.\n', step);
            continue
        end

        result = "ok";
        if step > 0 && hi.Mg > S.SafetyMg
            result = "safety_stop";
        elseif step > 0 && hi.MmS >= S.ThresholdMmS
            result = "threshold";
        end
        appendTrajLog(C, logRow(rec, hi, fanId, step, ratio, mFail, planned, added, total, radius, blade, S.Sensor, result));
        report(C, fanId, k, step, hi, H, result, expected);
        predictRul(C, fanId);
        plotHistories(C, fanId);

        if step == 0 && hi.Mg > S.HealthyMaxMg
            fprintf(2, ['\nStep 0 reads %.1f mg, above %d mg for a healthy fan: a mass is still on, or something ' ...
                'has shifted.\nFind it before going on.\n'], hi.Mg, S.HealthyMaxMg);
            a = askLine(C, "Enter = record step 0 again (this run is discarded), k = keep it anyway: ");
            if lower(a) ~= "k"
                discardStep(C, rec.RunId, "healthy reading too high");
            end
        end
    end
end

function [added, redo] = askStepMass(C, fanId, step, soFar, totals, mFail, blade, radius, H, retry)
    % The mass added at this step. No default, except the mass weighed for an attempt at this
    % step that was discarded: that mass is still on the fan.
    S = C.S;
    added = 0;  redo = false;
    redoText = "";
    if height(H) > 0, redoText = sprintf("r = redo step %d, ", H.step(end)); end
    if step == 0
        fprintf('\n--- %s step 0: healthy ---\nRemove every mass from the impeller. Restart the fan at %d RPM.\n', ...
            fanId, S.SpeedRpm);
        while true
            a = askLine(C, "Press Enter once the fan is running [" + redoText + "q = stop for now]: ");
            if a == "", return; end
            if lower(a) == "q", stopHere(fanId); end
            if lower(a) == "r" && height(H) > 0, redo = true; return; end
        end
    end
    planned = totals(step);
    add = planned - soFar;
    fprintf('\n--- %s step %d: planned total %.0f %% of M_fail = %.2f g (on the fan now: %.2f g) ---\n', ...
        fanId, step, 100 * planned / mFail, planned, soFar);
    if add < S.MinMassG / 2
        fprintf('The total is already near this step''s plan. Add a small mass (about %g g).\n', S.MinMassG);
        add = S.MinMassG;
    end
    fprintf(['Stop the fan and wait until it stands still. Weigh about %.2f g and fix it on blade %d at\n' ...
        '%g mm with glue and tape, with the masses already there. Restart the fan at %d RPM.\n'], ...
        add, blade, radius, S.SpeedRpm);
    def = NaN;
    if height(retry) > 0 && retry.added_g(end) > 0
        def = retry.added_g(end);
        fprintf('Step %d is being recorded again: Enter keeps the %s g weighed before.\n', step, num(def));
    end
    while true
        prompt = "Mass you added (g), then Enter once the fan is running [" + redoText + "q = stop for now]";
        if ~isnan(def), prompt = prompt + " [" + num(def) + "]"; end
        a = askLine(C, prompt + ": ");
        if lower(a) == "q", stopHere(fanId); end
        if lower(a) == "r" && height(H) > 0, redo = true; return; end
        if a == "" && ~isnan(def), added = def; return; end
        x = str2double(a);
        if ~(isfinite(x) && x > 0 && x < 100)
            fprintf('Type the mass in grams, e.g. 0.42.\n');
            continue
        end
        if x > 3 * add || x < add / 3
            b = askLine(C, sprintf("%s g is far from the planned %.2f g. Type it again to confirm: ", num(x), add));
            if str2double(b) ~= x
                fprintf('Not confirmed.\n');
                continue
            end
        end
        added = x;
        return
    end
end

function report(C, fanId, k, step, hi, H, result, expected)
    S = C.S;
    frac = hi.MmS / S.ThresholdMmS;
    nBar = 40;
    filled = min(nBar, round(frac * nBar));
    fprintf('\n%s step %d: %s 1x = %.1f mg = %.2f mm/s at %.0f RPM (%d windows, spread %.1f %%)\n', ...
        fanId, step, S.Sensor, hi.Mg, hi.MmS, hi.Rpm, hi.Windows, hi.SpreadPct);
    fprintf('  0 |%s%s| %g mm/s   %.0f %%\n', repmat('#', 1, filled), repmat('.', 1, nBar - filled), ...
        S.ThresholdMmS, 100 * frac);
    prev = H(H.step < step, :);
    if hi.SpreadPct > 10
        fprintf(2, '  Unsteady: the windows differ by %.0f %%. Is the speed drifting, or a mass loose?\n', hi.SpreadPct);
    end
    if step >= 2 && height(prev) > 0 && hi.MmS < 0.8 * prev.accel_1x_mm_s(end)
        fprintf(2, ['  Lower than step %d (%.2f -> %.2f mm/s). Masses add up, so 1x should grow: has a mass ' ...
            'moved,\n  or is it on another blade or radius? If this reading is wrong, type r at the next ' ...
            'prompt to redo this step.\n'], prev.step(end), prev.accel_1x_mm_s(end), hi.MmS);
    end
    if step > 0 && hi.MmS >= S.OnsetMmS && ~any(prev.accel_1x_mm_s >= S.OnsetMmS)
        fprintf('  First reading above the onset (%g mm/s): the model fits this history from here.\n', S.OnsetMmS);
    end
    switch result
        case "safety_stop"
            fprintf(2, '\n!!! %.0f mg is above the %d mg safety limit: STOP THE FAN NOW. !!!\n', hi.Mg, S.SafetyMg);
            fprintf('%s ends here (above %g mm/s at step %d).\n', fanId, S.ThresholdMmS, step);
            nextHistory(C, k);
        case "threshold"
            fprintf('\n*** %s reached %g mm/s at step %d (plan: step %d). This history is complete. ***\n', ...
                fanId, S.ThresholdMmS, step, expected);
            nextHistory(C, k);
        otherwise
            if step == 0
                if hi.Mg <= S.HealthyMaxMg
                    fprintf('  Healthy reading (below %d mg). Next: step 1.\n', S.HealthyMaxMg);
                end
            else
                fprintf('  Below %g mm/s: carry on with step %d.\n', S.ThresholdMmS, step + 1);
            end
    end
end

function predictRul(C, fanId)
    % The RUL model's prediction for this history from its runs so far, in one line: runs
    % ml_model/predict_trajectory_rul.py --brief with the project's .venv and the newest trained degradation
    % model. Only prints; a missing .venv or model, or any error, never stops the recording.
    if ~C.S.LiveRul, return; end
    repoRoot = fileparts(C.Root);
    py = fullfile(repoRoot, '.venv', 'Scripts', 'python.exe');
    if ~isfile(py)
        fprintf('RUL model: skipped (no .venv: see the README''s Python setup).\n');
        return
    end
    if isempty(dir(fullfile(repoRoot, 'ml_model', 'output', 'models', 'degradation_*.joblib')))
        fprintf('RUL model: skipped (no trained model: run train_models.py --task degradation first).\n');
        return
    end
    % cmd.exe: clear any Python settings MATLAB's own Python link may have left, so the .venv's
    % Python runs on its own packages; "&" because "set" fails when the variable was not set.
    cmd = sprintf(['set "PYTHONHOME=" & set "PYTHONPATH=" & set "PYTHONIOENCODING=utf-8" & ' ...
        'cd /d "%s" && ".venv\\Scripts\\python.exe" "ml_model\\predict_trajectory_rul.py" --fan %s --brief --data "%s" 2>&1'], ...
        repoRoot, fanId, C.cfg.DataFolder);
    try
        [status, out] = system(cmd);
        txt = strip(splitlines(string(out)));
        txt = txt(txt ~= "");
        if status == 0 && ~isempty(txt)
            fprintf('RUL model: %s\n', txt(end));
        elseif isempty(txt)
            fprintf('RUL model: no prediction (predict_trajectory_rul.py printed nothing, exit code %d).\n', status);
        else
            fprintf('RUL model: no prediction (%s)\n', txt(end));
        end
    catch err
        fprintf('RUL model: no prediction (%s)\n', err.message);
    end
end

function nextHistory(C, k)
    T = readTrajLog(C);
    done = unique(T.fan_id(any(T.result == ["threshold", "safety_stop"], 2)));
    fprintf('Stop the fan and remove every mass. Complete histories: %d (3 is the minimum for the model).\n', ...
        numel(done));
    if k < numel(C.S.Ratios)
        fprintf('Next: recordTrajectory("T%d"), on the next blade at the same radius.\n', k + 1);
    end
end

function [mFail, radius, source] = massToFailure(T, opts)
    if ~isnan(opts.MFail)
        if isnan(opts.RadiusMm)
            error('recordTrajectory:usage', ['Give the radius M_fail is for too, e.g. ' ...
                'recordTrajectory("T1", "MFail", 3.4, "RadiusMm", 80).']);
        end
        mFail = opts.MFail;
        radius = opts.RadiusMm;
        source = "given";
        return
    end
    cal = T(T.result == "calibration", :);
    if height(cal) == 0
        error('recordTrajectory:quit', ['No calibration yet. Run recordTrajectory("cal") first, or give ' ...
            'M_fail: recordTrajectory("T1", "MFail", 3.4, "RadiusMm", 80).']);
    end
    mFail = cal.m_fail_g(end);
    radius = cal.radius_mm(end);
    source = sprintf("calibration %s: %s g gave %.2f mm/s", cal.recorded_at(end), num(cal.added_g(end)), ...
        cal.accel_1x_mm_s(end));
end

function [totals, adds, expected] = schedule(mFail, ratio, firstShare)
    % Each step adds ratio x the previous step's mass; totals(j) is the planned total after step j.
    adds = firstShare * mFail * ratio .^ (0:59);
    totals = cumsum(adds);
    expected = find(totals >= mFail, 1);
end

% ==========================================
% SETTLE, RECORD, MEASURE
% ==========================================
function [C, rec, hi, bad] = recordStep(C, labels)
    % Wait out the settling with the speed checked, record one run and measure its 1x.
    % bad is "" for a usable run, or why the model could not use it.
    S = C.S;
    settleFor = S.SettleSeconds;
    while true
        C = settle(C, labels.FanId, settleFor);
        cfg = C.cfg;
        cfg.FanId = labels.FanId;
        cfg.FailureMode = labels.FailureMode;
        cfg.Severity = labels.Severity;
        cfg.RunNotes = labels.Notes;
        closeAcquisitionFigure(C);
        fprintf('\n%s  Recording %g s: %s, %s, severity %d, "%s"\n', string(datetime('now', 'Format', 'HH:mm')), ...
            S.Duration, labels.FanId, labels.FailureMode, labels.Severity, labels.Notes);
        try
            rec = C.Recorder(cfg);
        catch err
            fprintf(2, '\nThe recording failed: %s\n', err.message);
            a = askLine(C, ['Fix the problem, then Enter = record again (fan kept running), ' ...
                's = settle first (fan was restarted), q = stop for now: ']);
            if lower(a) == "q", stopHere(labels.FanId); end
            settleFor = min(5, S.SettleSeconds);   % still running: only check the speed
            if lower(a) == "s", settleFor = S.SettleSeconds; end
            continue
        end
        m = C.Input;
        m('figure') = rec.Figure; %#ok<NASGU> (a handle: seen everywhere)
        break
    end
    try
        hi = vibration1x(rec.Stem, S.Sensor, S.Windows, S.SpeedRpm);
    catch err
        fprintf(2, 'Could not measure %s: %s\n', rec.RunId, err.message);
        hi = struct('Mg', NaN, 'MmS', NaN, 'Rpm', NaN, 'ShaftHz', NaN, 'Windows', 0, 'SpreadPct', NaN, ...
            'FromTach', false, 'DurationS', 0);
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
    elseif abs(hi.Rpm - S.SpeedRpm) > S.ModelRpmTol
        bad = sprintf("speed %.0f RPM, more than %d from %d", hi.Rpm, S.ModelRpmTol, S.SpeedRpm);
    end
    if bad ~= ""
        fprintf(2, '\n%s cannot be used by the model (%s), so it is marked discarded.\n', rec.RunId, bad);
        if ~hi.FromTach && ~isnan(hi.MmS)
            fprintf('  (Without the tach the 1x is about %.1f mg = %.2f mm/s.)\n', hi.Mg, hi.MmS);
        end
    end
end

function C = settle(C, fanId, seconds)
    % Wait with the tach open, showing the speed, then check it is in the band.
    S = C.S;
    while true
        tach = openTach(C.cfg.TachPort, C.cfg.TachBaud);
        if ~isempty(tach.Device) && C.cfg.TachPort == "auto"
            C.cfg.TachPort = tach.Name;   % open the same port directly from now on
        end
        rpm = waitWithTach(tach, seconds);
        connected = ~isempty(tach.Device);
        closeTach(tach);

        if ~connected
            fprintf(2, ['\nNo tach: the model leaves out runs without RPM. Plug in the ESP32 (COM3) and close ' ...
                'any serial monitor.\n']);
            a = askLine(C, "Enter = check again, c = record anyway, q = stop for now: ");
        elseif isnan(rpm)
            fprintf(2, '\nThe tach is connected but sent no readings.\n');
            a = askLine(C, "Enter = check again, c = record anyway, q = stop for now: ");
        elseif rpm < S.RpmBand(1) || rpm > S.RpmBand(2)
            fprintf(2, '\nThe tach reads %.0f RPM, outside %d-%d. Adjust the fan speed.\n', ...
                rpm, S.RpmBand(1), S.RpmBand(2));
            a = askLine(C, "Enter = settle again, c = record anyway, q = stop for now: ");
            seconds = S.SettleSeconds;
        else
            fprintf('Fan at %.0f RPM.\n', rpm);
            return
        end
        if lower(a) == "q", stopHere(fanId); end
        if lower(a) == "c", return; end
    end
end

function rpm = waitWithTach(tach, seconds)
    % Count down, showing the latest RPM. Cancel on the progress window ends the wait early.
    rpm = NaN;
    fprintf('Settling for %g s (press Cancel on the progress window to record now)...\n', seconds);
    try
        h = waitbar(0, 'Settling', 'Name', 'Fan settling', ...
            'CreateCancelBtn', @(src, ~) setappdata(ancestor(src, 'figure'), 'skip', true));
        setappdata(h, 'skip', false);
    catch
        h = [];
    end
    cleanup = onCleanup(@() deleteIfValid(h));
    t0 = tic;
    while toc(t0) < seconds
        pause(min(0.5, max(0, seconds - toc(t0))));
        [r, tach] = readTach(tach);
        if ~isempty(r), rpm = r(end); end
        if ~isempty(h)
            if ~isvalid(h) || getappdata(h, 'skip'), break; end
            waitbar(min(1, toc(t0) / seconds), h, sprintf('%.0f s left     %s RPM', ...
                max(0, seconds - toc(t0)), string(rpm)));
        end
    end
    % One more look, so a short wait still gets a reading (the tach sends 5 per second).
    t1 = tic;
    while isnan(rpm) && ~isempty(tach.Device) && toc(t1) < 1.5
        pause(0.2);
        [r, tach] = readTach(tach);
        if ~isempty(r), rpm = r(end); end
    end
end

function deleteIfValid(h)
    if ~isempty(h) && isvalid(h), delete(h); end
end

function closeAcquisitionFigure(C)
    m = C.Input;   % a handle, so the change is seen everywhere
    f = m('figure');
    if ~isempty(f) && all(isvalid(f)), close(f); end
    m('figure') = []; %#ok<NASGU>
end

% ==========================================
% DISCARDING A RUN (redone steps, unusable runs)
% ==========================================
function discardStep(C, runId, reason)
    T = readTrajLog(C);
    T.result(T.run_id == runId) = "discarded";
    writeTrajLog(C, T);
    discardRunLog(C, runId, reason);
end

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

function handleOrphans(C, fanId)
    % Runs listed for this history in run_log.csv but not in trajectory_log.csv (recorded with
    % recordRun.m, or the script stopped before logging them) would count as extra steps.
    rows = runLog("all", C.cfg.RunLog);
    if isempty(rows), return; end
    rows = rows([rows.fan_id] == fanId & [rows.failure_mode] ~= "discarded");
    if isempty(rows), return; end
    T = readTrajLog(C);
    for r = rows(~ismember([rows.run_id], T.run_id))
        fprintf(2, ['\n%s is listed for %s in run_log.csv but not in trajectory_log.csv\n' ...
            '(notes: "%s"). The model would count it as an extra step.\n'], r.run_id, fanId, r.notes);
        a = askLine(C, "Mark it discarded so the model leaves it out? [Y/n]: ");
        if lower(a) ~= "n"
            discardRunLog(C, r.run_id, "not in trajectory_log.csv");
        end
    end
end

% ==========================================
% TRAJECTORY LOG: data/trajectory_log.csv, one row per recorded step
% ==========================================
function [cols, types] = logColumns()
    cols = ["recorded_at", "run_id", "fan_id", "step", "ratio", "m_fail_g", "planned_total_g", ...
        "added_g", "total_g", "radius_mm", "blade", "sensor", "rpm", "accel_1x_mg", "accel_1x_mm_s", ...
        "spread_pct", "result"];
    types = repmat("double", size(cols));
    types(ismember(cols, ["recorded_at", "run_id", "fan_id", "sensor", "result"])) = "string";
end

function row = logRow(rec, hi, fanId, step, ratio, mFail, planned, added, total, radius, blade, sensor, result)
    row = struct('recorded_at', string(datetime('now', 'Format', 'yyyy-MM-dd HH:mm')), ...
        'run_id', rec.RunId, 'fan_id', fanId, 'step', step, 'ratio', ratio, 'm_fail_g', mFail, ...
        'planned_total_g', planned, 'added_g', added, 'total_g', total, 'radius_mm', radius, ...
        'blade', blade, 'sensor', sensor, 'rpm', hi.Rpm, 'accel_1x_mg', hi.Mg, ...
        'accel_1x_mm_s', hi.MmS, 'spread_pct', hi.SpreadPct, 'result', result);
end

function T = readTrajLog(C)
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

function appendTrajLog(C, row)
    T = readTrajLog(C);
    T = [T; struct2table(row, 'AsArray', true)];
    writeTrajLog(C, T);
end

function writeTrajLog(C, T)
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
                error('recordTrajectory:quit', 'Stopped before %s was written. Check it before going on.', file);
            end
        end
    end
end

function H = keptRows(T, fanId)
    H = T(T.fan_id == fanId & T.result ~= "discarded", :);
    H = sortrows(H, 'step');
end

% ==========================================
% STATUS AND PLOT
% ==========================================
function showStatus(C)
    S = C.S;
    T = readTrajLog(C);
    fprintf('\nRun-to-threshold histories in %s\n', C.Log);
    cal = T(T.result == "calibration", :);
    if height(cal) == 0
        fprintf('Calibration: not done yet. Start with recordTrajectory("cal").\n');
    else
        c = cal(end, :);
        fprintf('Calibration (%s): W = %s g on blade %d at %g mm gave %.1f mg = %.2f mm/s, M_fail = %.2f g\n', ...
            c.recorded_at, num(c.added_g), c.blade, c.radius_mm, c.accel_1x_mg, c.accel_1x_mm_s, c.m_fail_g);
    end
    fprintf('\n  History      Ratio  Steps  Total g  Last mm/s  State\n');
    ids = unique(T.fan_id(startsWith(T.fan_id, S.FanBase + "_T")));
    n = max([numel(S.Ratios); str2double(extractAfter(ids(:), S.FanBase + "_T"))]);   % T6 and later too
    complete = 0;
    for k = 1:n
        fanId = S.FanBase + "_T" + k;
        H = keptRows(T, fanId);
        if height(H) == 0
            fprintf('  %-11s  %5s  %5s  %7s  %9s  not started\n', fanId, ratioText(S, k), "-", "-", "-");
            continue
        end
        if any(H.result(end) == ["threshold", "safety_stop"])
            state = sprintf("complete at step %d", H.step(end));
            complete = complete + 1;
        else
            state = sprintf("in progress: next is step %d", H.step(end) + 1);
        end
        fprintf('  %-11s  %5g  %5d  %7.2f  %9.2f  %s\n', fanId, H.ratio(end), height(H), H.total_g(end), ...
            H.accel_1x_mm_s(end), state);
    end
    nDiscarded = nnz(T.result == "discarded");
    fprintf('\nComplete: %d (the model needs at least 3). Steps recorded again: %d.\n', complete, nDiscarded);
end

function s = ratioText(S, k)
    s = "-";
    if k <= numel(S.Ratios), s = string(S.Ratios(k)); end
end

function printHistory(H, S)
    fprintf('  Step  Total g  %s 1x mg   mm/s    RPM\n', S.Sensor);
    for i = 1:height(H)
        fprintf('  %4d  %7.2f  %10.1f  %5.2f  %5.0f\n', H.step(i), H.total_g(i), H.accel_1x_mg(i), ...
            H.accel_1x_mm_s(i), H.rpm(i));
    end
end

function plotHistories(C, current)
    % Every history so far, on a log scale (exponential growth is a straight line).
    try
        S = C.S;
        T = readTrajLog(C);
        T = T(startsWith(T.fan_id, S.FanBase + "_T") & T.result ~= "discarded", :);
        fig = findobj(groot, 'Type', 'figure', 'Tag', 'recordTrajectory');
        if isempty(fig)
            fig = figure('Tag', 'recordTrajectory', 'Name', 'Run-to-threshold histories', 'NumberTitle', 'off');
        end
        clf(fig);
        ax = axes(fig);
        hold(ax, 'on');
        for id = unique(T.fan_id, 'stable')'
            H = sortrows(T(T.fan_id == id, :), 'step');
            if id == current
                plot(ax, H.step, H.accel_1x_mm_s, '-o', 'LineWidth', 2, 'DisplayName', id);
            else
                plot(ax, H.step, H.accel_1x_mm_s, '-', 'LineWidth', 0.8, 'DisplayName', id);
            end
        end
        yline(ax, S.ThresholdMmS, 'r--', sprintf('failure %g mm/s', S.ThresholdMmS), 'HandleVisibility', 'off');
        yline(ax, S.OnsetMmS, 'k:', sprintf('onset %g mm/s', S.OnsetMmS), 'HandleVisibility', 'off');
        ax.YScale = 'log';
        grid(ax, 'on');
        xlabel(ax, 'Step');
        ylabel(ax, sprintf('%s 1x velocity (mm/s RMS)', S.Sensor));
        title(ax, sprintf('Run-to-threshold histories (%s in bold)', current), 'Interpreter', 'none');
        if height(T) > 0, legend(ax, 'Location', 'northwest', 'Interpreter', 'none'); end
        drawnow;
    catch err
        fprintf(2, 'Could not draw the history plot: %s\n', err.message);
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
            error('recordTrajectory:quit', 'Rehearsal: no answers left, stopped here.');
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
        if lower(a) == "q", error('recordTrajectory:quit', 'Stopped. Nothing was recorded for this step.'); end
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

function stopHere(fanId)
    % Leave the script; the top level prints the message. Everything recorded is already saved.
    short = regexp(fanId, '(T\d+|cal)$', 'match', 'once');
    error('recordTrajectory:quit', 'Stopped. Carry on with recordTrajectory("%s").', short);
end

function s = num(x)
    % Compact number for notes and prompts: 0.42, 1.85, 12.35
    s = string(sprintf('%.4g', x));
end

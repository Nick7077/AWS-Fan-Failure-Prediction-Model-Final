function result = acquireRun(cfg)
%ACQUIRERUN Record one run from every sensor and list it in data/run_log.csv.
%   result = acquireRun(cfg) records cfg.Duration seconds with the settings in cfg
%   (daq_config() plus the run settings and labels set in recordRun.m) and returns:
%     RunId      e.g. "TestRun_2026-11-20_101500"
%     Stem       the run's files without their ending: Stem + "_accel.csv", "_info.txt", ...
%     DurationS  seconds of accelerometer data saved
%     MeanRPM    mean tach reading (NaN without the tach), MeanW mean power (W)
%     Tach       the tach's port, or "not connected"
%     Logged     true if the run was added to data/run_log.csv
%     Figure     the live plot window (empty if LivePlot is false)
%     FanId, FailureMode, Severity, Notes   the labels as recorded
%   recordRun.m (one run, labels from dialogs) and recordTrajectory.m (guided run-to-threshold
%   histories) both record through this, so their files are identical. recordRun.m describes
%   the files and how the signals are sampled.
    if isinf(cfg.Duration) && ~cfg.LivePlot
        error('Duration = Inf requires LivePlot = true (close the plot window to stop).');
    end

    % ---------------- Labels, checked before anything is connected ----------------
    if cfg.AskRunLabels
        cfg = askRunLabels(cfg);
    end
    cfg = checkRunLabels(cfg);
    fprintf('Run label: %s, severity %d (%s), %s\n', strjoin(cfg.FailureMode, ' + '), ...
        cfg.Severity, cfg.SeverityLevels(cfg.Severity + 1), cfg.FanId);

    % ---------------- Connect to the meter first, so a problem stops the run early ----------------
    meter = openMeter(cfg);
    closeMeterOnExit = onCleanup(@() closeMeter(meter));
    fprintf('Connected to %s: %s\n', meter.Name, meter.Idn);
    % A first read also lets the driver settle on combined or per-item queries now,
    % rather than losing time to a failed query while the DAQ is running.
    [firstReading, firstStatus] = readMeter(meter);
    if firstStatus == "query_failed"
        error('The power meter did not answer its first query, so the run was not started.');
    end
    fprintf('First meter reading: %s  %s\n', meterText(meter.Items, firstReading), firstStatus);

    % ---------------- Fan tach (ESP32 over USB) ----------------
    tach = openTach(cfg.TachPort, cfg.TachBaud);
    closeTachOnExit = onCleanup(@() closeTach(tach));

    % ---------------- Configure hardware ----------------
    nA = numel(cfg.Accel);
    nT = numel(cfg.TC);
    over = cfg.AccelOversample;
    if over < 1 || over ~= round(over)
        error('AccelOversample must be a whole number, 1 or more.');
    end
    [dA, rawRate] = openSession(cfg.Accel, cfg.AccelRate * over);   % rate at the card
    rateA = rawRate / over;                                         % rate that is saved
    dec = makeDecimator(over);
    [dT, rateT] = openSession(cfg.TC, cfg.TCRate);
    sens = [cfg.Accel.Sensitivity];
    bias = [cfg.Accel.ZeroG];
    aNames = string({cfg.Accel.Name});
    tNames = string({cfg.TC.Name});

    % ---------------- Prepare output files ----------------
    if ~isfolder(cfg.OutputFolder), mkdir(cfg.OutputFolder); end
    startTime = datetime('now', 'Format', 'yyyy-MM-dd_HHmmss');
    runId = "TestRun_" + string(startTime);
    startTime.Format = 'yyyy-MM-dd''T''HH:mm:ss';
    stem = fullfile(cfg.OutputFolder, runId);
    accelFile = stem + "_accel.csv";
    tcFile = stem + "_tc.csv";
    powerFile = stem + "_power.csv";

    fid = fopen(accelFile, 'w');
    if fid < 0, error('Could not open %s for writing.', accelFile); end
    closeAccelFile = onCleanup(@() fclose(fid));
    fprintf(fid, '%s\n', strjoin(["Time_s", aNames + "_g", aNames + "_V"], ','));
    fmt = ['%.11g', repmat(',%.6g', 1, 2 * nA), '\n'];

    tid = fopen(tcFile, 'w');
    if tid < 0, error('Could not open %s for writing.', tcFile); end
    closeTcFile = onCleanup(@() fclose(tid));
    fprintf(tid, '%s\n', strjoin(["Time_s", tNames + "_degC", tNames + "_V"], ','));
    tcFmt = ['%.11g', repmat(',%.6g', 1, 2 * nT), '\n'];

    pid = fopen(powerFile, 'w');
    if pid < 0, error('Could not open %s for writing.', powerFile); end
    closePowerFile = onCleanup(@() fclose(pid));
    fprintf(pid, '%s\n', strjoin(["timestamp", "elapsed_s", meter.Items, "status"], ','));

    % RPM: elapsed_s is PC time since the trigger when each reading is estimated to have
    % been sent (readings arrive 5 per second and are read in batches).
    rpmFile = stem + "_rpm.csv";
    rid = -1;
    if ~isempty(tach.Device)
        rid = fopen(rpmFile, 'w');
        if rid < 0, error('Could not open %s for writing.', rpmFile); end
        closeRpmFile = onCleanup(@() fclose(rid));
        fprintf(rid, 'elapsed_s,RPM\n');
    end

    writeMetadata(stem + "_info.txt", cfg, rateA, rawRate, rateT, meter, tach.Name);

    % ---------------- Live plot ----------------
    fig = gobjects(0);
    if cfg.LivePlot
        fig = figure('Name', 'NI1082 acquisition (close to stop)', 'NumberTitle', 'off');
        tl = tiledlayout(fig, 2, 1);
        axA = nexttile(tl);
        hAccel = plot(axA, NaN, NaN(1, nA));
        xlabel(axA, 'Time (s)'); ylabel(axA, 'Acceleration (g)'); grid(axA, 'on');
        legend(axA, aNames, 'Interpreter', 'none', 'Location', 'northeast');
        axT = nexttile(tl);
        hTC = plot(axT, NaN, NaN(1, nT), '.-');
        xlabel(axT, 'Time (s)'); ylabel(axT, 'Temperature (\circC)'); grid(axT, 'on');
        legend(axT, tNames, 'Interpreter', 'none', 'Location', 'northeast');
        drawnow;   % the first draw is slow, so do it before sampling starts
    end

    % ---------------- Acquire ----------------
    % chunk, totalScans, scansDone and the backlog count scans at the card (rawRate).
    % savedDone counts the scans written to the file (rateA).
    chunk = max(1, round(cfg.ChunkSeconds * rawRate));
    if isinf(cfg.Duration)
        totalScans = Inf;
        fprintf('Recording until the plot window is closed\n');
    else
        totalScans = round(cfg.Duration * rawRate);
        fprintf('Recording %g s\n', cfg.Duration);
    end
    tcMax = round(cfg.Duration * rateT);   % limit on thermocouple scans, Inf if open-ended
    fprintf(['  Accelerometers: %g S/s (sampled at %g S/s)  %s\n  Thermocouples:  %g S/s  %s\n' ...
        '  Power:          %s\n'], rateA, rawRate, accelFile, rateT, tcFile, powerFile);
    if rid > 0
        fprintf('  RPM:            %s\n', rpmFile);
    else
        fprintf('  RPM:            not recorded (tach %s)\n', tach.Name);
    end

    [~, tach] = readTach(tach);   % discard readings sent before the run starts
    start(dA, 'continuous');
    stopAccel = onCleanup(@() stop(dA));
    start(dT, 'continuous');
    stopTC = onCleanup(@() stop(dT));

    scansDone = 0;
    savedDone = 0;
    lastScan = zeros(0, nA);
    tcDone = 0;
    triggerTime = NaN;   % accelerometer trigger time, set by the first read
    tcOffset = NaN;      % seconds from the accelerometer trigger to the thermocouple trigger
    tcWindow = 30;      % seconds of thermocouple history on the plot
    tcPlotT = zeros(0, 1);
    tcPlotY = zeros(0, nT);
    maxBacklog = 0;
    meterRows = 0;
    meterSkipped = 0;
    meterFailed = 0;
    latest = firstReading;
    running = true;
    % Run summary for data/run_log.csv
    wCol = find(meter.Items == "W", 1);
    wSum = 0;  wN = 0;
    rpmSum = 0;  rpmN = 0;  lastRpm = NaN;
    tcSum = zeros(1, nT);  tcN = zeros(1, nT);
    while scansDone < totalScans
        if running && cfg.LivePlot && ~isvalid(fig)
            % Window closed: stop sampling, then save the scans still in the buffers.
            stop(dA);
            stop(dT);
            running = false;
            totalScans = scansDone + dA.NumScansAvailable;
            continue
        end
        if running && ~(dA.Running && dT.Running)
            % Hardware fault: save what was captured and end the run, so that a
            % restarted acquisition cannot make Time_s wrong.
            warning('A DAQ session stopped unexpectedly after %.3f s. Saving the remaining scans.', ...
                scansDone / rawRate);
            stop(dA);
            stop(dT);
            running = false;
            totalScans = scansDone + dA.NumScansAvailable;
            continue
        end
        n = min(chunk, totalScans - scansDone);
        [vRaw, ~, triggerTime] = read(dA, n, 'OutputFormat', 'Matrix');  % volts, n x nA; datenum
        if isempty(vRaw), break; end
        scansDone = scansDone + size(vRaw, 1);
        lastScan = vRaw(end, :);
        [vA, dec] = decimateChunk(dec, vRaw);   % low-pass filtered, at the saved rate
        n = size(vA, 1);
        t = (savedDone + (0:n-1)') / rateA;
        g = (vA - bias) ./ sens;
        fprintf(fid, fmt, [t, g, vA].');
        savedDone = savedDone + n;
        backlog = dA.NumScansAvailable;
        maxBacklog = max(maxBacklog, backlog);

        [tcT, degC, tcDone, tcOffset] = saveNewTC(dT, tcDone, tcMax, rateT, triggerTime, ...
            tcOffset, cfg.CjcTempC, tid, tcFmt);
        tcSum = tcSum + sum(degC, 1, 'omitnan');
        tcN = tcN + sum(~isnan(degC), 1);

        % RPM readings that arrived since the last pass, 0.2 s apart, the last one just now.
        [rpm, tach] = readTach(tach);
        if ~isempty(rpm), lastRpm = rpm(end); end
        if ~isempty(rpm) && rid > 0
            nowS = (convertTo(datetime('now'), 'datenum') - triggerTime) * 86400;
            tR = nowS - 0.2 * (numel(rpm) - (1:numel(rpm))');
            fprintf(rid, '%.3f,%d\n', [tR, rpm].');
            rpmSum = rpmSum + sum(rpm);
            rpmN = rpmN + numel(rpm);
        end

        % The DAQ keeps sampling into its buffer while the meter is queried. If a
        % slow query or file write has put the loop behind, catch up on DAQ data
        % first and skip this meter reading.
        if ~running
            % Only saving what is left in the buffer; the run is over.
        elseif backlog <= 2 * chunk
            queryTime = datetime('now', 'Format', 'yyyy-MM-dd''T''HH:mm:ss.SSS');
            elapsed = (convertTo(queryTime, 'datenum') - triggerTime) * 86400;
            [latest, status] = readMeter(meter);
            meterFailed = meterFailed + (status == "query_failed");
            if ~isempty(wCol) && ~isnan(latest(wCol))
                wSum = wSum + latest(wCol);
                wN = wN + 1;
            end
            fields = compose("%.8g", latest);
            fields(isnan(latest)) = "";   % invalid readings are left blank, as in the Python log
            fprintf(pid, '%s,%.3f,%s,%s\n', string(queryTime), elapsed, strjoin(fields, ','), status);
            meterRows = meterRows + 1;
        else
            meterSkipped = meterSkipped + 1;
        end

        if cfg.LivePlot && isvalid(fig)
            k = 1:ceil(n / 2000):n;   % plot at most about 2000 points per trace
            for c = 1:nA, set(hAccel(c), 'XData', t(k), 'YData', g(k, c)); end
            tcPlotT = [tcPlotT; tcT]; %#ok<AGROW>
            tcPlotY = [tcPlotY; degC]; %#ok<AGROW>
            keep = tcPlotT >= scansDone / rawRate - tcWindow;
            tcPlotT = tcPlotT(keep);
            tcPlotY = tcPlotY(keep, :);
            for c = 1:nT, set(hTC(c), 'XData', tcPlotT, 'YData', tcPlotY(:, c)); end
            rpmText = '';
            if ~isnan(lastRpm), rpmText = sprintf('   RPM=%d', lastRpm); end
            title(tl, sprintf('%.1f s   %s%s', scansDone / rawRate, meterText(meter.Items, latest), rpmText));
            drawnow limitrate;
        end
    end
    stop(dA);
    stop(dT);
    % Save the accelerometer samples still inside the low-pass filter.
    if ~isempty(lastScan)
        vA = flushDecimator(dec, lastScan);
        n = size(vA, 1);
        t = (savedDone + (0:n-1)') / rateA;
        fprintf(fid, fmt, [t, (vA - bias) ./ sens, vA].');
        savedDone = savedDone + n;
    end
    % Save the thermocouple scans that arrived after the last read.
    if ~isnan(triggerTime)
        [~, degC, tcDone] = saveNewTC(dT, tcDone, tcMax, rateT, triggerTime, ...
            tcOffset, cfg.CjcTempC, tid, tcFmt);
        tcSum = tcSum + sum(degC, 1, 'omitnan');
        tcN = tcN + sum(~isnan(degC), 1);
    end

    fprintf('Done: %d accelerometer scans (%.3f s), %d thermocouple scans, %d meter readings and %d RPM readings saved.\n', ...
        savedDone, savedDone / rateA, tcDone, meterRows, rpmN);

    % ---------------- One row in data/run_log.csv ----------------
    meanW = wSum / wN;            % NaN if no valid reading
    tcMean = tcSum ./ tcN;
    amb = find(tNames == cfg.AmbientTC, 1);
    ambientC = NaN;
    maxRise = NaN;
    if ~isempty(amb)
        ambientC = tcMean(amb);
        maxRise = max(tcMean(setdiff(1:nT, amb)) - ambientC);
    end
    fanOn = NaN;
    if ~isnan(meanW), fanOn = double(meanW > 5); end
    row = struct('run_id', runId, 'start_time', string(startTime), 'fan_id', cfg.FanId, ...
        'failure_mode', strjoin(cfg.FailureMode, ";"), 'severity', cfg.Severity, ...
        'notes', cfg.RunNotes, 'duration_s', savedDone / rateA, 'fan_on', fanOn, ...
        'mean_W', meanW, 'mean_RPM', rpmSum / rpmN, 'ambient_C', ambientC, ...
        'max_rise_C', maxRise, 'calibration_date', cfg.CalibrationDate, ...
        'tach', tach.Name, 'label_updated', "");
    logged = false;
    try
        runLog("append", cfg.RunLog, row);
        % "append" only warns if the file has other columns, so check the run is there.
        logged = ~isempty(runLog("find", cfg.RunLog, runId));
        if logged
            fprintf('Listed in %s as %s, severity %d.\n', cfg.RunLog, strjoin(cfg.FailureMode, ' + '), cfg.Severity);
        end
    catch err
        warning('The run was saved but could not be added to %s: %s', cfg.RunLog, err.message);
    end
    if meterSkipped > 0
        warning('%d meter readings were skipped while the DAQ loop caught up.', meterSkipped);
    end
    if meterFailed > 0
        warning('%d meter queries failed. See the status column of %s.', meterFailed, powerFile);
    end
    if maxBacklog > 2 * chunk
        warning(['Writing fell behind the acquisition (max backlog %d scans). ' ...
                 'Consider a lower AccelRate or AccelOversample, or LivePlot = false.'], maxBacklog);
    end

    if ~isempty(fig) && ~isvalid(fig), fig = gobjects(0); end
    result = struct('RunId', runId, 'Stem', stem, 'DurationS', savedDone / rateA, ...
        'MeanRPM', rpmSum / rpmN, 'MeanW', meanW, 'Tach', tach.Name, 'Logged', logged, ...
        'Figure', fig, 'FanId', cfg.FanId, 'FailureMode', strjoin(cfg.FailureMode, ";"), ...
        'Severity', cfg.Severity, 'Notes', cfg.RunNotes);
end

% ==========================================
% LOW-PASS FILTER AND RATE REDUCTION (anti-aliasing)
% ==========================================
function dec = makeDecimator(factor)
    % FIR low-pass filter (Kaiser-windowed sinc) for reducing the sample rate by a
    % whole factor. Relative to the reduced rate it is flat up to 0.4 x rate and about
    % 80 dB down from 0.5 x rate, so nothing folds back below 0.4 x rate.
    % Its delay is a whole number of saved samples (25) and is removed, so the saved
    % samples line up with the times they were measured.
    dec.Factor = factor;
    dec.State = [];
    if factor == 1
        dec.B = 1;
        dec.Delay = 0;
    else
        dec.Delay = 25 * factor;             % scans at the card
        k = (-dec.Delay:dec.Delay)';
        fc = 0.45 / factor;                  % cutoff, cycles per scan at the card
        h = sin(2 * pi * fc * k) ./ (pi * k);
        h(k == 0) = 2 * fc;
        w = besseli(0, 7.857 * sqrt(1 - (k / dec.Delay).^2)) / besseli(0, 7.857);
        dec.B = h .* w / sum(h .* w);
    end
    dec.Next = dec.Delay + 1;   % row of the next filtered block that is kept
end

function [y, dec] = decimateChunk(dec, x)
    % Filter one block of scans (rows) and keep every Factor-th one. The filter state
    % carries over between blocks, so the result does not depend on the block size.
    if dec.Factor == 1
        y = x;
        return
    end
    if isempty(dec.State)
        % Start as if the first scan had been held beforehand, so that the step from
        % 0 V to the sensor's rest voltage does not ring through the first samples.
        [~, dec.State] = filter(dec.B, 1, repmat(x(1, :), numel(dec.B) - 1, 1), [], 1);
    end
    [f, dec.State] = filter(dec.B, 1, x, dec.State, 1);
    y = f(dec.Next:dec.Factor:end, :);
    dec.Next = dec.Next + dec.Factor * size(y, 1) - size(x, 1);
end

function y = flushDecimator(dec, lastScan)
    % The samples still inside the filter at the end of a run, with the last scan held.
    y = decimateChunk(dec, repmat(lastScan, dec.Delay, 1));
end

function [t, degC, done, offset] = saveNewTC(dT, done, maxScans, rate, accelTrigger, offset, cjcTempC, fid, fmt)
    % Save whatever thermocouple scans are waiting. Returns empty if there are none.
    t = zeros(0, 1);
    degC = zeros(0, numel(dT.Channels));
    n = min(dT.NumScansAvailable, maxScans - done);
    if n <= 0, return; end
    [v, ~, tcTrigger] = read(dT, n, 'OutputFormat', 'Matrix');  % volts; datenum
    n = size(v, 1);
    if n == 0, return; end
    if isnan(offset)
        offset = (tcTrigger - accelTrigger) * 86400;
    end
    t = offset + (done + (0:n-1)') / rate;
    degC = typeT_mV2degC(1000 * v, cjcTempC);
    fprintf(fid, fmt, [t, degC, v].');
    done = done + n;
end

function [d, actualRate] = openSession(channels, rate)
    d = daq('ni');
    d.Rate = rate;
    d.ErrorOccurredFcn = @(~, evt) fprintf(2, 'DAQ error: %s\n', evt.Error.message);
    addChannels(d, channels);
    actualRate = d.Rate;
    if abs(actualRate - rate) > 1e-6 * rate
        warning('Requested %g S/s, but the hardware is using %g S/s.', rate, actualRate);
    end
end

function addChannels(d, channels)
    for k = 1:numel(channels)
        c = channels(k);
        ch = addinput(d, c.Device, c.Channel, 'Voltage');
        ch.Name = c.Name;
        ch.TerminalConfig = 'Differential';
        ch.Range = c.Range;
    end
end

function writeMetadata(infoFile, cfg, rateA, rawRate, rateT, meter, tachName)
    fid = fopen(infoFile, 'w');
    if fid < 0, return; end
    c = onCleanup(@() fclose(fid));
    fprintf(fid, ['NI1082 combined acquisition\nStarted: %s\nAccelerometer rate: %g S/s\n' ...
        'Thermocouple rate: %g S/s\nRequested duration: %g s\n'], ...
        string(datetime('now')), rateA, rateT, cfg.Duration);
    % Labels as recorded; data/run_log.csv holds the current ones (see labelRun.m).
    % Text goes in as string arguments, so empty values are still printed.
    fprintf(fid, '%s\n', "Fan ID: " + cfg.FanId, ...
        "Failure mode: " + strjoin(cfg.FailureMode, "; "), ...
        "Severity: " + cfg.Severity + " (" + cfg.SeverityLevels(cfg.Severity + 1) + ")", ...
        "Notes: " + cfg.RunNotes, ...
        "Tach: " + tachName);
    fprintf(fid, 'Settings from daq_config.m\n\n');
    if cfg.AccelOversample > 1
        fprintf(fid, ['Accelerometers sampled at %g S/s, low-pass filtered and reduced by %d: ' ...
            'flat to %g Hz, about 80 dB down from %g Hz\n\n'], ...
            rawRate, cfg.AccelOversample, 0.4 * rateA, 0.5 * rateA);
    else
        fprintf(fid, 'Accelerometers saved as sampled, with no low-pass filter\n\n');
    end
    fprintf(fid, ['Accelerometers (single-position calibration of %s; sensitivity is the ' ...
        'datasheet value scaled to an assumed %g V supply)\n'], cfg.CalibrationDate, cfg.AccelSupplyV);
    fprintf(fid, 'Name, Device, Channel, Range_V, Sensitivity_V_per_g, ZeroG_V\n');
    for k = 1:numel(cfg.Accel)
        a = cfg.Accel(k);
        fprintf(fid, '%s, %s, %s, [%g %g], %.6g, %.6g\n', a.Name, a.Device, a.Channel, ...
            a.Range(1), a.Range(2), a.Sensitivity, a.ZeroG);
    end
    fprintf(fid, '\nType T thermocouples (cold junction taken as %g deg C)\n', cfg.CjcTempC);
    fprintf(fid, 'Ambient thermocouple: %s\n', cfg.AmbientTC);
    fprintf(fid, 'Name, Device, Channel, Range_V, Location\n');
    for k = 1:numel(cfg.TC)
        a = cfg.TC(k);
        fprintf(fid, '%s, %s, %s, [%g %g], %s\n', a.Name, a.Device, a.Channel, a.Range(1), ...
            a.Range(2), a.Location);
    end
    fprintf(fid, '\nPower meter: %s  %s\nItems: %s\nCurrent correction: I, W, VA, VAR divided by %g\n', ...
        meter.Name, meter.Idn, strjoin(meter.Items, ', '), meter.Divisor);
end

% ==========================================
% CHROMA 66202 POWER METER (via power_meter\chroma_66202.py)
% ==========================================
function meter = openMeter(cfg)
    folder = cfg.MeterDriverFolder;
    if count(py.sys.path, folder) == 0
        insert(py.sys.path, int32(0), folder);
    end
    mod = py.importlib.import_module('chroma_66202');
    meter.Manager = mod.pyvisa.ResourceManager('');
    name = cfg.MeterResource;
    if isempty(name)
        name = char(mod.find_meter(meter.Manager));
    end
    meter.Name = string(name);
    meter.Resource = mod.open_instrument(meter.Manager, name, int32(cfg.MeterTimeoutMs));
    meter.Driver = mod.Chroma66202(meter.Resource);
    meter.Idn = string(char(meter.Driver.identify()));
    if ~contains(meter.Idn, "66202")
        warning('This instrument does not report model 66202: %s', meter.Idn);
    end
    meter.Items = cfg.MeterItems;
    meter.PyItems = py.list(cellstr(cfg.MeterItems));
    % Same current correction as chroma_66202.py (the meter reads current 10x too high).
    meter.Divisor = double(mod.CURRENT_SCALE_DIVISOR);
    scaled = cellfun(@char, cell(py.list(mod.CURRENT_SCALED_ITEMS)), 'UniformOutput', false);
    meter.IsScaled = ismember(cfg.MeterItems, scaled);
end

function [values, status] = readMeter(meter)
    % A failed query must not stop the DAQ: log NaN and the reason, then carry on.
    values = NaN(size(meter.Items));
    try
        reply = meter.Driver.read(meter.PyItems);
        readings = reply{1};
        for k = 1:numel(meter.Items)
            values(k) = double(readings.get(char(meter.Items(k))));
        end
        values(meter.IsScaled) = values(meter.IsScaled) / meter.Divisor;
        status = string(py.str(' ').join(reply{2}));
    catch err
        status = "query_failed";
        fprintf(2, 'Meter query failed: %s\n', err.message);
        values(:) = NaN;
        % Discard any late reply, or the next read could put values in the wrong columns.
        try, meter.Resource.clear(); catch, end
    end
end

function closeMeter(meter)
    try
        meter.Resource.close();
        meter.Manager.close();
    catch
        % Nothing more can be done at shutdown.
    end
end

function s = meterText(items, values)
    s = strjoin(items + "=" + compose("%.4g", values), '  ');
end

% ==========================================
% TYPE T THERMOCOUPLE CONVERSION (NIST ITS-90)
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

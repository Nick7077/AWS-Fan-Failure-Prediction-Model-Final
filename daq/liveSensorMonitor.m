%% Live check: NI PXIe-1082 (6363 + 6124) and Chroma 66202 power meter
% Shows all sensors on a scrolling graph to confirm everything is working.
% NOTHING IS SAVED. Use recordRun.m to record a test.
%
% Runs until you close the plot window. Shown on the graph:
%   - 3 ADXL1002 accelerometers  PXIe-6124 (Slot 3), calibrated to g, with a
%     live FFT showing which vibration frequencies are present
%   - 3 Type T thermocouples     PXIe-6363 (Slot 2), converted to deg C
%   - Chroma 66202 V, I, W, PF, FREQ over GPIB, about every 0.5 s
%
% The meter is read through "power_meter\chroma_66202.py" using MATLAB's Python
% link, because this MATLAB does not have the Instrument Control Toolbox.
%
% Channels, calibration, sample rates and the meter come from daq_config.m, the same
% file recordRun.m uses, so the live view always matches what is recorded.

clear; clc;

%% ---- Settings ----
addpath(fullfile(fileparts(mfilename('fullpath')), 'lib'));
cfg = daq_config();   % ChunkSeconds there is also the graph update interval

%% ---- Graph ----
cfg.WindowSeconds = 10;    % length of the scrolling time window
cfg.MaxPlotPoints = 2000;  % points per trace across the window
cfg.FftSeconds = 1;        % data used for each FFT; frequency resolution = 1 / FftSeconds

%% ---- Run ----
runLive(cfg);

% ==========================================
% LIVE DISPLAY
% ==========================================
function runLive(cfg)
    % ---------------- Connect to the meter first, so a problem stops the run early ----------------
    meter = openMeter(cfg);
    closeMeterOnExit = onCleanup(@() closeMeter(meter));
    fprintf('Connected to %s: %s\n', meter.Name, meter.Idn);
    % A first read also lets the driver settle on combined or per-item queries now.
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
    % The cards run as separate sessions, so each can have its own rate.
    over = cfg.AccelOversample;
    if over < 1 || over ~= round(over)
        error('AccelOversample must be a whole number, 1 or more.');
    end
    [dA, rawRate] = openSession(cfg.Accel, cfg.AccelRate * over);   % rate at the card
    rateA = rawRate / over;                                         % rate that is displayed
    dec = makeDecimator(over);
    [dT, rateT] = openSession(cfg.TC, cfg.TCRate);
    sens = [cfg.Accel.Sensitivity];
    bias = [cfg.Accel.ZeroG];
    aNames = string({cfg.Accel.Name});
    tNames = string({cfg.TC.Name});

    % ---------------- Graph ----------------
    nM = numel(meter.Items);
    fig = figure('Name', 'Live Sensor Monitor - NOT SAVING (close to stop)', 'NumberTitle', 'off', ...
                 'WindowState', 'maximized');
    nCol = nM + 1;   % the bottom row has one tile per meter item, then RPM
    tl = tiledlayout(fig, 4, nCol);

    axA = nexttile(tl, [1 nCol]);
    hAccel = plot(axA, NaN, NaN(1, nA));
    xlabel(axA, 'Time (s)'); ylabel(axA, 'Acceleration (g)'); grid(axA, 'on');
    legend(axA, aNames, 'Interpreter', 'none', 'Location', 'northeast');

    axF = nexttile(tl, [1 nCol]);
    hFft = plot(axF, NaN, NaN(1, nA));
    set(axF, 'YScale', 'log', 'XLim', [0, rateA / 2]);
    xlabel(axF, 'Frequency (Hz)'); ylabel(axF, 'Amplitude (g)'); grid(axF, 'on');
    if over > 1
        fftNote = sprintf('Low-pass filtered: flat to %g Hz, removed above %g Hz', 0.4 * rateA, rateA / 2);
    else
        fftNote = sprintf('Content above %g Hz aliases into this range', rateA / 2);
    end
    title(axF, sprintf('Vibration FFT: last %g s, %g Hz resolution. %s', ...
        cfg.FftSeconds, 1 / cfg.FftSeconds, fftNote));
    legend(axF, aNames, 'Interpreter', 'none', 'Location', 'northeast');

    axT = nexttile(tl, [1 nCol]);
    hTC = plot(axT, NaN, NaN(1, nT), '.-');
    xlabel(axT, 'Time (s)'); ylabel(axT, 'Temperature (\circC)'); grid(axT, 'on');
    legend(axT, tNames, 'Interpreter', 'none', 'Location', 'northeast');

    axM = gobjects(1, nM);
    hMeter = gobjects(1, nM);
    for k = 1:nM
        axM(k) = nexttile(tl);
        hMeter(k) = plot(axM(k), NaN, NaN, '.-');
        xlabel(axM(k), 'Time (s)'); grid(axM(k), 'on');
        title(axM(k), meter.Items(k), 'Interpreter', 'none');
    end
    axR = nexttile(tl);
    hRpm = plot(axR, NaN, NaN, '.-');
    xlabel(axR, 'Time (s)'); grid(axR, 'on');
    title(axR, "RPM: " + tach.Name, 'Interpreter', 'none');
    timeAxes = [axA, axT, axM, axR];
    drawnow;   % the first draw is slow, so do it before sampling starts

    % ---------------- Run until the window is closed ----------------
    window = cfg.WindowSeconds;
    chunk = max(1, round(cfg.ChunkSeconds * rawRate));   % scans at the card
    % Each bin becomes two plotted points (its min and max), so short spikes stay visible.
    binSize = max(1, ceil(rateA * window / (cfg.MaxPlotPoints / 2)));
    fftScans = 2 * max(3, round(cfg.FftSeconds * rateA / 2));   % an even number of scans
    fftBuffer = zeros(0, nA);
    tPlot = zeros(0, 1);
    yPlot = zeros(0, nA);
    tTC = zeros(0, 1);
    yTC = zeros(0, nT);
    tMeter = zeros(0, 1);
    yMeter = zeros(0, nM);
    tRpm = zeros(0, 1);
    yRpm = zeros(0, 1);
    scansDone = 0;    % accelerometer scans after the rate reduction (rateA)
    rawDone = 0;      % accelerometer scans at the card (rawRate)
    tcDone = 0;
    tcOffset = NaN;   % seconds from the accelerometer trigger to the thermocouple trigger

    fprintf(['Live: accelerometers %g S/s (sampled at %g S/s), thermocouples %g S/s. ' ...
        'Nothing is being saved. Close the plot window to stop.\n'], rateA, rawRate, rateT);
    [~, tach] = readTach(tach);   % discard readings sent before the start
    start(dA, 'continuous');
    stopAccel = onCleanup(@() stop(dA));
    start(dT, 'continuous');
    stopTC = onCleanup(@() stop(dT));

    while isvalid(fig)
        if ~(dA.Running && dT.Running)
            warning('A DAQ session stopped unexpectedly after %.3f s.', rawDone / rawRate);
            break
        end

        % Take everything waiting in the buffer, so the graph cannot lag behind.
        [vRaw, ~, accelTrigger] = read(dA, max(chunk, dA.NumScansAvailable), 'OutputFormat', 'Matrix');  % volts; datenum
        if isempty(vRaw), continue; end
        rawDone = rawDone + size(vRaw, 1);
        [v, dec] = decimateChunk(dec, vRaw);   % low-pass filtered, at the displayed rate
        n = size(v, 1);
        if n == 0, continue; end
        t = (scansDone + (0:n-1)') / rateA;
        scansDone = scansDone + n;
        now_s = rawDone / rawRate;
        g = (v - bias) ./ sens;

        nTC = dT.NumScansAvailable;
        if nTC > 0
            [vT, ~, tcTrigger] = read(dT, nTC, 'OutputFormat', 'Matrix');
            nTC = size(vT, 1);
            if isnan(tcOffset)
                tcOffset = (tcTrigger - accelTrigger) * 86400;
            end
            tTC = [tTC; tcOffset + (tcDone + (0:nTC-1)') / rateT]; %#ok<AGROW>
            yTC = [yTC; typeT_mV2degC(1000 * vT, cfg.CjcTempC)]; %#ok<AGROW>
            tcDone = tcDone + nTC;
        end

        [latest, status] = readMeter(meter);

        % RPM readings since the last pass, 0.2 s apart, the last one about now.
        [rpm, tach] = readTach(tach);
        if ~isempty(rpm)
            tRpm = [tRpm; now_s - 0.2 * (numel(rpm) - (1:numel(rpm))')]; %#ok<AGROW>
            yRpm = [yRpm; rpm]; %#ok<AGROW>
        end

        if ~isvalid(fig), break; end   % the window can close during the reads above

        % Keep only the scrolling window in memory.
        [tNew, yNew] = minMaxBins(t, g, binSize);
        tPlot = [tPlot; tNew]; %#ok<AGROW>
        yPlot = [yPlot; yNew]; %#ok<AGROW>
        keep = tPlot >= now_s - window;
        tPlot = tPlot(keep);
        yPlot = yPlot(keep, :);
        keep = tTC >= now_s - window;
        tTC = tTC(keep);
        yTC = yTC(keep, :);
        fftBuffer = [fftBuffer; g]; %#ok<AGROW>
        fftBuffer = fftBuffer(max(1, end - fftScans + 1):end, :);
        tMeter = [tMeter; now_s]; %#ok<AGROW>
        yMeter = [yMeter; latest]; %#ok<AGROW>
        keep = tMeter >= now_s - window;
        tMeter = tMeter(keep);
        yMeter = yMeter(keep, :);
        keep = tRpm >= now_s - window;
        tRpm = tRpm(keep);
        yRpm = yRpm(keep);

        try
            % Legends show the values from the latest update.
            for c = 1:nA
                set(hAccel(c), 'XData', tPlot, 'YData', yPlot(:, c));
                hAccel(c).DisplayName = sprintf('%s  %.3g g  (p-p %.3g)', aNames(c), ...
                    mean(g(:, c)), max(g(:, c)) - min(g(:, c)));
            end
            % Wait for a full buffer, so that the frequency resolution stays fixed.
            if size(fftBuffer, 1) == fftScans
                [freq, amp] = fftAmplitude(fftBuffer, rateA);
                for c = 1:nA
                    [peak, iPeak] = max(amp(:, c));
                    set(hFft(c), 'XData', freq, 'YData', amp(:, c));
                    hFft(c).DisplayName = sprintf('%s  peak %.0f Hz (%.3g g)', aNames(c), freq(iPeak), peak);
                end
            end
            if ~isempty(tTC)
                for c = 1:nT
                    set(hTC(c), 'XData', tTC, 'YData', yTC(:, c));
                    hTC(c).DisplayName = sprintf('%s  %.1f C', tNames(c), yTC(end, c));
                end
            end
            for c = 1:nM
                set(hMeter(c), 'XData', tMeter, 'YData', yMeter(:, c));
                title(axM(c), sprintf('%s = %.4g', meter.Items(c), latest(c)), 'Interpreter', 'none');
            end
            if ~isempty(yRpm)
                set(hRpm, 'XData', tRpm, 'YData', yRpm);
                title(axR, sprintf('RPM = %d', yRpm(end)));
            elseif isempty(tach.Device)
                title(axR, "RPM: " + tach.Name, 'Interpreter', 'none');
            end
            set(timeAxes, 'XLim', [max(0, now_s - window), max(window, now_s)]);
            title(tl, sprintf('%.1f s   %s', now_s, status), 'Interpreter', 'none');
            drawnow limitrate;
        catch err
            % Closing the window while it is being drawn is a normal stop.
            if isvalid(fig), rethrow(err); end
        end
    end

    fprintf('Stopped after %.1f s. Nothing was saved.\n', rawDone / rawRate);
end

% ==========================================
% LOW-PASS FILTER AND RATE REDUCTION (anti-aliasing), same as in recordRun.m
% ==========================================
function dec = makeDecimator(factor)
    % FIR low-pass filter (Kaiser-windowed sinc) for reducing the sample rate by a
    % whole factor. Relative to the reduced rate it is flat up to 0.4 x rate and about
    % 80 dB down from 0.5 x rate, so nothing folds back below 0.4 x rate.
    % Its delay is a whole number of displayed samples (25) and is removed.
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

function [freq, amp] = fftAmplitude(y, rate)
    % Single-sided amplitude spectrum of each column, in the units of y. A Hann window
    % limits leakage, and its gain is corrected so a sine's peak reads its true amplitude.
    % The mean (gravity and offset) is removed. The lowest two bins are dropped because
    % the window spreads any remaining offset or slow drift into them.
    n = size(y, 1);
    w = 0.5 * (1 - cos(2 * pi * (0:n-1)' / n));
    spectrum = abs(fft((y - mean(y, 1)) .* w)) * 2 / sum(w);
    bins = 3:n/2;   % stops short of the Nyquist bin, where the factor of 2 does not apply
    freq = (bins' - 1) * rate / n;
    amp = spectrum(bins, :);
end

function [tOut, yOut] = minMaxBins(t, y, binSize)
    % Reduce each block of binSize rows to its min and max. All-NaN bins stay NaN.
    n = size(y, 1);
    nBins = ceil(n / binSize);
    tOut = zeros(2 * nBins, 1);
    yOut = zeros(2 * nBins, size(y, 2));
    for b = 1:nBins
        idx = (b - 1) * binSize + 1 : min(b * binSize, n);
        tOut(2 * b - 1) = t(idx(1));
        tOut(2 * b) = t(idx(end));
        yOut(2 * b - 1, :) = min(y(idx, :), [], 1);
        yOut(2 * b, :) = max(y(idx, :), [], 1);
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
    % A failed query must not stop the DAQ: show NaN and the reason, then carry on.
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
        % Discard any late reply, or the next read could put values in the wrong places.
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

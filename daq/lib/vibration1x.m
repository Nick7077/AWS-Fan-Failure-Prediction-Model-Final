function hi = vibration1x(stem, sensor, win, expectedRpm)
%VIBRATION1X A run's 1x (shaft-speed) vibration, measured the way the RUL model measures it.
%   hi = vibration1x(stem, sensor, win, expectedRpm) reads stem + "_accel.csv" and
%   stem + "_rpm.csv" (the files recordRun.m and recordTrajectory.m write) and returns the
%   1x amplitude of one accelerometer, e.g. sensor = "AccelB".
%
%   This repeats ml_model/fanrul (features.py and degradation.py), so the number shown at the
%   rig is the number the model will use. win must match [windows] in ml_model/config.toml:
%     win.LengthS, win.StepS, win.SkipStartS, win.SkipEndS   (5, 2.5, 10, 0.5 s)
%   In each window: remove the mean, apply a Hann window, and take the amplitude of the sine
%   at exactly the tach's mean shaft speed in that window (peak, mg). Its RMS velocity is
%   mm/s = mg x 9.80665 / (2 pi f sqrt(2)). The run's value is the median over its windows.
%
%   Without RPM readings the shaft speed is estimated from the spectrum, the largest peak
%   within 20 % of expectedRpm / 60 Hz. That value is only a guide: the model leaves out runs
%   without RPM, so FromTach is false and the run should be recorded again.
%
%   Fields of hi:
%     Mg, MmS     median 1x amplitude (peak mg) and RMS velocity (mm/s); NaN if no window
%     Rpm         median of the windows' mean RPM (or the estimate without the tach)
%     ShaftHz     Rpm / 60
%     Windows     number of windows with a value
%     SpreadPct   half the range between the windows' 25th and 75th percentile velocity,
%                 as % of the median: a steady run is under about 2 %
%     FromTach    true if the shaft speed came from the tach
%     DurationS   seconds of accelerometer data
%     WindowMg, WindowMmS, WindowRpm, WindowStartS   per window

    if nargin < 4, expectedRpm = 1500; end
    G0 = 9.80665;

    accelFile = stem + "_accel.csv";
    header = string(strsplit(strtrim(readFirstLine(accelFile)), ','));
    col = find(header == sensor + "_g", 1);
    if isempty(col)
        error('%s has no %s_g column.', accelFile, sensor);
    end
    a = readmatrix(accelFile, 'NumHeaderLines', 1);
    t = a(:, 1);
    x = a(:, col);
    fs = 1 / median(diff(t(1:min(numel(t), 10000))));
    duration = numel(x) / fs;

    % Window start times, as fanrul.features.window_starts
    first = win.SkipStartS;
    last = duration - win.SkipEndS - win.LengthS;
    starts = zeros(1, 0);
    if last >= first
        starts = first:win.StepS:(last + 1e-9);
    end
    n = round(win.LengthS * fs);
    w = 0.5 - 0.5 * cos(2 * pi * (0:n-1)' / n);   % periodic Hann, as scipy hann(n, sym=False)
    tw = (0:n-1)' / fs;

    % Shaft speed per window from the tach: mean of the readings with t0 <= elapsed_s < t1
    rpmFile = stem + "_rpm.csv";
    rpmT = zeros(0, 1);  rpmV = zeros(0, 1);
    if isfile(rpmFile)
        r = readmatrix(rpmFile, 'NumHeaderLines', 1);
        if ~isempty(r)
            rpmT = r(:, 1);  rpmV = r(:, 2);
        end
    end
    fromTach = ~isempty(rpmV);
    winRpm = NaN(size(starts));
    if fromTach
        for i = 1:numel(starts)
            in = rpmT >= starts(i) & rpmT < starts(i) + win.LengthS;
            if any(in), winRpm(i) = mean(rpmV(in)); end
        end
    elseif ~isempty(starts)
        winRpm(:) = 60 * spectrumPeakHz(x, fs, expectedRpm / 60);
    end

    winMg = NaN(size(starts));
    for i = 1:numel(starts)
        f = winRpm(i) / 60;
        if ~(f > 0 && f < fs / 2), continue; end
        k0 = round(starts(i) * fs);
        if k0 + n > numel(x), continue; end
        seg = x(k0 + (1:n));
        seg = seg - mean(seg);
        z = sum(seg .* w .* exp(-2i * pi * f * tw));
        winMg(i) = 1e3 * 2 * abs(z) / sum(w);
    end
    winMmS = winMg * G0 ./ (2 * pi * (winRpm / 60) * sqrt(2));

    ok = ~isnan(winMmS);
    v = winMmS(ok);
    hi = struct('Mg', NaN, 'MmS', NaN, 'Rpm', NaN, 'ShaftHz', NaN, 'Windows', nnz(ok), ...
        'SpreadPct', NaN, 'FromTach', fromTach, 'DurationS', duration, 'WindowMg', winMg, ...
        'WindowMmS', winMmS, 'WindowRpm', winRpm, 'WindowStartS', starts);
    if any(ok)
        hi.Mg = median(winMg(ok));
        hi.MmS = median(v);
        hi.Rpm = median(winRpm(ok));
        hi.ShaftHz = hi.Rpm / 60;
        q = quantiles(v, [0.25 0.75]);
        hi.SpreadPct = 100 * (q(2) - q(1)) / 2 / hi.MmS;
    end
end

function f = spectrumPeakHz(x, fs, expectedHz)
    % Largest spectral peak within 20 % of the expected shaft frequency (0.05 Hz resolution).
    x = x - mean(x);
    nfft = 2 ^ nextpow2(max(numel(x), round(20 * fs)));
    X = abs(fft(x, nfft));
    fr = (0:nfft-1)' * fs / nfft;
    band = fr >= 0.8 * expectedHz & fr <= 1.2 * expectedHz;
    if ~any(band), f = NaN; return; end
    idx = find(band);
    [~, k] = max(X(band));
    f = fr(idx(k));
end

function q = quantiles(v, p)
    % Linear-interpolation quantiles (as numpy's default), without the Statistics Toolbox.
    v = sort(v(:));
    n = numel(v);
    pos = 1 + p * (n - 1);
    lo = floor(pos);
    hi = min(lo + 1, n);
    q = v(lo)' + (pos - lo) .* (v(hi)' - v(lo)');
end

function line = readFirstLine(file)
    fid = fopen(file, 'r');
    if fid < 0, error('Could not open %s.', file); end
    c = onCleanup(@() fclose(fid));
    line = fgetl(fid);
    if ~ischar(line), error('%s is empty.', file); end
end

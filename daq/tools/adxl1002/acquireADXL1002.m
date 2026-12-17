function [outFile, actualRate] = acquireADXL1002(cfg)
%ACQUIREADXL1002 Stream ADXL1002 accelerometer data from NI PXIe DAQ cards to CSV.
%
%   [outFile, actualRate] = acquireADXL1002(cfg)
%
%   Data is read in chunks and appended to the CSV as it arrives, so long
%   recordings do not have to fit in memory.
%
%   cfg fields (see run_adxl1002.m for an example):
%     Rate          Sampling rate in samples/s per channel        (required)
%     Duration      Seconds to record. Inf = until the plot window is closed
%     Channels      Struct array, one element per sensor, with fields:
%                     Device          'PXI1Slot2' (6363) or 'PXI1Slot3' (6124)
%                     Channel         'ai0', 'ai1', ...
%                     Name            Column name in the CSV, e.g. 'AccelX'
%                     TerminalConfig  'SingleEnded' | 'Differential' |
%                                     'SingleEndedNonReferenced' (6124: Differential only)
%                     Range           Input range in volts, e.g. [-5 5]
%                     Vdd             ADXL1002 supply voltage (V). Used to derive
%                                     sensitivity (40 mV/g at 5 V, ratiometric)
%                                     and 0 g bias (Vdd/2)
%                   Optional per-channel overrides:
%                     Sensitivity     V/g (overrides the Vdd-derived value)
%                     ZeroG           0 g output voltage in V (overrides Vdd/2)
%     OutputFolder  Folder for the CSV (default: current folder)
%     OutputFile    CSV file name (default: adxl1002_<timestamp>.csv)
%     SaveVoltage   Also save raw volts columns (default true)
%     ChunkSeconds  Read/write block length in s (default 0.5)
%     LivePlot      Show a live plot of the latest chunk (default true)

    cfg = applyDefaults(cfg);
    nCh = numel(cfg.Channels);

    % ---------------- Configure hardware ----------------
    d = daq('ni');
    d.Rate = cfg.Rate;
    sens = zeros(1, nCh);
    bias = zeros(1, nCh);
    names = strings(1, nCh);
    for k = 1:nCh
        c = cfg.Channels(k);
        ch = addinput(d, c.Device, c.Channel, 'Voltage');
        ch.TerminalConfig = c.TerminalConfig;
        ch.Range = c.Range;
        names(k) = string(c.Name);
        [sens(k), bias(k)] = channelCalibration(c);
    end
    actualRate = d.Rate;
    if abs(actualRate - cfg.Rate) > 1e-6 * cfg.Rate
        warning('Requested %g S/s, but the hardware is using %g S/s.', cfg.Rate, actualRate);
    end
    if any(names == "") || numel(unique(names)) ~= nCh
        error('Each channel needs a unique, non-empty Name.');
    end

    % ---------------- Prepare output file ----------------
    if ~isfolder(cfg.OutputFolder), mkdir(cfg.OutputFolder); end
    if isempty(cfg.OutputFile)
        cfg.OutputFile = "adxl1002_" + string(datetime('now', 'Format', 'yyyyMMdd_HHmmss')) + ".csv";
    end
    outFile = fullfile(cfg.OutputFolder, cfg.OutputFile);
    fid = fopen(outFile, 'w');
    if fid < 0, error('Could not open %s for writing.', outFile); end
    closeFile = onCleanup(@() fclose(fid));

    header = ["Time_s", names + "_g"];
    nCols = nCh;
    if cfg.SaveVoltage
        header = [header, names + "_V"];
        nCols = 2 * nCh;
    end
    fprintf(fid, '%s\n', strjoin(header, ','));
    fmt = ['%.9g', repmat(',%.6g', 1, nCols), '\n'];
    writeMetadata(outFile, cfg, actualRate, sens, bias);

    % ---------------- Live plot ----------------
    stopFlag = false;
    if cfg.LivePlot
        fig = figure('Name', 'ADXL1002 acquisition (close to stop)', 'NumberTitle', 'off', ...
                     'CloseRequestFcn', @(src, ~) onClose(src));
        ax = axes(fig);
        hLines = plot(ax, NaN, NaN(1, nCh));
        xlabel(ax, 'Time (s)'); ylabel(ax, 'Acceleration (g)'); grid(ax, 'on');
        legend(ax, names, 'Interpreter', 'none', 'Location', 'northeast');
    end
    function onClose(src)
        stopFlag = true;
        delete(src);
    end

    % ---------------- Acquire ----------------
    chunk = max(1, round(cfg.ChunkSeconds * actualRate));
    if isinf(cfg.Duration)
        totalScans = Inf;
        if ~cfg.LivePlot
            error('Duration = Inf requires LivePlot = true (close the plot window to stop).');
        end
    else
        totalScans = round(cfg.Duration * actualRate);
    end

    fprintf('Recording %s at %g S/s on %d channel(s) -> %s\n', ...
        durationText(cfg.Duration), actualRate, nCh, outFile);
    start(d, 'continuous');
    stopDaq = onCleanup(@() stop(d));

    scansDone = 0;
    maxBacklog = 0;
    while scansDone < totalScans && ~stopFlag
        n = min(chunk, totalScans - scansDone);
        v = read(d, n, 'OutputFormat', 'Matrix');      % volts, n x nCh
        n = size(v, 1);
        t = (scansDone + (0:n-1)') / actualRate;
        g = (v - bias) ./ sens;

        if cfg.SaveVoltage
            fprintf(fid, fmt, [t, g, v].');
        else
            fprintf(fid, fmt, [t, g].');
        end
        scansDone = scansDone + n;
        maxBacklog = max(maxBacklog, d.NumScansAvailable);

        if cfg.LivePlot && ~stopFlag && isvalid(fig)
            for k = 1:nCh
                set(hLines(k), 'XData', t, 'YData', g(:, k));
            end
            title(ax, sprintf('%.1f s recorded', scansDone / actualRate));
            drawnow limitrate;
        end
    end
    stop(d);

    fprintf('Done: %d scans (%.3f s) saved to %s\n', scansDone, scansDone / actualRate, outFile);
    if maxBacklog > 2 * chunk
        warning(['Writing fell behind the acquisition (max backlog %d scans). ' ...
                 'Consider a lower Rate, SaveVoltage = false, or LivePlot = false.'], maxBacklog);
    end
end

% =====================================================================
function cfg = applyDefaults(cfg)
    if ~isfield(cfg, 'Rate') || ~isfield(cfg, 'Channels') || isempty(cfg.Channels)
        error('cfg must contain Rate and at least one entry in Channels.');
    end
    defaults = struct('Duration', 10, 'OutputFolder', pwd, 'OutputFile', '', ...
                      'SaveVoltage', true, 'ChunkSeconds', 0.5, 'LivePlot', true);
    f = fieldnames(defaults);
    for i = 1:numel(f)
        if ~isfield(cfg, f{i}) || isempty(cfg.(f{i}))
            cfg.(f{i}) = defaults.(f{i});
        end
    end
    chDefaults = struct('TerminalConfig', 'Differential', 'Range', [-5 5], 'Vdd', 5, ...
                        'Sensitivity', [], 'ZeroG', []);
    f = fieldnames(chDefaults);
    for i = 1:numel(f)
        if ~isfield(cfg.Channels, f{i})
            [cfg.Channels.(f{i})] = deal(chDefaults.(f{i}));
        end
    end
end

function [sens, bias] = channelCalibration(c)
    % ADXL1002 datasheet: 40 mV/g at Vdd = 5 V, ratiometric to Vdd; 0 g output = Vdd/2.
    sens = 0.040 * c.Vdd / 5;
    bias = c.Vdd / 2;
    if ~isempty(c.Sensitivity), sens = c.Sensitivity; end
    if ~isempty(c.ZeroG),       bias = c.ZeroG;       end
end

function writeMetadata(csvFile, cfg, rate, sens, bias)
    [p, n] = fileparts(csvFile);
    fid = fopen(fullfile(p, n + "_info.txt"), 'w');
    if fid < 0, return; end
    c = onCleanup(@() fclose(fid));
    fprintf(fid, 'ADXL1002 acquisition\nStarted: %s\nRate: %g S/s\nRequested duration: %g s\n\n', ...
        string(datetime('now')), rate, cfg.Duration);
    fprintf(fid, 'Name, Device, Channel, TerminalConfig, Range_V, Sensitivity_V_per_g, ZeroG_V\n');
    for k = 1:numel(cfg.Channels)
        ch = cfg.Channels(k);
        fprintf(fid, '%s, %s, %s, %s, [%g %g], %.6g, %.6g\n', ch.Name, ch.Device, ch.Channel, ...
            ch.TerminalConfig, ch.Range(1), ch.Range(2), sens(k), bias(k));
    end
end

function s = durationText(dur)
    if isinf(dur), s = 'until the plot window is closed'; else, s = sprintf('%g s', dur); end
end

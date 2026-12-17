function [zeroG, sensitivity] = calibrateADXL1002(plusOneGFiles, zeroGFiles, minusOneGFiles, column)
%CALIBRATEADXL1002 Compute ZeroG (V) and Sensitivity (V/g) from still recordings.
%
%   [zeroG, sensitivity] = calibrateADXL1002(plusOneGFiles, zeroGFiles)
%   [zeroG, sensitivity] = calibrateADXL1002(plusOneGFiles, zeroGFiles, minusOneGFiles)
%   [zeroG, sensitivity] = calibrateADXL1002(..., column)
%
%   Each input is a CSV file name, or a cell/string array of names, recorded
%   with acquireADXL1002 while the sensor sat still in one orientation:
%     plusOneGFiles   sensing axis along gravity            -> should read +1 g
%     zeroGFiles      sensing axis horizontal               -> should read  0 g
%     minusOneGFiles  sensing axis against gravity (opt.)   -> should read -1 g
%   column is the voltage column to use (default: the first column ending in _V).
%
%   A straight line V = zeroG + sensitivity * g is fitted through all the
%   points. Paste the printed values into the 'ZeroG' and 'Sensitivity'
%   fields of the channel in daq_config.m (main folder), which every script reads.

    if nargin < 3, minusOneGFiles = {}; end
    if nargin < 4, column = ''; end

    groups = {plusOneGFiles, zeroGFiles, minusOneGFiles};
    gValues = [1, 0, -1];
    g = [];
    V = [];
    fprintf('%-45s %6s %12s %10s\n', 'File', 'g', 'Median V', 'Std V');
    for k = 1:3
        files = cellstr(groups{k});
        for i = 1:numel(files)
            if isempty(files{i}), continue; end
            T = readtable(files{i});
            col = column;
            if isempty(col)
                names = T.Properties.VariableNames;
                col = names{find(endsWith(names, '_V'), 1)};
            end
            v = median(T.(col));
            g(end+1) = gValues(k); %#ok<AGROW>
            V(end+1) = v; %#ok<AGROW>
            [~, n, e] = fileparts(files{i});
            fprintf('%-45s %+6d %12.5f %10.5f\n', [n e], gValues(k), v, std(T.(col)));
        end
    end
    if numel(unique(g)) < 2
        error('Need recordings in at least two different orientations.');
    end

    p = polyfit(g, V, 1);
    sensitivity = p(1);
    zeroG = p(2);
    resid = (V - polyval(p, g)) / sensitivity;

    fprintf('\nZeroG       = %.5f V\n', zeroG);
    fprintf('Sensitivity = %.5f V/g  (datasheet: 0.040 V/g at 5 V)\n', sensitivity);
    fprintf('Fit residuals (g): %s\n', sprintf('%+.3f ', resid));
    fprintf('\nIn daq_config.m, set this channel''s  ''ZeroG'', %.5f, ''Sensitivity'', %.5f\n', ...
        zeroG, sensitivity);
end

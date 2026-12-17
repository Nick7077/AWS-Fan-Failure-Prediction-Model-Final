function out = runLog(action, file, varargin)
%RUNLOG Read and write data/run_log.csv: one row per recorded run, with its labels.
%   runLog("append", file, row)             add a run; row is a struct with every column
%   last = runLog("last", file)             the last run as a struct, or [] if there is none
%   row  = runLog("find", file, runId)      one run as a struct, or [] if it is not listed
%   rows = runLog("all", file)              every run, as a struct array ([] if none)
%   runLog("update", file, runId, changes)  change some columns of one run (struct)
%
%   Text columns are always quoted, so notes can contain commas. Numbers that are not
%   known are left blank. Columns:
%     run_id, start_time, fan_id, failure_mode (several joined with ";"), severity (0-3),
%     notes, duration_s, fan_on (1/0), mean_W, mean_RPM, ambient_C, max_rise_C (largest
%     mean rise of a thermocouple above the ambient one), calibration_date, tach,
%     label_updated (when labelRun last changed the label)

    out = [];
    switch action
        case "append"
            row = varargin{1};
            if ~isfile(file)
                writeText(file, strjoin(columns(), ",") + newline, 'w');
            elseif readHeader(file) ~= strjoin(columns(), ",")
                warning(['%s has different columns from this version of the scripts, so this run ' ...
                    'was not added to it. Its details are in the run''s _info.txt.'], file);
                return
            end
            writeText(file, formatRow(row) + newline, 'a');
        case "last"
            rows = readRows(file);
            if ~isempty(rows), out = rows(end); end
        case "all"
            out = readRows(file);
        case "find"
            rows = readRows(file);
            if ~isempty(rows)
                k = find([rows.run_id] == string(varargin{1}), 1, 'last');
                if ~isempty(k), out = rows(k); end
            end
        case "update"
            [rows, ~] = readRows(file);
            k = find([rows.run_id] == string(varargin{1}));
            if isempty(k)
                error('%s is not in %s.', varargin{1}, file);
            end
            changes = varargin{2};
            for f = string(fieldnames(changes))'
                [rows(k).(f)] = deal(changes.(f));
            end
            text = strjoin(columns(), ",") + newline;
            for r = rows
                text = text + formatRow(r) + newline;
            end
            writeText(file, text, 'w');
            out = rows(k(end));
        otherwise
            error('Unknown runLog action "%s".', action);
    end
end

function c = columns()
    c = ["run_id", "start_time", "fan_id", "failure_mode", "severity", "notes", "duration_s", ...
         "fan_on", "mean_W", "mean_RPM", "ambient_C", "max_rise_C", "calibration_date", "tach", ...
         "label_updated"];
end

function tf = isText(name)
    tf = ismember(name, ["run_id", "start_time", "fan_id", "failure_mode", "notes", ...
                         "calibration_date", "tach", "label_updated"]);
end

function line = formatRow(row)
    fields = strings(1, numel(columns()));
    for i = 1:numel(fields)
        name = columns();
        name = name(i);
        v = row.(name);
        if isText(name)
            fields(i) = """" + replace(string(v), """", """""") + """";
        elseif isempty(v) || isnan(v)
            fields(i) = "";
        else
            fields(i) = string(sprintf('%.6g', v));
        end
    end
    line = strjoin(fields, ",");
end

function h = readHeader(file)
    lines = readlines(file, "EmptyLineRule", "skip");
    h = "";
    if ~isempty(lines), h = strtrim(lines(1)); end
end

function [rows, header] = readRows(file)
    rows = [];
    header = "";
    if ~isfile(file), return; end
    lines = readlines(file, "EmptyLineRule", "skip");
    if isempty(lines), return; end
    header = strtrim(lines(1));
    names = split(header, ",")';
    for i = 2:numel(lines)
        tok = regexp(char(lines(i)), '(?:^|,)("(?:[^"]|"")*"|[^,]*)', 'tokens');
        values = string(cellfun(@(t) t{1}, tok, 'UniformOutput', false));
        quoted = startsWith(values, """") & strlength(values) >= 2;
        inner = extractAfter(values(quoted), 1);                    % drop the opening quote
        inner = extractBefore(inner, strlength(inner));             % and the closing one
        values(quoted) = replace(inner, """""", """");
        r = struct();
        for j = 1:numel(names)
            v = "";
            if j <= numel(values), v = values(j); end
            if isText(names(j)), r.(names(j)) = v; else, r.(names(j)) = str2double(v); end
        end
        rows = [rows, r]; %#ok<AGROW>
    end
end

function writeText(file, text, mode)
    folder = fileparts(file);
    if ~isfolder(folder), mkdir(folder); end
    fid = fopen(file, mode, 'n', 'UTF-8');
    if fid < 0
        error('Could not write %s (is it open in Excel?).', file);
    end
    c = onCleanup(@() fclose(fid));
    fwrite(fid, char(text), 'char');
end

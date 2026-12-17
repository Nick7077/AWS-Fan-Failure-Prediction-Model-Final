function labelRun(runId, failureMode, severity, notes)
%LABELRUN Show or change the label of a recorded run in data/run_log.csv.
%   labelRun                                     list the last 10 runs and their labels
%   labelRun("TestRun_2026-11-20_101500")        show one run's label
%   labelRun("TestRun_2026-11-20_101500", "imbalance", 2)
%   labelRun("TestRun_2026-11-20_101500", ["imbalance" "thermal"], 2, "mass came loose at 30 min")
%
%   Use it when you find out more after a run, for example that a fault had already
%   started. run_log.csv is the label list the model is trained from; each run's
%   _info.txt keeps the label it was recorded with. Failure modes must be in
%   cfg.FailureModes in daq_config.m, and severity is 0 none, 1 mild, 2 moderate, 3 severe.
%   Notes are kept unless new ones are given.

    root = fileparts(mfilename('fullpath'));
    addpath(fullfile(root, 'lib'));
    cfg = daq_config();
    if ~isfile(cfg.RunLog)
        error('No runs have been logged yet (%s does not exist).', cfg.RunLog);
    end

    if nargin == 0
        showRecent(cfg.RunLog);
        return
    end
    runId = erase(string(runId), ["_accel.csv", "_tc.csv", "_power.csv", "_rpm.csv", "_info.txt"]);
    [~, runId] = fileparts(runId);   % accept a path or file name too
    row = runLog("find", cfg.RunLog, runId);
    if isempty(row)
        error('%s is not in %s.', runId, cfg.RunLog);
    end
    if nargin == 1
        printRow(row);
        return
    end

    cfg.FanId = row.fan_id;
    cfg.FailureMode = failureMode;
    cfg.Severity = severity;
    cfg.RunNotes = row.notes;
    if nargin >= 4, cfg.RunNotes = notes; end
    cfg = checkRunLabels(cfg);

    changes = struct('failure_mode', strjoin(cfg.FailureMode, ";"), 'severity', cfg.Severity, ...
        'notes', cfg.RunNotes, 'label_updated', string(datetime('now', 'Format', 'yyyy-MM-dd''T''HH:mm:ss')));
    fprintf('Was: ');
    printRow(row);
    row = runLog("update", cfg.RunLog, runId, changes);
    fprintf('Now: ');
    printRow(row);
end

function printRow(r)
    fprintf('%s  %s  %s, severity %g  "%s"\n', r.run_id, r.fan_id, r.failure_mode, r.severity, r.notes);
end

function showRecent(file)
    lines = readlines(file, "EmptyLineRule", "skip");
    fprintf('%s\n', lines(max(2, end - 9):end));
    fprintf('(%d runs in %s)\n', numel(lines) - 1, file);
end

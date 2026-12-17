function cfg = askRunLabels(cfg)
%ASKRUNLABELS Ask for a run's labels in two dialogs, filled in from the last run.
%   1. Failure mode(s), from cfg.FailureModes in daq_config.m (Ctrl+click for several).
%   2. Fan ID, severity and notes.
%   The answers are checked by checkRunLabels. Cancelling either dialog stops the run
%   before anything is recorded. With no earlier runs, cfg's own values are offered.

    last = runLog("last", cfg.RunLog);
    if isempty(last)
        modes = string(cfg.FailureMode);
        fan = string(cfg.FanId);
        sev = cfg.Severity;
        notes = string(cfg.RunNotes);
    else
        modes = split(last.failure_mode, ";")';
        fan = last.fan_id;
        sev = last.severity;
        notes = last.notes;
    end
    if isnan(sev), sev = 0; end

    names = cfg.FailureModes(:, 1);
    init = find(ismember(names, modes));
    if isempty(init), init = 1; end
    [idx, ok] = listdlg('Name', 'Label this run (1 of 2)', ...
        'PromptString', {'Failure mode(s) for this run.', 'Ctrl+click to choose more than one.'}, ...
        'ListString', cellstr(names + "  -  " + cfg.FailureModes(:, 2)), ...
        'SelectionMode', 'multiple', 'InitialValue', init, 'ListSize', [480 210]);
    if ~ok || isempty(idx)
        error('Run cancelled: no failure mode was chosen. Nothing was recorded.');
    end

    levels = strjoin(compose("%d %s", (0:numel(cfg.SeverityLevels)-1)', cfg.SeverityLevels(:)), ', ');
    prompts = {'Fan ID (one per physical fan, e.g. fan01):', ...
               char("Severity (" + levels + "):"), ...
               'Notes (what was done, e.g. "2 g added to blade 3"):'};
    answer = inputdlg(prompts, 'Label this run (2 of 2)', [1 70; 1 70; 2 70], ...
        {char(fan), num2str(sev), char(notes)});
    if isempty(answer)
        error('Run cancelled. Nothing was recorded.');
    end

    cfg.FailureMode = names(idx)';
    cfg.FanId = string(strtrim(answer{1}));
    cfg.Severity = str2double(answer{2});
    noteLines = strtrim(string(cellstr(answer{3})));
    noteLines = noteLines(noteLines ~= "");
    cfg.RunNotes = "";
    if ~isempty(noteLines), cfg.RunNotes = strjoin(noteLines, " "); end
end

function cfg = checkRunLabels(cfg)
%CHECKRUNLABELS Check and tidy a run's labels: cfg.FanId, cfg.FailureMode, cfg.Severity
%   and cfg.RunNotes. Errors before anything is recorded if a label is not valid, so a
%   typo cannot create a new failure mode in the training data.

    modes = strtrim(reshape(string(cfg.FailureMode), 1, []));
    modes = unique(modes(modes ~= ""), 'stable');
    known = cfg.FailureModes(:, 1)';
    if isempty(modes)
        error('Choose at least one failure mode: %s', strjoin(known, ', '));
    end
    unknown = modes(~ismember(modes, known));
    if ~isempty(unknown)
        error(['Unknown failure mode "%s". Choose from: %s.\nTo add a new one, add it to ' ...
            'cfg.FailureModes in daq_config.m.'], unknown(1), strjoin(known, ', '));
    end

    levels = numel(cfg.SeverityLevels);
    sev = double(cfg.Severity);
    if ~isscalar(sev) || isnan(sev) || sev ~= round(sev) || sev < 0 || sev > levels - 1
        error('Severity must be a whole number from 0 to %d (%s).', levels - 1, ...
            strjoin(compose("%d %s", (0:levels-1)', cfg.SeverityLevels(:)), ', '));
    end

    fan = strtrim(string(cfg.FanId));
    if fan == "" || contains(fan, [",", ";", """"])
        error('FanId must not be empty or contain commas, semicolons or quotes (e.g. "fan01").');
    end

    cfg.FailureMode = modes;
    cfg.Severity = sev;
    cfg.FanId = fan;
    notes = string(cfg.RunNotes);
    if isempty(notes), notes = ""; end
    cfg.RunNotes = strtrim(regexprep(strjoin(notes(:)', " "), '\s+', ' '));
end

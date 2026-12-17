function listDaqChannels()
%LISTDAQCHANNELS Print NI devices, analog input pins, terminal configs, ranges and rate limits.
    l = daqlist('ni');
    if isempty(l)
        fprintf('No NI devices found. Check NI MAX and the NI-DAQmx support package.\n');
        return;
    end
    for k = 1:height(l)
        di = l.DeviceInfo(k);
        s = di.Subsystems(strcmp({di.Subsystems.SubsystemType}, 'AnalogInput'));
        fprintf('\n%s  (%s)\n', l.DeviceID(k), l.Model(k));
        if isempty(s), fprintf('  no analog inputs\n'); continue; end
        fprintf('  Channels : %s\n', strjoin(s.ChannelNames, ', '));
        fprintf('  Terminal : %s\n', strjoin(cellstr(s.TerminalConfigsAvailable), ', '));
        r = arrayfun(@(x) sprintf('[%g %g]', x.Min, x.Max), s.RangesAvailable, 'UniformOutput', false);
        fprintf('  Ranges V : %s\n', strjoin(r, ' '));
        fprintf('  Rate S/s : %g - %g\n', s.RateLimit(1), s.RateLimit(2));
    end
    fprintf('\n');
end

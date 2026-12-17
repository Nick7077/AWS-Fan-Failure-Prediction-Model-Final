function [rpm, tach] = readTach(tach)
%READTACH Return the RPM readings that have arrived since the last call.
%   [rpm, tach] = readTach(tach) never waits: it takes whatever bytes are waiting,
%   returns each complete line that is a whole number (a column vector, oldest first)
%   and keeps any partial line for next time. Other lines, such as the ESP32's boot
%   messages, are skipped. Pass the returned tach to the next call.
%
%   fan-rpm-display sends one reading every 0.2 s, so the k-th of n readings returned
%   at time t was sent at about t - 0.2 * (n - k).
%
%   If the port fails (for example the USB cable is unplugged), it warns once, closes
%   the port and returns no readings from then on, so a recording carries on without RPM.

    rpm = zeros(0, 1);
    if isempty(tach.Device)
        return
    end
    try
        n = tach.Device.NumBytesAvailable;
        if n > 0
            tach.Buffer = [tach.Buffer, char(read(tach.Device, n, "uint8"))];
        end
    catch err
        warning('Lost the tach on %s (%s). Fan RPM is no longer being recorded.', tach.Name, err.message);
        closeTach(tach);
        tach.Device = [];
        tach.Name = tach.Name + " (lost)";
        return
    end

    last = find(tach.Buffer == newline, 1, 'last');
    if isempty(last)
        if numel(tach.Buffer) > 1000
            tach.Buffer = '';   % no line ending in 1000 bytes: not RPM output
        end
        return
    end
    lines = strtrim(splitlines(string(tach.Buffer(1:last))));
    tach.Buffer = tach.Buffer(last+1:end);
    lines = lines(~cellfun(@isempty, regexp(cellstr(lines), '^\d{1,6}$', 'once')));
    rpm = str2double(lines);
    rpm = rpm(:);
end

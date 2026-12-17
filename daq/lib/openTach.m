function tach = openTach(port, baud)
%OPENTACH Connect to the ESP32 running firmware/fan-rpm-display over USB serial.
%   tach = openTach(port, baud)
%     port  "" = no tach; "auto" = try each available serial port and use the one that
%           sends RPM numbers; or a port name such as "COM5".
%     baud  115200 for fan-rpm-display.
%   Read it with readTach and close it with closeTach.
%
%   The ESP32 can restart when its port is opened, and its RPM is smoothed (time constant
%   about 0.6 s), so this waits until 3 s of numbers have arrived and discards them. A
%   port given by name must work or this errors; with "auto", finding nothing is only a
%   warning, so a run can still be recorded without RPM.

    tach = struct('Device', [], 'Name', "not connected", 'Buffer', '');
    port = string(port);
    if port == ""
        return
    end
    auto = port == "auto";
    if auto
        candidates = serialportlist("available");
        if isempty(candidates)
            warning(['No serial ports found, so fan RPM will not be recorded. Check that the ' ...
                'ESP32 is plugged in, that Windows has its Silicon Labs CP210x driver (Device ' ...
                'Manager shows a COM port), and that no serial monitor has the port open.']);
            return
        end
    else
        candidates = port;
    end

    for p = reshape(candidates, 1, [])
        try
            dev = serialport(p, baud, "Timeout", 1);
        catch err
            if ~auto
                error('Could not open the tach port %s: %s', p, err.message);
            end
            continue
        end
        tach.Device = dev;
        tach.Name = p;
        tach.Buffer = '';
        [ok, tach] = settled(tach);
        if ok
            fprintf('Tach: ESP32 on %s\n', p);
            return
        end
        try, delete(dev); catch, end
        tach = struct('Device', [], 'Name', "not connected", 'Buffer', '');
        if ~auto
            error('%s opened but sent no RPM numbers. Is the ESP32 running fan-rpm-display?', p);
        end
    end
    warning('None of the serial ports (%s) sent RPM numbers, so fan RPM will not be recorded.', ...
        strjoin(candidates, ', '));
end

function [ok, tach] = settled(tach)
    % True once 15 readings (3 s) have arrived within 6 s. They are discarded, but the
    % partial line in tach.Buffer is kept, so the next reading starts on a line boundary.
    ok = false;
    received = 0;
    t0 = tic;
    while toc(t0) < 6
        pause(0.1);
        [rpm, tach] = readTach(tach);
        if isempty(tach.Device)
            return   % the port failed while reading
        end
        received = received + numel(rpm);
        if received >= 15
            ok = true;
            return
        end
    end
end

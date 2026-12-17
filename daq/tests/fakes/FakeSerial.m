classdef FakeSerial < handle
    %FAKESERIAL Pretend ESP32 tach on a serial port (rehearsals only): from the moment it is
    %   opened it sends one RPM line every 0.2 s, like firmware/fan-rpm-display. Its speed is
    %   fakeRig("nextTachRpm") when it is opened, plus or minus about 1 RPM.
    properties (Dependent)
        NumBytesAvailable
    end
    properties (SetAccess = private)
        Port string = ""
    end
    properties (Access = private)
        T0
        Lines = 0
        Buffer = uint8([])
        Rpm
    end
    methods
        function s = FakeSerial(port, varargin)
            s.Port = string(port);
            s.Rpm = fakeRig("nextTachRpm");
            s.T0 = tic;
        end

        function n = get.NumBytesAvailable(s)
            s.fill();
            n = numel(s.Buffer);
        end

        function b = read(s, n, type) %#ok<INUSD>
            s.fill();
            n = min(n, numel(s.Buffer));
            b = s.Buffer(1:n);
            s.Buffer(1:n) = [];
        end
    end
    methods (Access = private)
        function fill(s)
            due = floor(toc(s.T0) / 0.2);
            for k = s.Lines + 1:due
                s.Buffer = [s.Buffer, uint8(sprintf('%d\r\n', round(s.Rpm + randn)))];
            end
            s.Lines = max(s.Lines, due);
        end
    end
end

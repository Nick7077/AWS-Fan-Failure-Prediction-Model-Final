function s = serialport(port, varargin)
%SERIALPORT Rehearsal stand-in for MATLAB's serialport: a FakeSerial tach on any port name.
%   Only on the path during a rehearsal.
    s = FakeSerial(port, varargin{:});
end

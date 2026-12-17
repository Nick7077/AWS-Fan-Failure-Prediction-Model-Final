function out = fakeRig(action, name, value)
%FAKERIG The pretend rig behind the fakes in tests/fakes (rehearsals only).
%   rig = fakeRig                        the current state (a struct)
%   fakeRig("reset")                     a healthy fan at 1502 RPM, every thermocouple at 22 C
%   fakeRig("set", name, value)          e.g. fakeRig("set", "AccelB1xMg", 40)
%   rpm = fakeRig("nextTachRpm")         the speed the next opened tach port reports: the first of
%                                        RpmQueue if there is one (it is used up), else Rpm
%   fakeRig("heat", rise)                the pretend heater: from now on HeatTC's rise above the room
%                                        heads to rise (C) with time constant HeatTauS
%   rise = fakeRig("rise", when)         HeatTC's rise at those times (datenum), as FakeDaq reads it
%   State: AccelB1xMg (peak 1x on AccelB, mg), Rpm, RpmQueue, NoiseG (white noise, g RMS at the
%   card's rate), TcC (every thermocouple, C), HeatTC (the thermocouple the heater warms), HeatFrom,
%   HeatTo, HeatSince (datenum, NaN = steady at HeatTo), HeatTauS. It is kept with setappdata on
%   groot, so it lasts until MATLAB closes.

    key = 'FakeRigState';
    if nargin == 0, action = "get"; end
    if ~isappdata(groot, key) || action == "reset"
        setappdata(groot, key, struct('AccelB1xMg', 9.5, 'Rpm', 1502, 'RpmQueue', zeros(1, 0), ...
            'NoiseG', 0.005, 'TcC', 22, 'HeatTC', "TC_B", 'HeatFrom', 0, 'HeatTo', 0, 'HeatSince', NaN, ...
            'HeatTauS', 20));
    end
    rig = getappdata(groot, key);
    switch action
        case {"get", "reset"}
            out = rig;
        case "set"
            rig.(name) = value;
            setappdata(groot, key, rig);
            out = rig;
        case "nextTachRpm"
            out = rig.Rpm;
            if ~isempty(rig.RpmQueue)
                out = rig.RpmQueue(1);
                rig.RpmQueue(1) = [];
                setappdata(groot, key, rig);
            end
        case "heat"
            when = convertTo(datetime('now'), 'datenum');
            rig.HeatFrom = heatRise(rig, when);
            rig.HeatTo = name;
            rig.HeatSince = when;
            setappdata(groot, key, rig);
            out = rig;
        case "rise"
            out = heatRise(rig, name);
        otherwise
            error('Unknown fakeRig action "%s".', action);
    end
end

function rise = heatRise(rig, when)
    % A first-order approach from HeatFrom to HeatTo, starting at HeatSince.
    if ~isfield(rig, 'HeatSince') || isnan(rig.HeatSince)
        rise = zeros(size(when));
        if isfield(rig, 'HeatTo'), rise(:) = rig.HeatTo; end
        return
    end
    dt = max(0, (when - rig.HeatSince) * 86400);
    rise = rig.HeatTo + (rig.HeatFrom - rig.HeatTo) * exp(-dt / rig.HeatTauS);
end

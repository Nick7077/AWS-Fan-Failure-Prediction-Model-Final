classdef FakeChannel < handle
    %FAKECHANNEL One input channel of a FakeDaq (rehearsals only).
    properties
        Device string = ""
        Channel string = ""
        Name = ''
        TerminalConfig = 'Differential'
        Range = [-5 5]
    end
    methods
        function ch = FakeChannel(device, channel)
            if nargin > 0
                ch.Device = string(device);
                ch.Channel = string(channel);
            end
        end
    end
end

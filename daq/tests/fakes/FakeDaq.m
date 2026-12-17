classdef FakeDaq < handle
    %FAKEDAQ Pretend NI DAQ session for rehearsals: what acquireRun.m uses of daq("ni").
    %   Scans become available in real time at Rate, as on the card, and read() waits for them.
    %   PXI1Slot3 channels are accelerometers: about 2.45 V at rest, 38.9 mV/g, AccelB (ai1)
    %   along gravity with a 1x sine of fakeRig's AccelB1xMg at fakeRig's Rpm, and a tenth of
    %   it on the others. Other channels are thermocouples at fakeRig's TcC (22 C), plus on the one
    %   named HeatTC (TC_B) the pretend heater's rise (fakeRig("heat", ...)), as Type T volts against a
    %   22 C cold junction (daq_config's CjcTempC), with a few microvolts of noise.

    properties
        Rate = 1000
        ErrorOccurredFcn
        Channels = FakeChannel.empty
    end
    properties (SetAccess = private)
        Running = false
    end
    properties (Dependent)
        NumScansAvailable
    end
    properties (Access = private)
        T0 = []
        Trigger = NaN
        ScansRead = 0
        StoppedAt = 0
        Rig
        Phase = 0
    end

    methods
        function ch = addinput(d, device, channel, type) %#ok<INUSD>
            ch = FakeChannel(device, channel);
            d.Channels(end + 1) = ch;
        end

        function start(d, mode) %#ok<INUSD>
            d.Rig = fakeRig();
            d.Phase = 2 * pi * rand;
            d.ScansRead = 0;
            d.T0 = tic;
            d.Trigger = convertTo(datetime('now'), 'datenum');
            d.Running = true;
        end

        function stop(d)
            if d.Running
                d.StoppedAt = d.generated();
            end
            d.Running = false;
        end

        function n = get.NumScansAvailable(d)
            n = d.generated() - d.ScansRead;
        end

        function [data, t, trigger] = read(d, n, varargin)
            while d.Running && d.generated() - d.ScansRead < n
                pause(0.005);
            end
            n = min(n, d.generated() - d.ScansRead);
            k = d.ScansRead + (1:n)';
            d.ScansRead = d.ScansRead + n;
            t = (k - 1) / d.Rate;
            trigger = d.Trigger;
            data = d.signal(t);
        end
    end

    methods (Access = private)
        function g = generated(d)
            if isempty(d.T0)
                g = 0;
            elseif d.Running
                g = floor(toc(d.T0) * d.Rate);
            else
                g = d.StoppedAt;
            end
        end

        function v = signal(d, t)
            nCh = numel(d.Channels);
            v = zeros(numel(t), nCh);
            f = d.Rig.Rpm / 60;
            for c = 1:nCh
                ch = d.Channels(c);
                if ch.Device == "PXI1Slot3"
                    amp = d.Rig.AccelB1xMg / 1e3;
                    gravity = 0;
                    if ch.Channel == "ai1"
                        gravity = 1;
                    else
                        amp = amp / 10;
                    end
                    g = gravity + amp * sin(2 * pi * f * t + d.Phase + c) + d.Rig.NoiseG * randn(size(t));
                    zeroG = 2.45;
                    if ch.Channel == "ai1", zeroG = 2.416; end   % about daq_config's ZeroG
                    v(:, c) = zeroG + 0.0389 * g;
                else
                    v(:, c) = d.thermocoupleVolts(ch, t);
                end
            end
        end

        function v = thermocoupleVolts(d, ch, t)
            % Read fakeRig afresh: the pretend heater changes between sessions.
            rig = fakeRig();
            tempC = 22 * ones(size(t));
            if isfield(rig, 'TcC'), tempC(:) = rig.TcC; end
            if isfield(rig, 'HeatTC') && string(ch.Name) == rig.HeatTC
                tempC = tempC + fakeRig("rise", d.Trigger + t / 86400);
            end
            v = (typeTmV(tempC) - typeTmV(22)) / 1000 + 5e-6 * randn(size(t));
        end
    end
end

function mV = typeTmV(degC)
    % NIST ITS-90 Type T EMF, 0 to 400 C (the polynomial acquireRun.m uses for the cold junction).
    c = [0 3.8748106364e-2 3.3292227880e-5 2.0618243404e-7 -2.1882256846e-9 ...
         1.0997880928e-11 -3.0815758772e-14 4.5479135290e-17 -2.7512901673e-20];
    mV = polyval(fliplr(c), degC);
end

function d = daq(vendor) %#ok<INUSD>
%DAQ Rehearsal stand-in for the Data Acquisition Toolbox's daq("ni"): returns a FakeDaq,
%   which makes up signals from fakeRig in real time. Only on the path during a rehearsal.
    d = FakeDaq();
end

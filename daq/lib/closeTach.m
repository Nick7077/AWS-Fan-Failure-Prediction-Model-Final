function closeTach(tach)
%CLOSETACH Release the tach's serial port, so a serial monitor or another script can use it.
    try
        if ~isempty(tach.Device) && isvalid(tach.Device)
            delete(tach.Device);
        end
    catch
        % Nothing more can be done at shutdown.
    end
end

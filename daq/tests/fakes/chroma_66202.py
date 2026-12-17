"""Rehearsal stand-in for power_meter/chroma_66202.py: the same names acquireRun.m uses, no GPIB.

Readings are made up: about 121 V, 60 Hz and 105 W, with I and W sent 10x too high like the real
meter, so acquireRun's current correction is exercised too. Only loaded during a rehearsal
(tests/rehearseTrajectory.m points MeterDriverFolder here).
"""
import random
import types

CURRENT_SCALE_DIVISOR = 10
CURRENT_SCALED_ITEMS = {"I", "W", "VA", "VAR"}


class _ResourceManager:
    def __init__(self, *args):
        pass

    def close(self):
        pass


pyvisa = types.SimpleNamespace(ResourceManager=_ResourceManager)


class _Resource:
    def clear(self):
        pass

    def close(self):
        pass


def find_meter(manager):
    return "FAKE::12::INSTR"


def open_instrument(manager, name, timeout_ms):
    return _Resource()


class Chroma66202:
    def __init__(self, resource):
        self.resource = resource

    def identify(self):
        return "CHROMA ATE,66202,FAKE,rehearsal"

    def read(self, items, trigger=False):
        nominal = {"V": 121.0, "I": 8.7, "W": 1050.0, "PF": 0.95, "FREQ": 60.0, "VA": 1100.0, "VAR": 300.0}
        values = {item: nominal.get(item, 0.0) * (1 + random.gauss(0, 0.002)) for item in items}
        return values, []

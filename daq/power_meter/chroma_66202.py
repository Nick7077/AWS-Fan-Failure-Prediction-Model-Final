#!/usr/bin/env python3
"""Sample measurements from a Chroma 66202 digital power meter and log them to CSV.

Setup (Windows, meter connected through a Keysight/Agilent 82357B USB-GPIB adapter):
  1. Unplug the adapter, install Keysight IO Libraries Suite
     (https://www.keysight.com/find/iosuite), then plug the adapter back in.
  2. pip install -r requirements.txt

Usage:
  python chroma_66202.py --list                       Show instruments VISA can see
  python chroma_66202.py                              Find the meter, sample every 0.5 seconds
  python chroma_66202.py --gpib-address 7             Use a known GPIB address
  python chroma_66202.py --interval 0.5 --duration 60 --items V,I,W,PF
  python chroma_66202.py --measure --count 100        Trigger a new measurement per sample

Press Ctrl+C to stop. Rows are flushed to disk as they are taken.
CSV files are saved in the "data" folder next to this script.

Command syntax comes from the Chroma 66203/66204 user's manual (chapter 5), because
a 66201/66202 command reference was not available. If the combined "FETC? V,I,W" query
does not work on the meter, the script falls back to one query per item.
"""

import argparse
import csv
import math
import re
import sys
import time
from datetime import datetime
from pathlib import Path

import pyvisa
from pyvisa.errors import VisaIOError

# Item name -> query path, without the leading FETC or MEAS.
ITEM_QUERIES = {
    "V": "VOLT:RMS?",
    "VPK+": "VOLT:PEAK+?",
    "VPK-": "VOLT:PEAK-?",
    "VDC": "VOLT:DC?",
    "THDV": "VOLT:THD?",
    "I": "CURR:RMS?",
    "IPK+": "CURR:PEAK+?",
    "IPK-": "CURR:PEAK-?",
    "IDC": "CURR:DC?",
    "IS": "CURR:INR?",
    "CFI": "CURR:CRES?",
    "THDI": "CURR:THD?",
    "W": "POW:REAL?",
    "PF": "POW:PFAC?",
    "VA": "POW:APP?",
    "VAR": "POW:REAC?",
    "WDC": "POW:DC?",
    "ENEG": "POW:ENER?",
    "FREQ": "FREQ?",
}

# Quantities that can legitimately be negative. A reading of exactly -1.000 here may be
# real, so for these only an integer-formatted reply ("-1") is treated as an error code.
SIGNED_ITEMS = {"VPK-", "VDC", "IPK-", "IDC", "W", "PF", "VAR", "WDC", "ENEG"}

ERROR_CODES = {
    -1: "integration_incomplete",
    -2: "range_change_error",
    -3: "overrange",
}

# This meter's current reading is 10x too high. Real, apparent and reactive power are
# each proportional to current, so they are corrected by the same factor.
CURRENT_SCALE_DIVISOR = 10
CURRENT_SCALED_ITEMS = {"I", "W", "VA", "VAR"}

MAX_ITEMS_PER_QUERY = 10  # Manual limit for FETC?/MEAS? with an item list.
DEFAULT_ITEMS = "V,I,W,PF,FREQ"
DATA_DIR = Path(__file__).resolve().parent / "data"


class MeterError(Exception):
    """The meter could not be found or gave an unusable reply."""


def parse_values(reply):
    """Split a reply into raw value strings, with or without response headers.

    Handles "120.1,0.5", "120.1;0.5" and ":FETCH V 120.1,I 0.5".
    """
    return [
        field.split()[-1]
        for field in re.split(r"[,;]", reply.strip())
        if field.strip()
    ]


def decode_value(item, raw):
    """Convert a raw value to (number, status). Invalid readings become NaN."""
    try:
        value = float(raw)
    except ValueError:
        return math.nan, f"{item}:unparsed({raw})"

    if value in ERROR_CODES and (item not in SIGNED_ITEMS or "." not in raw):
        return math.nan, f"{item}:{ERROR_CODES[int(value)]}"
    return value, None


class Chroma66202:
    """Minimal driver for querying measurements. Does not change meter settings."""

    def __init__(self, resource):
        self.resource = resource
        self._use_combined_query = True

    def identify(self):
        idn = self.resource.query("*IDN?").strip()
        if not idn:
            raise MeterError("The instrument returned an empty reply to *IDN?.")
        return idn

    def _read_single(self, query):
        values = parse_values(self.resource.query(query))
        if not values:
            raise MeterError(f"The meter returned an empty reply to '{query}'.")
        return values[-1]

    def read(self, items, trigger=False):
        """Return ({item: value}, [status messages]) for one sample."""
        verb = "MEAS" if trigger else "FETC"
        raw_values = None
        if self._use_combined_query:
            raw_values = self._read_combined(verb, items)
        if raw_values is None:
            raw_values = [
                self._read_single(f"{verb}:{ITEM_QUERIES[item]}") for item in items
            ]

        values, statuses = {}, []
        for item, raw in zip(items, raw_values):
            values[item], status = decode_value(item, raw)
            if status:
                statuses.append(status)
        return values, statuses

    def _read_combined(self, verb, items):
        """Try the combined query. On failure, switch to per-item queries for good."""
        query = f"{verb}? {','.join(items)}"
        try:
            raw_values = parse_values(self.resource.query(query))
            if len(raw_values) == len(items):
                return raw_values
            problem = f"expected {len(items)} values, got {len(raw_values)}"
        except VisaIOError as exc:
            problem = exc.abbreviation
            self.resource.clear()  # Discard the failed query so the next one is clean.
        print(
            f"Note: '{query}' failed ({problem}); using one query per item.",
            file=sys.stderr,
        )
        self._use_combined_query = False
        return None


def open_instrument(manager, name, timeout_ms):
    resource = manager.open_resource(name)
    resource.timeout = timeout_ms
    resource.write_termination = "\n"
    resource.read_termination = "\n"
    return resource


def scan_instruments(manager, timeout_ms=2000):
    """Return [(resource name, *IDN? reply or error text)], skipping serial ports."""
    found = []
    for name in manager.list_resources():
        if name.upper().startswith("ASRL"):
            continue
        try:
            resource = open_instrument(manager, name, timeout_ms)
            try:
                found.append((name, resource.query("*IDN?").strip()))
            finally:
                resource.close()
        except VisaIOError as exc:
            found.append((name, f"<no reply: {exc.abbreviation}>"))
    return found


def find_meter(manager):
    """Return the resource name of the one attached Chroma 662xx meter."""
    instruments = scan_instruments(manager)
    meters = [
        name
        for name, idn in instruments
        if "chroma" in idn.lower() and "662" in idn
    ]
    if len(meters) == 1:
        return meters[0]
    if not meters:
        seen = "\n".join(f"  {name}: {idn}" for name, idn in instruments) or "  (none)"
        raise MeterError(
            "No Chroma 662xx meter found. VISA sees:\n"
            f"{seen}\n"
            "Check that the meter is on and the GPIB cable is seated, then pass the "
            "address shown on the meter with --gpib-address."
        )
    raise MeterError(
        f"Several Chroma meters found: {', '.join(meters)}. Choose one with --resource."
    )


def parse_items(text):
    items = [item.strip().upper() for item in text.split(",") if item.strip()]
    unknown = [item for item in items if item not in ITEM_QUERIES]
    if unknown:
        raise argparse.ArgumentTypeError(
            f"unknown item(s) {unknown}; choose from {', '.join(ITEM_QUERIES)}"
        )
    if not items:
        raise argparse.ArgumentTypeError("at least one item is required")
    if len(items) > MAX_ITEMS_PER_QUERY:
        raise argparse.ArgumentTypeError(
            f"at most {MAX_ITEMS_PER_QUERY} items are allowed per sample"
        )
    if len(set(items)) != len(items):
        raise argparse.ArgumentTypeError("items must not repeat")
    return items


def build_parser():
    parser = argparse.ArgumentParser(
        description="Log measurements from a Chroma 66202 power meter to CSV."
    )
    target = parser.add_mutually_exclusive_group()
    target.add_argument("--resource", help="VISA resource, e.g. GPIB0::7::INSTR")
    target.add_argument("--gpib-address", type=int, help="GPIB address of the meter")
    parser.add_argument(
        "--list", action="store_true", help="list visible instruments and exit"
    )
    parser.add_argument(
        "--items",
        type=parse_items,
        default=parse_items(DEFAULT_ITEMS),
        help=f"comma-separated items, up to {MAX_ITEMS_PER_QUERY} "
        f"(default {DEFAULT_ITEMS}; available: {', '.join(ITEM_QUERIES)})",
    )
    parser.add_argument(
        "--interval", type=float, default=0.50, help="seconds between samples (default 0.5)"
    )
    parser.add_argument("--duration", type=float, help="stop after this many seconds")
    parser.add_argument("--count", type=int, help="stop after this many samples")
    parser.add_argument(
        "--measure",
        action="store_true",
        help="use MEAS (wait for new data) instead of FETC (latest buffered data)",
    )
    parser.add_argument(
        "--output",
        help="CSV path; relative paths are placed in the data folder "
        "(default data/power_log_<date>_<time>.csv)",
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=5.0,
        help="query timeout in seconds; raise it for long averaging (default 5)",
    )
    parser.add_argument(
        "--visa-library", default="", help="VISA library path (default: auto-detect)"
    )
    return parser


def sample_loop(meter, args, writer, csv_file):
    """Take samples on a fixed schedule until a stop condition or Ctrl+C."""
    start = time.monotonic()
    next_time = start
    taken = 0
    skipped = 0

    while args.count is None or taken < args.count:
        if args.duration is not None and next_time - start >= args.duration:
            break
        now = time.monotonic()
        if now < next_time:
            time.sleep(next_time - now)

        timestamp = datetime.now().isoformat(timespec="milliseconds")
        elapsed = time.monotonic() - start
        values, statuses = meter.read(args.items, trigger=args.measure)
        # The meter reads current 10x too high, which carries into its power readings.
        for item in CURRENT_SCALED_ITEMS.intersection(values):
            values[item] /= CURRENT_SCALE_DIVISOR
        taken += 1

        writer.writerow(
            [timestamp, f"{elapsed:.3f}"]
            + ["" if math.isnan(values[item]) else values[item] for item in args.items]
            + [" ".join(statuses)]
        )
        csv_file.flush()

        shown = "  ".join(f"{item}={values[item]:g}" for item in args.items)
        print(f"{elapsed:9.3f}s  {shown}" + (f"  [{' '.join(statuses)}]" if statuses else ""))

        # Keep to the schedule. If a query overran, skip the slots it used up.
        next_time += args.interval
        behind = time.monotonic() - next_time
        if behind > 0:
            missed = int(behind // args.interval) + 1
            skipped += missed
            next_time += missed * args.interval

    return taken, skipped


def main(argv=None):
    parser = build_parser()
    args = parser.parse_args(argv)

    if args.interval <= 0:
        parser.error("--interval must be greater than 0")
    if args.timeout <= 0:
        parser.error("--timeout must be greater than 0")
    if args.count is not None and args.count < 1:
        parser.error("--count must be at least 1")
    if args.duration is not None and args.duration <= 0:
        parser.error("--duration must be greater than 0")

    try:
        manager = pyvisa.ResourceManager(args.visa_library)
    except (OSError, ValueError) as exc:
        print(
            f"Could not load a VISA library: {exc}\n"
            "Install Keysight IO Libraries Suite: https://www.keysight.com/find/iosuite",
            file=sys.stderr,
        )
        return 1

    try:
        if args.list:
            for name, idn in scan_instruments(manager) or [("(none found)", "")]:
                print(f"{name}  {idn}")
            return 0

        if args.gpib_address is not None:
            name = f"GPIB0::{args.gpib_address}::INSTR"
        else:
            name = args.resource or find_meter(manager)

        resource = open_instrument(manager, name, int(args.timeout * 1000))
        meter = Chroma66202(resource)
        idn = meter.identify()
        print(f"Connected to {name}: {idn}")
        if "66202" not in idn:
            print("Warning: this instrument does not report model 66202.", file=sys.stderr)

        path = DATA_DIR / (
            args.output or datetime.now().strftime("power_log_%Y%m%d_%H%M%S.csv")
        )
        path.parent.mkdir(parents=True, exist_ok=True)
        taken = skipped = 0
        with open(path, "w", newline="", encoding="utf-8") as csv_file:
            writer = csv.writer(csv_file)
            writer.writerow(["timestamp", "elapsed_s", *args.items, "status"])
            print(f"Logging to {path}. Press Ctrl+C to stop.")
            try:
                taken, skipped = sample_loop(meter, args, writer, csv_file)
            except KeyboardInterrupt:
                print("\nStopped by user. Samples already written are saved.")
                return 0
        print(f"Done: {taken} samples in {path}.")
        if skipped:
            print(
                f"Warning: {skipped} sample slots were skipped because queries took "
                "longer than --interval.",
                file=sys.stderr,
            )
        return 0
    except MeterError as exc:
        print(exc, file=sys.stderr)
        return 1
    except VisaIOError as exc:
        print(f"VISA error: {exc}", file=sys.stderr)
        return 1
    finally:
        manager.close()


if __name__ == "__main__":
    sys.exit(main())

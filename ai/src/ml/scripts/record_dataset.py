"""Saves the takes recorded by the bracelet in dataset recording mode.

The firmware must be built with DATASET_RECORDING_ENABLED true in secrets.h.
Every take arrives over USB serial as

    [TAKE] BEGIN,<take>,<scenario>,<is_fall>,<samples>,<sample_interval_ms>,<device_id>,<fw_version>
    [DATA] <take>,<sample>,<t_ms>,<ax>,<ay>,<az>,<gx>,<gy>,<gz>
    [TAKE] END,<take>,<samples>

and is appended to one CSV file, data/recorded/dataset.csv (one row per
50 Hz sample, recording_id tells the takes apart). Incomplete takes are dropped.

Usage (from the ai/ folder):
    python -m src.ml.scripts.record_dataset --list-ports
    python -m src.ml.scripts.record_dataset --port /dev/cu.usbmodem1101 --subject 1 --placement left_wrist
"""

import argparse
import csv
import re
from datetime import datetime
from pathlib import Path

import serial
from serial.tools import list_ports

from src.ml.data.prepare_dataset import ROOT_DIR


DATASET_PATH = ROOT_DIR / "data" / "recorded" / "dataset.csv"

# ax..az in g with gravity, droll/dpitch/dyaw = gyro X/Y/Z in deg/s
# (the same names as hifd_filtered.csv and FEATURE_COLUMNS)
CSV_COLUMNS = [
    "recording_id",
    "session",
    "take",
    "subject",
    "placement",
    "device_id",
    "fw_version",
    "scenario",
    "is_fall",
    "sample",
    "t_ms",
    "ax",
    "ay",
    "az",
    "droll",
    "dpitch",
    "dyaw",
]

LINE_PATTERN = re.compile(r"\[(TAKE|DATA|RECORDER)\] (.*)$")


class Take:
    def __init__(self, fields: list[str]) -> None:
        self.device_take = int(fields[0])
        self.scenario = fields[1]
        self.is_fall = int(fields[2])
        self.expected_samples = int(fields[3])
        self.sample_interval_ms = int(fields[4])
        self.device_id = fields[5]
        self.fw_version = fields[6]
        self.rows: list[list[str]] = []

    def add_row(self, fields: list[str]) -> None:
        # take, sample, t_ms, ax, ay, az, gx, gy, gz
        if int(fields[0]) == self.device_take:
            self.rows.append(fields[1:])

    def problem(self, end_samples: int) -> str | None:
        if end_samples != self.expected_samples:
            return f"END says {end_samples} samples, BEGIN said {self.expected_samples}"
        if len(self.rows) != self.expected_samples:
            return f"received {len(self.rows)} of {self.expected_samples} rows"
        if [int(row[0]) for row in self.rows] != list(range(len(self.rows))):
            return "sample numbers are not consecutive"
        return None

    def timing(self) -> tuple[float, float, int]:
        times = [int(row[1]) for row in self.rows]
        duration_s = times[-1] / 1000 if times else 0.0
        rate_hz = (len(times) - 1) / duration_s if duration_s > 0 else 0.0
        gaps = sum(
            1
            for previous, current in zip(times, times[1:])
            if current - previous > 2 * self.sample_interval_ms
        )
        return duration_s, rate_hz, gaps


def check_header(path: Path) -> None:
    if not path.exists() or path.stat().st_size == 0:
        return
    with path.open(newline="", encoding="utf-8") as file:
        header = next(csv.reader(file), [])
    if header != CSV_COLUMNS:
        raise SystemExit(f"{path} has different columns, choose another file with --out.")


# Opened and closed per take, so a crash or Ctrl+C never loses saved takes
def save_take(take: Take, take_number: int, args: argparse.Namespace,
              session: str, path: Path) -> str:
    recording_id = f"{session}_s{args.subject:02d}_t{take_number:03d}"
    new_file = not path.exists() or path.stat().st_size == 0

    with path.open("a", newline="", encoding="utf-8") as file:
        writer = csv.writer(file)
        if new_file:
            writer.writerow(CSV_COLUMNS)
        for sample, t_ms, ax, ay, az, gx, gy, gz in take.rows:
            writer.writerow([
                recording_id,
                session,
                take_number,
                args.subject,
                args.placement,
                take.device_id,
                take.fw_version,
                take.scenario,
                take.is_fall,
                sample,
                t_ms,
                ax,
                ay,
                az,
                gx,
                gy,
                gz,
            ])

    return recording_id


def print_ports() -> None:
    ports = list(list_ports.comports())
    if not ports:
        print("No serial ports found.")
    for port in ports:
        print(f"{port.device}  {port.description}")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", help="serial port of the bracelet")
    parser.add_argument("--subject", type=int, help="person wearing the bracelet")
    parser.add_argument(
        "--placement",
        default="left_wrist",
        help="where the bracelet is worn, e.g. left_wrist / right_wrist",
    )
    parser.add_argument("--baud", type=int, default=115200)
    parser.add_argument("--out", default=str(DATASET_PATH), help="CSV file the takes are appended to")
    parser.add_argument("--echo", action="store_true", help="print every serial line")
    parser.add_argument("--list-ports", action="store_true")
    args = parser.parse_args()

    if args.list_ports or not args.port:
        print_ports()
        if not args.list_ports:
            raise SystemExit("\nChoose one with --port.")
        return

    if args.subject is None:
        raise SystemExit("--subject is required.")

    session = datetime.now().strftime("%Y%m%d-%H%M%S")
    out_path = Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    check_header(out_path)

    # DTR/RTS low: opening the port must not reset the ESP32-S3
    connection = serial.Serial()
    connection.port = args.port
    connection.baudrate = args.baud
    connection.timeout = 1
    connection.dtr = False
    connection.rts = False
    connection.open()

    print(f"Listening on {args.port}, appending to {out_path} (session {session})")
    print("NEXT picks the activity, SELECT records a take. Ctrl+C to stop.")

    take: Take | None = None
    saved = 0

    try:
        while True:
            line = connection.readline().decode("utf-8", errors="replace").strip()
            if not line:
                continue
            if args.echo:
                print(line)

            match = LINE_PATTERN.search(line)
            if match is None:
                continue
            tag, body = match.groups()
            fields = body.split(",")

            if tag == "RECORDER":
                if not args.echo:
                    print(f"  device: {body}")
            elif tag == "DATA":
                if take is not None:
                    take.add_row(fields)
            elif fields[0] == "BEGIN":
                if take is not None:
                    print(f"! Take {take.device_take} ({take.scenario}) had no END, dropped")
                take = Take(fields[1:])
            elif fields[0] == "END" and take is not None:
                problem = take.problem(int(fields[2]))
                if problem is not None:
                    print(f"! Take {take.device_take} ({take.scenario}) dropped: {problem}")
                else:
                    saved += 1
                    recording_id = save_take(take, saved, args, session, out_path)
                    duration_s, rate_hz, gaps = take.timing()
                    print(
                        f"Saved #{saved} {take.scenario}: {len(take.rows)} samples, "
                        f"{duration_s:.1f} s, {rate_hz:.1f} Hz, {gaps} gaps -> {recording_id}"
                    )
                take = None
    except KeyboardInterrupt:
        print(f"\nStopped. {saved} takes of this session saved in {out_path}")
    finally:
        connection.close()


if __name__ == "__main__":
    main()

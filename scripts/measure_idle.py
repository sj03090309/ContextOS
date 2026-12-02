#!/usr/bin/env python3
"""Measure what the installed ContextOS processes cost while this Mac is in use.

macOS only. Reads kernel accounting for the running app, its MCP servers, the
widget extension and the development updater; starts, stops and changes nothing.
Leave it running for as long as the answer should cover (a working day, a night):

    python3 scripts/measure_idle.py --hours 8 --output ~/contextos-idle.json

CPU is percent of one core averaged over the whole period, memory is the
kernel's physical footprint, wakeups are how often a process left idle (the
figure that matters for battery). Battery change is reported only when the Mac
stayed on battery for the whole run. Ctrl-C ends early and still reports.
"""
import argparse
import ctypes
import datetime
import json
import os
import pathlib
import signal
import subprocess
import sys
import time


class Usage(ctypes.Structure):
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [(name, ctypes.c_uint64) for name in [
        "user_time", "system_time", "pkg_idle_wkups", "interrupt_wkups", "pageins", "wired_size",
        "resident_size", "phys_footprint", "proc_start_abstime", "proc_exit_abstime", "child_user_time",
        "child_system_time", "child_pkg_idle_wkups", "child_interrupt_wkups", "child_pageins",
        "child_elapsed_abstime", "diskio_bytesread", "diskio_byteswritten"]]


class Timebase(ctypes.Structure):
    _fields_ = [("numer", ctypes.c_uint32), ("denom", ctypes.c_uint32)]


LIBPROC = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
LIBPROC.proc_pid_rusage.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
# The kernel reports process times in Mach time units, which are not
# nanoseconds on Apple silicon (125/3 ns each).
_TIMEBASE = Timebase()
ctypes.CDLL("/usr/lib/libSystem.B.dylib").mach_timebase_info(ctypes.byref(_TIMEBASE))
NANOSECONDS_PER_TICK = _TIMEBASE.numer / _TIMEBASE.denom

GROUPS = {
    "app": "메뉴바 앱",
    "mcp": "MCP 서버",
    "widgets": "위젯",
    "dev_updater": "개발용 자동 업데이트",
}


def group_of(executable, command):
    """Classify by the program that is running, never by text in its arguments:
    a shell whose command line merely mentions one of these is not one of them."""
    if executable.endswith("/Contents/MacOS/ContextOSApp"):
        return "app"
    if executable.endswith("/contextos-mcp"):
        return "mcp"
    if executable.endswith("/ContextOSWidgets.appex/Contents/MacOS/ContextOSWidgets"):
        return "widgets"
    if "python" in os.path.basename(executable).lower():
        arguments = command.split()
        scripts = [index for index, word in enumerate(arguments) if word.endswith("/dev_auto_update.py")]
        if scripts and arguments[scripts[0] + 1:scripts[0] + 2] == ["run"]:
            return "dev_updater"
    return None


def listing(column):
    out = subprocess.run(["/bin/ps", "-axo", "pid=," + column + "="], capture_output=True, text=True, check=True).stdout
    rows = {}
    for line in out.splitlines():
        pid, _, value = line.strip().partition(" ")
        if pid.isdigit():
            rows[int(pid)] = value.strip()
    return rows


def processes():
    executables, commands = listing("comm"), listing("command")
    found = {}
    for pid, executable in executables.items():
        group = group_of(executable, commands.get(pid, ""))
        if group and pid != os.getpid():
            found[pid] = group
    return found


def usage(pid):
    value = Usage()
    if LIBPROC.proc_pid_rusage(pid, 2, ctypes.byref(value)) != 0:
        return None  # exited between listing and reading
    return {"cpu_ns": (value.user_time + value.system_time) * NANOSECONDS_PER_TICK, "footprint": value.phys_footprint,
            "wakeups": value.pkg_idle_wkups + value.interrupt_wkups, "start": value.proc_start_abstime}


def battery():
    out = subprocess.run(["/usr/bin/pmset", "-g", "batt"], capture_output=True, text=True).stdout
    percent = next((int(part.rstrip("%;")) for part in out.split() if part.rstrip(";").endswith("%")), None)
    return {"on_battery": "Battery Power" in out, "percent": percent}


def summarize(totals, elapsed, power):
    report = {"measured_seconds": round(elapsed, 1), "groups": {}}
    for group, label in GROUPS.items():
        total = totals.get(group)
        if not total:
            continue
        report["groups"][group] = {
            "label": label, "processes_seen": len(total["pids"]),
            "cpu_seconds": round(total["cpu_ns"] / 1e9, 2),
            "cpu_percent_one_core": round(total["cpu_ns"] / 1e9 / elapsed * 100, 3) if elapsed else 0,
            "max_physical_footprint_mib": round(total["footprint"] / 1048576, 1),
            "wakeups_per_second": round(total["wakeups"] / elapsed, 2) if elapsed else 0,
        }
    if power["on_battery_throughout"] and None not in (power["start_percent"], power["end_percent"]):
        report["battery_percent_change"] = power["end_percent"] - power["start_percent"]
    else:
        report["battery_percent_change"] = None  # plugged in for part of the run, or no battery
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    length = parser.add_mutually_exclusive_group()
    length.add_argument("--hours", type=float)
    length.add_argument("--minutes", type=float)
    parser.add_argument("--interval", type=float, default=60, help="seconds between samples (default 60)")
    parser.add_argument("--output", type=pathlib.Path, help="write the running report here after every sample")
    args = parser.parse_args()
    duration = (args.hours * 3600 if args.hours is not None
                else args.minutes * 60 if args.minutes is not None else 3600)
    if duration <= 0 or args.interval <= 0:
        parser.error("기간과 간격은 0보다 커야 합니다.")
    output = args.output.expanduser() if args.output else None

    stop = []
    for number in (signal.SIGINT, signal.SIGTERM):
        signal.signal(number, lambda *_: stop.append(True))

    last = {}      # (pid, process start) -> previous reading
    totals = {}    # group -> accumulated deltas
    first_power = battery()
    power = {"start_percent": first_power["percent"], "end_percent": first_power["percent"],
             "on_battery_throughout": first_power["on_battery"]}
    started = time.monotonic()
    report = {}

    def sample():
        for pid, group in processes().items():
            current = usage(pid)
            if current is None:
                continue
            key = (pid, current["start"])  # a reused pid is a different process
            total = totals.setdefault(group, {"cpu_ns": 0, "wakeups": 0, "footprint": 0, "pids": set()})
            total["pids"].add(key)
            total["footprint"] = max(total["footprint"], current["footprint"])
            previous = last.get(key)
            if previous:  # work done before the first reading is not this run's
                total["cpu_ns"] += max(0, current["cpu_ns"] - previous["cpu_ns"])
                total["wakeups"] += max(0, current["wakeups"] - previous["wakeups"])
            last[key] = current
        now = battery()
        power["end_percent"] = now["percent"]
        power["on_battery_throughout"] = power["on_battery_throughout"] and now["on_battery"]

    sample()
    if not totals:
        print("실행 중인 ContextOS 프로세스를 찾지 못했습니다. 앱을 켠 뒤 다시 실행해 주세요.", file=sys.stderr)
        return 1
    print(f"측정 시작: {datetime.datetime.now().astimezone().isoformat(timespec='seconds')}, "
          f"{duration / 3600:.2f}시간 동안 {args.interval:g}초마다 읽습니다. Ctrl-C로 일찍 끝낼 수 있습니다.", flush=True)
    while not stop and time.monotonic() - started < duration:
        remaining = duration - (time.monotonic() - started)
        deadline = time.monotonic() + min(args.interval, max(0, remaining))
        while not stop and time.monotonic() < deadline:
            time.sleep(min(1, max(0, deadline - time.monotonic())))
        sample()
        report = summarize(totals, time.monotonic() - started, power)
        if output:
            temporary = output.with_name(output.name + ".tmp")
            temporary.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n")
            temporary.replace(output)

    report = summarize(totals, time.monotonic() - started, power)
    print(json.dumps(report, ensure_ascii=False, indent=2))
    print(f"\n{report['measured_seconds'] / 3600:.2f}시간 측정 결과")
    for entry in report["groups"].values():
        print(f"- {entry['label']}: CPU 평균 {entry['cpu_percent_one_core']}% (코어 1개 기준), "
              f"최대 메모리 {entry['max_physical_footprint_mib']}MiB, 초당 깨어남 {entry['wakeups_per_second']}회, "
              f"프로세스 {entry['processes_seen']}개")
    change = report["battery_percent_change"]
    print("- 배터리: " + (f"{change:+d}%p (다른 앱의 사용량이 포함된 전체 변화)" if change is not None
                       else "전원에 연결된 구간이 있어 변화량을 내지 않았습니다."))
    return 0


if __name__ == "__main__":
    sys.exit(main())

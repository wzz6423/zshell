#!/usr/bin/env python3
"""Measure one macOS process with libproc, excluding its shells and other children."""

import argparse
import ctypes as c
import json
import math
import os
import time


# Layouts from <sys/resource.h> and <sys/proc_info.h> in the macOS SDK.
class Usage(c.Structure):
    _fields_ = [("uuid", c.c_uint8 * 16)] + [(name, c.c_uint64) for name in """
        user_time system_time pkg_idle_wkups interrupt_wkups pageins wired_size
        resident_size phys_footprint proc_start_abstime proc_exit_abstime
        child_user_time child_system_time child_pkg_idle_wkups child_interrupt_wkups
        child_pageins child_elapsed_abstime diskio_bytesread diskio_byteswritten
        cpu_time_qos_default cpu_time_qos_maintenance cpu_time_qos_background
        cpu_time_qos_utility cpu_time_qos_legacy cpu_time_qos_user_initiated
        cpu_time_qos_user_interactive billed_system_time serviced_system_time
        logical_writes lifetime_max_phys_footprint instructions cycles billed_energy
        serviced_energy interval_max_phys_footprint runnable_time
    """.split()]


class TaskInfo(c.Structure):
    _fields_ = [(name, c.c_uint64) for name in """
        virtual_size resident_size total_user total_system threads_user threads_system
    """.split()] + [(name, c.c_int32) for name in """
        policy faults pageins cow_faults messages_sent messages_received
        syscalls_mach syscalls_unix csw threadnum numrunning priority
    """.split()]


class Monitor:
    def __init__(self, pid):
        if not 1 < pid <= 2**31 - 1:
            raise ValueError("expected a non-system PID")
        self.pid = pid
        self.lib = c.CDLL("/usr/lib/libproc.dylib", use_errno=True)
        self.lib.proc_pid_rusage.argtypes = [c.c_int, c.c_int, c.POINTER(Usage)]
        self.lib.proc_pidinfo.argtypes = [c.c_int, c.c_int, c.c_uint64, c.POINTER(TaskInfo), c.c_int]
        # CPU counters use Mach absolute time even on machines where a tick is not 1 ns.
        timebase = (c.c_uint32 * 2)()
        if c.CDLL(None).mach_timebase_info(timebase) or not all(timebase):
            raise RuntimeError("mach_timebase_info failed")
        self.tick_seconds = timebase[0] / timebase[1] / 1e9
        self.start = self.read()

    def read(self):
        usage, task = Usage(), TaskInfo()
        if self.lib.proc_pid_rusage(self.pid, 4, c.byref(usage)) != 0:
            raise OSError(c.get_errno(), f"proc_pid_rusage({self.pid}): {os.strerror(c.get_errno())}")
        if self.lib.proc_pidinfo(self.pid, 4, 0, c.byref(task), c.sizeof(task)) != c.sizeof(task):
            raise RuntimeError(f"incomplete task info for PID {self.pid}")
        return time.monotonic(), usage, task

    def measure(self, start, end):
        t0, before, previous_task = start
        t1, after, task = end
        if not before.proc_start_abstime == after.proc_start_abstime == self.start[1].proc_start_abstime:
            raise RuntimeError(f"PID {self.pid} was reused")
        duration = t1 - t0
        cpu = (after.user_time - before.user_time + after.system_time - before.system_time) * self.tick_seconds
        wakeups = after.interrupt_wkups - before.interrupt_wkups
        return {
            "pid": self.pid, "seconds": duration, "cpu_seconds": cpu,
            "cpu_percent": 100 * cpu / duration, "threads": task.threadnum,
            "interrupt_wakeups": wakeups, "interrupt_wakeups_per_second": wakeups / duration,
            "idle_wakeups": after.pkg_idle_wkups - before.pkg_idle_wkups,
            "context_switches": (task.csw - previous_task.csw) % 2**32,
            "unix_syscalls": (task.syscalls_unix - previous_task.syscalls_unix) % 2**32,
            "rss_mib": after.resident_size / 2**20, "footprint_mib": after.phys_footprint / 2**20,
            "lifetime_peak_mib": after.lifetime_max_phys_footprint / 2**20,
            "disk_read_bytes": after.diskio_bytesread - before.diskio_bytesread,
            "disk_write_bytes": after.diskio_byteswritten - before.diskio_byteswritten,
            "logical_write_bytes": after.logical_writes - before.logical_writes,
        }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pid", type=int, required=True)
    parser.add_argument("--warmup", type=float, default=0)
    parser.add_argument("--interval", type=float, default=1)
    parser.add_argument("--count", type=int, default=30)
    parser.add_argument("--label", default="")
    args = parser.parse_args()
    if (not math.isfinite(args.interval) or args.interval <= 0 or args.count < 1
            or not math.isfinite(args.warmup) or args.warmup < 0):
        parser.error("interval and count must be positive, warmup must be nonnegative")
    monitor = Monitor(args.pid)
    time.sleep(args.warmup)
    start = previous = monitor.read()
    for index in range(1, args.count + 1):
        # After a suspension, start a new interval instead of emitting catch-up samples.
        time.sleep(max(0, previous[0] + args.interval - time.monotonic()))
        current = monitor.read()
        print(json.dumps(dict(label=args.label, sample=index, **monitor.measure(previous, current))), flush=True)
        previous = current
    print(json.dumps(dict(label=args.label, summary=True, **monitor.measure(start, previous))))


if __name__ == "__main__":
    main()

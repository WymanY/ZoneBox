// Run with swift script/sample_process_activity.swift <pid> <seconds>.
import Darwin
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func snapshot(_ pid: pid_t) -> rusage_info_v0 {
    var usage = rusage_info_v0()
    let result = withUnsafeMutablePointer(to: &usage) { pointer in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(pid, RUSAGE_INFO_V0, $0)
        }
    }
    guard result == 0 else { fail("proc_pid_rusage: " + String(cString: strerror(errno))) }
    return usage
}

let arguments = CommandLine.arguments
guard arguments.count == 3, let pid = pid_t(arguments[1]), pid > 0,
      let duration = Double(arguments[2]), duration.isFinite, duration > 0
else { fail("Usage: swift script/sample_process_activity.swift <pid> <seconds>") }

let before = snapshot(pid)
let start = ProcessInfo.processInfo.systemUptime
Thread.sleep(forTimeInterval: duration)
let after = snapshot(pid)
guard before.ri_proc_start_abstime == after.ri_proc_start_abstime else { fail("PID changed during sample") }
let elapsed = ProcessInfo.processInfo.systemUptime - start
var timebase = mach_timebase_info_data_t()
mach_timebase_info(&timebase)
let cpuTicks = (after.ri_user_time - before.ri_user_time) + (after.ri_system_time - before.ri_system_time)
let cpuSeconds = Double(cpuTicks) * Double(timebase.numer) / Double(timebase.denom) / 1e9
let interrupts = after.ri_interrupt_wkups - before.ri_interrupt_wkups
let packageIdle = after.ri_pkg_idle_wkups - before.ri_pkg_idle_wkups
print(String(format: "seconds=%.2f cpu_percent=%.2f interrupt_wakeups_per_second=%.2f package_idle_wakeups_per_second=%.2f",
             elapsed, 100 * cpuSeconds / elapsed, Double(interrupts) / elapsed, Double(packageIdle) / elapsed))

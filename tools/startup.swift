// Time from launch to a visible window, and the memory it then holds (macOS).
//   swiftc -O tools/startup.swift -o /tmp/startup && /tmp/startup <program> [runs]
// Each run shows the program's window briefly and ends the process.
import CoreGraphics
import Foundation

let program = CommandLine.arguments[1]
let runs = CommandLine.arguments.count > 2 ? Int(CommandLine.arguments[2])! : 5
var times: [Double] = []
var memory: [Double] = []

func footprint(_ pid: Int32) -> Double {
    var info = rusage_info_v4()
    let ok = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
    }
    return ok == 0 ? Double(info.ri_phys_footprint) / 1_048_576 : 0
}

for _ in 0..<runs {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: program)
    let start = DispatchTime.now().uptimeNanoseconds
    try! p.run()
    var shown = false
    while !shown && DispatchTime.now().uptimeNanoseconds - start < 10_000_000_000 {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]]
        shown = list.contains {
            ($0[kCGWindowOwnerPID as String] as! Int32) == p.processIdentifier && ($0[kCGWindowLayer as String] as! Int) == 0
        }
        usleep(2000)
    }
    if shown { times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000) }
    sleep(3)
    memory.append(footprint(p.processIdentifier))
    p.terminate()
    p.waitUntilExit()
    usleep(500_000)
}
func median(_ v: [Double]) -> Double { v.sorted()[v.count / 2] }
print(String(format: "%@: window after %.0f ms (min %.0f, max %.0f), footprint %.1f MB, %d runs",
             (program as NSString).lastPathComponent, median(times), times.min()!, times.max()!, median(memory), times.count))

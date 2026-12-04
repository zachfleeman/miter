// hopsamp <tileWid> <floatWid> <tilePid> <floatPid> <ms>: every ~2 ms, is the floating window in
// front of the tile, and which process is frontmost (WindowServer's view)? Prints changes.
import AppKit
@_silgen_name("GetProcessForPID") func GPFP(_ pid: pid_t, _ psn: UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
@_silgen_name("GetProcessPID") func GPP(_ psn: UnsafePointer<ProcessSerialNumber>, _ pid: UnsafeMutablePointer<pid_t>) -> OSStatus
let a = CommandLine.arguments
let tw = UInt32(a[1])!, fw = UInt32(a[2])!, tpid = pid_t(a[3])!, fpid = pid_t(a[4])!, dur = Double(a[5])! / 1000
let sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
let getFront = unsafeBitCast(dlsym(sl, "_SLPSGetFrontProcess")!, to: (@convention(c) (UnsafeMutablePointer<ProcessSerialNumber>) -> Int32).self)
func front() -> String { var p = ProcessSerialNumber(); _ = getFront(&p); var pid: pid_t = 0; _ = GPP(&p, &pid); return pid == tpid ? "tile app" : pid == fpid ? "FLOAT APP" : "other(\(pid))" }
func order() -> String {
    let ids = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]])
        .compactMap { ($0[kCGWindowLayer as String] as? Int) == 0 ? $0[kCGWindowNumber as String] as? UInt32 : nil }
    guard let i = ids.firstIndex(of: fw), let j = ids.firstIndex(of: tw) else { return "?" }
    return i < j ? "float in front" : "TILE OVER FLOAT"
}
let t0 = Date(); var last = ""; var tileOver = 0.0, floatFront = 0.0, lastT = 0.0, lastO = "", lastF = ""
while Date().timeIntervalSince(t0) < dur {
    let t = Date().timeIntervalSince(t0), o = order(), f = front()
    if lastO == "TILE OVER FLOAT" { tileOver += t - lastT }
    if lastF == "FLOAT APP" { floatFront += t - lastT }
    lastT = t; lastO = o; lastF = f
    let line = "\(o) | front: \(f)"
    if line != last { print(String(format: "%6.1f ms  ", t * 1000) + line); last = line }
    usleep(2000)
}
print(String(format: "TOTAL tile over float %.0f ms, float app frontmost %.0f ms", tileOver * 1000, floatFront * 1000))

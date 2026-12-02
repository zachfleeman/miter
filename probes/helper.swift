// helper — spawns test windows and executes commands appended to a command
// file (polled, so any shell can drive it). Prints machine-readable lines.
//
//   helper <count> <cmdfile> [--quiet] [--dylib <path>]
//
// Modes:
//   default: standard titled windows (a tiling WM will manage them)
//   --quiet: borderless floating panels (tiling WMs ignore them)
//
// Commands (one per line appended to <cmdfile>):
//   move <idx> <x> <y>     setFrameOrigin; prints MOVED with timestamps
//   front <idx>            orderFrontRegardless
//   selftest <alt_space>   run sls_run_matrix() IN-PROCESS on window 0
//   stop                   terminate

import AppKit
import Darwin

func nowNS() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
func emit(_ s: String) { print(s); fflush(stdout) }

let args = CommandLine.arguments
guard args.count >= 3 else {
    FileHandle.standardError.write("usage: helper <count> <cmdfile> [--quiet] [--dylib <path>]\n".data(using: .utf8)!)
    exit(2)
}
let count = Int(args[1]) ?? 1
let cmdfile = args[2]
let quiet = args.contains("--quiet")
var dylibPath: String? = nil
if let i = args.firstIndex(of: "--dylib"), i + 1 < args.count { dylibPath = args[i + 1] }
// --slow-resize <ms>: block the main thread on every size change, like a heavy
// app re-laying-out (Music measured 70–114 ms per resize).
var slowResizeMS: Double = 0
if let i = args.firstIndex(of: "--slow-resize"), i + 1 < args.count { slowResizeMS = Double(args[i + 1]) ?? 0 }

final class SlowContent: NSView {
    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed && slowResizeMS > 0 { usleep(useconds_t(slowResizeMS * 1000)) }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(quiet ? .accessory : .regular)

var windows: [NSWindow] = []

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) {
        let colors: [NSColor] = [.systemRed, .systemBlue, .systemGreen, .systemOrange]
        for i in 0..<count {
            let rect = NSRect(x: 120 + i * 60, y: 120 + i * 40, width: 420, height: 320)
            let style: NSWindow.StyleMask = quiet
                ? (args.contains("--resizable") ? [.borderless, .resizable] : [.borderless])
                : [.titled, .closable, .miniaturizable, .resizable]
            let w = NSWindow(contentRect: rect, styleMask: style, backing: .buffered, defer: false)
            w.title = "probe-\(i)"
            w.isReleasedWhenClosed = false
            w.backgroundColor = colors[i % colors.count].withAlphaComponent(0.9)
            if slowResizeMS > 0 { w.contentView = SlowContent() }
            if quiet {
                w.level = .floating
                w.collectionBehavior = [.ignoresCycle, .stationary]
            }
            w.orderFrontRegardless()
            windows.append(w)
            emit("WIN idx=\(i) wid=\(w.windowNumber) t=\(nowNS())")
        }
        emit("READY pid=\(getpid()) quiet=\(quiet) t=\(nowNS())")
        startCommandPoller()
    }
}

typealias MatrixFn = @convention(c) (UInt32, UInt64, Int32) -> Int32
typealias SpacesFn = @convention(c) () -> UInt64

func runSelftest(altSpace: UInt64) {
    guard let path = dylibPath, let h = dlopen(path, RTLD_NOW) else {
        emit("SELFTEST error dlopen failed: \(String(cString: dlerror()))")
        return
    }
    guard let sym = dlsym(h, "sls_run_matrix") else {
        emit("SELFTEST error dlsym sls_run_matrix")
        return
    }
    let fn = unsafeBitCast(sym, to: MatrixFn.self)
    let wid = UInt32(windows[0].windowNumber)
    // restore_level: quiet windows float (kCGFloatingWindowLevel=3), else normal 0
    let restoreLevel: Int32 = quiet ? 3 : 0
    emit("SELFTEST begin wid=\(wid) t=\(nowNS())")
    _ = fn(wid, altSpace, restoreLevel)
    emit("SELFTEST end t=\(nowNS())")
    windows[0].orderFrontRegardless() // re-assert after order-out test
}

var cmdOffset: UInt64 = 0
func startCommandPoller() {
    FileManager.default.createFile(atPath: cmdfile, contents: nil)
    DispatchQueue.global().async {
        while true {
            usleep(50000)
            guard let fh = FileHandle(forReadingAtPath: cmdfile) else { continue }
            fh.seek(toFileOffset: cmdOffset)
            let data = fh.readDataToEndOfFile()
            fh.closeFile()
            if data.isEmpty { continue }
            cmdOffset += UInt64(data.count)
            guard let text = String(data: data, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n") {
                let parts = line.split(separator: " ").map(String.init)
                guard let cmd = parts.first else { continue }
                DispatchQueue.main.async {
                    switch cmd {
                    case "move":
                        guard parts.count == 4, let i = Int(parts[1]),
                              let x = Double(parts[2]), let y = Double(parts[3]),
                              i < windows.count else { return }
                        let t0 = nowNS()
                        windows[i].setFrameOrigin(NSPoint(x: x, y: y))
                        emit("MOVED idx=\(i) t0=\(t0) t1=\(nowNS())")
                    case "report":
                        for (i, w) in windows.enumerated() {
                            let f = w.frame
                            emit("REPORT idx=\(i) wid=\(w.windowNumber) appframe=\(Int(f.origin.x)),\(Int(f.origin.y)) \(Int(f.width))x\(Int(f.height)) t=\(nowNS())")
                        }
                    case "front":
                        if parts.count == 2, let i = Int(parts[1]), i < windows.count {
                            windows[i].orderFrontRegardless()
                        }
                    case "fs":
                        if parts.count == 2, let i = Int(parts[1]), i < windows.count {
                            windows[i].collectionBehavior.insert(.fullScreenPrimary)
                            windows[i].toggleFullScreen(nil)
                            emit("FS idx=\(i) t=\(nowNS())")
                        }
                    case "selftest":
                        let alt = parts.count >= 2 ? (UInt64(parts[1]) ?? 0) : 0
                        runSelftest(altSpace: alt)
                    case "stop":
                        emit("STOPPING t=\(nowNS())")
                        app.terminate(nil)
                    default:
                        emit("UNKNOWN \(line)")
                    }
                }
            }
        }
    }
}

let delegate = AppDelegate()
app.delegate = delegate
app.run()

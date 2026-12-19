import AppKit
import MachO

/// Hides the windows of workspaces that aren't showing in a Space of Miter's own that's never
/// shown, instead of parking them at a display corner. WindowManager's "bridged operation" does it
/// for another app's window (macOS 26+; yabai moves windows between Spaces this way); the plain
/// SkyLight call is refused. Frames are untouched (a hidden window can still be laid out), a
/// window's sheets and child windows go with it, its app can't bring it back by itself, and if
/// Miter dies they come back on their own. See CLAUDE.md. Behind `hide_in_space` for now.
/// An Int any thread can read.
final class AtomicCount: @unchecked Sendable {
    private var lock = os_unfair_lock()
    private var value = 0
    func set(_ n: Int) { os_unfair_lock_lock(&lock); value = n; os_unfair_lock_unlock(&lock) }
    func load() -> Int { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return value }
}

@MainActor
final class SpaceHider {
    static let shared = SpaceHider()

    private typealias PerformFn = @convention(c) (AnyObject) -> Void
    private typealias InitFn = @convention(c) (AnyObject, Selector, UInt64, NSArray, UInt32) -> Unmanaged<AnyObject>?
    private typealias SpaceCreateFn = @convention(c) (Int32, Int32, Int32) -> UInt64
    private typealias SpaceDestroyFn = @convention(c) (Int32, UInt64) -> Int32
    private typealias SpacesForFn = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    private typealias MainConnFn = @convention(c) () -> Int32

    private let perform: PerformFn?
    private let initOp: InitFn?
    private let create: SpaceCreateFn?
    private let destroy: SpaceDestroyFn?
    private let spacesFor: SpacesForFn?
    private let cid: Int32
    private var space: UInt64 = 0

    private init() {
        let sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
        func sym<T>(_ n: String, _: T.Type) -> T? { dlsym(sl, n).map { unsafeBitCast($0, to: T.self) } }
        create = sym("SLSSpaceCreate", SpaceCreateFn.self)
        destroy = sym("SLSSpaceDestroy", SpaceDestroyFn.self)
        spacesFor = sym("SLSCopySpacesForWindows", SpacesForFn.self)
        cid = sym("SLSMainConnectionID", MainConnFn.self)?() ?? 0
        perform = SpaceHider.localSymbol("SkyLight.framework",
            "__ZL54SLSPerformAsynchronousBridgedWindowManagementOperationP47SLSAsynchronousBridgedWindowManagementOperation")
            .map { unsafeBitCast($0, to: PerformFn.self) }
        initOp = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "objc_msgSend").map { unsafeBitCast($0, to: InitFn.self) }
    }

    /// Everything it needs is there (macOS 26+; the entry point isn't exported and may go).
    var available: Bool {
        perform != nil && initOp != nil && create != nil && spacesFor != nil
            && NSClassFromString("SLSBridgedSpaceAddWindowsAndRemoveFromSpacesOperation") != nil
    }

    /// Tests (`simulate-fault space-hide`): hiding does nothing, as if the operation stopped working.
    nonisolated static let failHides = AtomicCount()

    /// Takes `wids` off screen, into our Space (made once).
    func hide(_ wids: [CGWindowID]) {
        guard available, !wids.isEmpty, SpaceHider.failHides.load() == 0 else { return }
        if space == 0 { space = create?(cid, 1, 0) ?? 0 }
        guard space != 0 else { return }
        move(wids, to: space)
    }

    /// Puts `wids` on `target` (a display's desktop Space).
    func show(_ wids: [CGWindowID], on target: UInt64) {
        guard available, !wids.isEmpty, target != 0 else { return }
        move(wids, to: target)
    }

    /// The Spaces `wid` is on (empty while hidden here).
    func spaces(of wid: CGWindowID) -> [UInt64] {
        guard let spacesFor, let a = spacesFor(cid, 7, [wid] as CFArray)?.takeRetainedValue() as? [NSNumber] else { return [] }
        return a.map(\.uint64Value)
    }

    /// While windows are hidden here, a main thread that stops answering for `seconds` makes Miter
    /// exit on purpose: the WindowServer gives the windows back when it goes, and launchd starts it
    /// again (KeepAlive on a failed exit). A hung Miter would otherwise keep them hidden.
    nonisolated func startWatchdog(seconds: Double, armed: @escaping @Sendable () -> Bool) {
        let pong = AtomicCount()                       // when main last answered, in ms
        pong.set(Int(nowNS() / 1_000_000))
        Thread.detachNewThread {
            while true {
                Thread.sleep(forTimeInterval: 1)
                DispatchQueue.main.async { pong.set(Int(nowNS() / 1_000_000)) }
                let silent = Double(Int(nowNS() / 1_000_000) - pong.load()) / 1000
                if silent > seconds, armed() {
                    let msg = "main thread not answering for \(Int(silent)) s with windows hidden in our Space: exiting so they come back\n"
                    FileHandle.standardOutput.write(msg.data(using: .utf8)!)
                    _exit(3)
                }
            }
        }
    }

    /// Our Space goes (after every window is shown again).
    func tearDown() {
        if space != 0 { _ = destroy?(cid, space); space = 0 }
    }

    private func move(_ wids: [CGWindowID], to sid: UInt64) {
        guard let perform, let initOp,
              let cls = NSClassFromString("SLSBridgedSpaceAddWindowsAndRemoveFromSpacesOperation") as? NSObject.Type,
              let allocated = cls.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue(),
              let op = initOp(allocated, NSSelectorFromString("initWithSpaceID:windows:options:"), sid,
                              wids.map { NSNumber(value: $0) } as NSArray, 7)?.takeRetainedValue() else { return }
        perform(op)
    }

    /// A symbol that isn't exported, from the image's symbol table (as yabai and JankyBorders find it).
    private static func localSymbol(_ imageSuffix: String, _ name: String) -> UnsafeMutableRawPointer? {
        for i in 0..<_dyld_image_count() {
            guard let cname = _dyld_get_image_name(i), String(cString: cname).hasSuffix(imageSuffix + "/Versions/A/SkyLight")
                    || String(cString: cname).contains(imageSuffix),
                  let header = _dyld_get_image_header(i) else { continue }
            let slide = _dyld_get_image_vmaddr_slide(i)
            var cmd = UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
            var linkedit: UnsafePointer<segment_command_64>?, symtab: UnsafePointer<symtab_command>?
            for _ in 0..<header.pointee.ncmds {
                let lc = cmd.assumingMemoryBound(to: load_command.self)
                if lc.pointee.cmd == UInt32(LC_SEGMENT_64) {
                    let seg = cmd.assumingMemoryBound(to: segment_command_64.self)
                    if withUnsafeBytes(of: seg.pointee.segname, { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }) == "__LINKEDIT" { linkedit = seg }
                } else if lc.pointee.cmd == UInt32(LC_SYMTAB) {
                    symtab = cmd.assumingMemoryBound(to: symtab_command.self)
                }
                cmd = cmd.advanced(by: Int(lc.pointee.cmdsize))
            }
            guard let linkedit, let symtab,
                  let base = UnsafeRawPointer(bitPattern: Int(linkedit.pointee.vmaddr) - Int(linkedit.pointee.fileoff) + slide) else { return nil }
            let syms = base.advanced(by: Int(symtab.pointee.symoff)).assumingMemoryBound(to: nlist_64.self)
            let strs = base.advanced(by: Int(symtab.pointee.stroff)).assumingMemoryBound(to: CChar.self)
            for s in 0..<Int(symtab.pointee.nsyms) {
                let entry = syms[s]
                if strcmp(strs.advanced(by: Int(entry.n_un.n_strx)), name) == 0 {
                    return UnsafeMutableRawPointer(bitPattern: Int(entry.n_value) + slide)
                }
            }
            return nil
        }
        return nil
    }
}

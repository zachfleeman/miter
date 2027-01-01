import AppKit
@preconcurrency import ApplicationServices
import LayoutCore
import os

/// A window as discovered on an app's AX thread.
struct DiscoveredWindow: Sendable {
    let wid: WindowID
    let frame: Rect          // AX global coordinates (top-left origin)
    let resizable: Bool
    let title: String
    var dialog = false       // managed, always floating
    /// The minimum size the app gives the WindowServer (NSWindow minSize and the like), read once.
    var minSize: CGSize? = nil
    /// WindowServer resolved corner radius, read off-main alongside `minSize`.
    var cornerRadius: CGFloat? = nil
    /// WindowServer window level (0 normal, 3 floating, 8 modal), read once off-main.
    var level: Int? = nil
    /// Finder window rooted on a mounted `/Volumes/...` volume (e.g. DMG disk image): float to keep artwork & size.
    var dmgVolume: Bool = false
    /// New Finder window whose `AXDocument` wasn't readable at inspect time: provisionally float until re-check.
    var dmgDocPending: Bool = false
}

/// Dialog subroles: managed as floating windows, never tiled.
let dialogSubroles: Set<String> = ["AXDialog", "AXSystemDialog"]
/// File pickers claim to be standard windows; AXIdentifier tells them apart.
let dialogIdentifiers: Set<String> = ["open-panel", "save-panel"]

/// One per app. All of its AX calls run on a private serial queue, so a hung
/// app blocks only itself, never the main thread.
final class AppWorker: @unchecked Sendable {   // guarded by `queue` and `lock`
    let pid: pid_t
    let name: String
    let bundleID: String?
    /// Cached `activationPolicy == .regular` at registration (avoids `launchservicesd` XPC on hot path).
    var isRegular: Bool
    private static let frontFocusWorkloop = Workgroup.shared.makeWorkloop(label: "miter.focus.front")
    private static let frontFocusInFlight = OSAllocatedUnfairLock(initialState: 0)

    private let queue: DispatchQueue
    private let focusQueue: DispatchQueue
    private let axApp: AXUIElement
    private let psn: ProcessSerialNumber?

    /// Result of reading an app's `kAXFocusedWindowAttribute`, distinguishing transient AX errors/
    /// timeouts from a genuine "no focused window" (so timeouts never drop the focus border).
    enum FocusedWindowResult: Sendable {
        case window(WindowID)
        case none
        case error

        var windowID: WindowID? {
            if case .window(let wid) = self { return wid }
            return nil
        }
    }

    // Queue-owned state.
    private var elements: [WindowID: AXUIElement] = [:]
    private var elementToWid: [AXUIElement: WindowID] = [:]
    // Queue-owned raw AX channels (`deinit` runs only once `queue` blocks capturing `self` have drained).
    private var rawChans: [WindowID: UnsafeMutableRawPointer] = [:]
    private var rawFailedWids: Set<WindowID> = []
    private var lastApplied: [WindowID: Rect] = [:]
    private var generation: [WindowID: Int] = [:]
    private var landedGen: [WindowID: Int] = [:]
    private var prePlacedWids: Set<WindowID> = []

    /// Finder window document check for mounted volumes (`/Volumes/...`, e.g. DMGs and USB installers):
    /// returns `(onVolume, knownDoc)`. One extra AX read only on Finder windows, on the worker queue.
    nonisolated static func finderVolumeInfo(_ el: AXUIElement) -> (onVolume: Bool, knownDoc: Bool) {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXDocumentAttribute as CFString, &v) == .success,
              let raw = v as? String, !raw.isEmpty else { return (false, false) }
        let url: URL?
        if raw.hasPrefix("file://") {
            url = URL(string: raw) ?? URL(fileURLWithPath: String(raw.dropFirst(7)))
        } else if raw.hasPrefix("file:") {
            url = URL(string: raw)
        } else {
            url = URL(fileURLWithPath: raw)
        }
        guard let p = url?.path, !p.isEmpty else { return (false, false) }
        let realPath = (p as NSString).resolvingSymlinksInPath
        var st = statfs()
        guard statfs(realPath, &st) == 0 else { return (false, false) }
        let mp = withUnsafePointer(to: &st.f_mntonname) {
            String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
        }
        return (mp.hasPrefix("/Volumes/"), true)
    }

    /// Re-reads a Finder window's `AXDocument` volume status off main after a short delay (for windows
    /// whose metadata wasn't ready at `inspectCreated`). Callback runs on main with `(onVolume, knownDoc)`.
    func recheckFinderVolume(_ wid: WindowID, delay: TimeInterval, done: @escaping @MainActor @Sendable (Bool, Bool) -> Void) {
        queue.asyncAfter(deadline: .now() + delay) { [self] in
            guard let el = elements[wid] else {
                DispatchQueue.main.async { MainActor.assumeIsolated { done(false, false) } }
                return
            }
            AXUIElementSetMessagingTimeout(el, AppWorker.messagingTimeout)
            let info = Self.finderVolumeInfo(el)
            DispatchQueue.main.async { MainActor.assumeIsolated { done(info.onVolume, info.knownDoc) } }
        }
    }

    private var cachedIsSDK26: Bool?
    private var manualAXEnabled = false
    // Lock-guarded mirror of `elements` + EUI warmth so `focusQueue` and `@MainActor` never block on `queue`.
    private var axElementsCache: [WindowID: AXUIElement] = [:]
    private var axElementToWidCache: [AXUIElement: WindowID] = [:]
    private var euiWarmUntil: UInt64 = 0
    private var lastPrewarmAt: UInt64 = 0
    private var euiPrewarmBackoffUntil: UInt64 = 0   // lock-guarded; separate from euiWarmUntil (errors never mark EUI warm)

    /// O(1) lock-guarded lookup for `kAXUIElementDestroyedNotification` (works even after the
    /// remote AXUIElement is dead and `_AXUIElementGetWindow` fails).
    func cachedWindowID(for el: AXUIElement) -> WindowID? {
        lock.lock(); defer { lock.unlock() }
        return axElementToWidCache[el]
    }

    private func isSDK26Cached() -> Bool {
        if let cached = cachedIsSDK26 { return cached }
        let v = Workgroup.shared.sdkMajorVersion(for: pid) >= 26
        cachedIsSDK26 = v
        return v
    }

    // Main-thread-owned.
    var observer: AXObserver?
    /// Non-zero when the app explicitly denied AX access (`kAXErrorAPIDisabled`, e.g. macOS 27.3 per-app grant).
    let apiDenied = AtomicCount()

    /// Per-call AX timeout for this app.
    static let messagingTimeout: Float = 0.25

    init(app: NSRunningApplication) {
        pid = app.processIdentifier
        name = app.localizedName ?? "pid \(app.processIdentifier)"
        bundleID = app.bundleIdentifier
        isRegular = app.activationPolicy == .regular
        queue = Workgroup.shared.makeWorkloop(label: "ax.\(name)")
        focusQueue = Workgroup.shared.makeWorkloop(label: "ax.\(name).focus")
        axApp = AXUIElementCreateApplication(pid)
        var resolvedPSN = ProcessSerialNumber()
        psn = GetProcessForPID(pid, &resolvedPSN) == 0 ? resolvedPSN : nil
        AXUIElementSetMessagingTimeout(axApp, AppWorker.messagingTimeout)
        // Do NOT set `AXManualAccessibility = true` eagerly: Electron/Chromium apps expose top-level
        // NSWindow AX attributes via AppKit natively, whereas `AXManualAccessibility` forces full
        // Blink DOM AX tree serialization across every renderer on every resize. Enabled lazily
        // only if an on-screen window is missing from `AXWindows` or `AXCloseButton` is unavailable.
    }

    /// Lazily enables `AXManualAccessibility` once per app (for Electron/CEF/Java apps that hide
    /// windows or close buttons until requested).
    func enableManualAccessibility(then: (@MainActor @Sendable () -> Void)? = nil) {
        urgent { [self] in
            if !manualAXEnabled {
                manualAXEnabled = true
                AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            }
            if let then { DispatchQueue.main.async { then() } }
        }
    }

    deinit {
        for (_, ch) in rawChans { RawAX.destroyChannel(ch) }
    }

    /// Queue only. Returns a live raw AX channel for `wid` (or nil to use public sync AX).
    private func rawChan(for wid: WindowID, el: AXUIElement) -> UnsafeMutableRawPointer? {
        guard RawAX.isSupported, !rawFailedWids.contains(wid) else { return nil }
        if let ch = rawChans[wid] {
            if RawAX.matches(ch, el: el) {
                return ch
            }
            RawAX.destroyChannel(ch)
            rawChans.removeValue(forKey: wid)
        }
        guard let ch = RawAX.createChannel(for: el) else { return nil }
        rawChans[wid] = ch
        return ch
    }

    /// Queue only. Destroys any raw channel for a removed window.
    private func dropRawChan(_ wid: WindowID, clearFailure: Bool = true) {
        if let ch = rawChans.removeValue(forKey: wid) {
            RawAX.destroyChannel(ch)
        }
        if clearFailure { rawFailedWids.remove(wid) }
    }

    /// Synchronously releases any held `AXEnhancedUserInterface = false` lease before Miter exits
    /// or drops the app (bounded wait so hung apps can never stall exit).
    func releaseQuietLeaseSync(timeout: Double = 0.05) {
        let sem = DispatchSemaphore(value: 0)
        queue.async { [self] in
            euiRestoreWork?.cancel()
            euiRestoreWork = nil
            euiCheckedUntil = 0
            lock.lock(); euiWarmUntil = 0; lock.unlock()
            if euiHeldOff {
                euiHeldOff = false
                AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + timeout)
    }

    var appElement: AXUIElement { axApp }

    // MARK: Discovery

    /// Enumerate the app's windows and deliver them on main: the manageable ones (nil if the
    /// app didn't answer), its focused window, whether it's the front process, skipped windows
    /// with reasons, `stuck` ones whose attributes timed out, the off-main on-screen window map,
    /// and (only when tracked windows went unlisted) the off-main existing-window set.
    /// `launching`: uses a short 40 ms AX timeout so cold-launching apps never wedge `worker.queue`
    /// for 250 ms right as their first window maps onto screen.
    func discover(launching: Bool = false, preserveHidden: Bool = false,
                  _ done: @escaping @MainActor ([DiscoveredWindow]?, WindowID?, Bool, Bool, [WindowID: String], Set<WindowID>, [WindowID: pid_t], Set<WindowID>?) -> Void) {
        urgent { [self] in
            if launching { AXUIElementSetMessagingTimeout(axApp, 0.04) }
            defer { if launching { AXUIElementSetMessagingTimeout(axApp, AppWorker.messagingTimeout) } }
            _ = isSDK26Cached()
            var found: [DiscoveredWindow] = []
            var skipped: [WindowID: String] = [:]
            var stuck = Set<WindowID>()
            var seen = Set<WindowID>()
            var wins: [AXUIElement] = []
            var hierRoot: NSDictionary?
            var hierFocused: WindowID?
            var haveFocused = false
            var usedHierarchy = false

            // Single-IPC hierarchy fetch (6-10x faster than per-window attribute calls).
            if AppWorker.failBatch.load() == 0, let copyHierarchy = HIServices.copyHierarchy {
                var hRaw: CFTypeRef?
                let opts: CFDictionary = ["AXCHAA": [kAXWindowsAttribute], "AXCHMD": 1, "AXCHRE": true] as CFDictionary
                let hErr = copyHierarchy(axApp, AppWorker.hierarchyAttrs as CFArray, opts, &hRaw)
                if hErr == .apiDisabled || hErr == .cannotComplete {
                    apiDenied.set(hErr == .apiDisabled ? 1 : 0)
                    let onScreenMap = WindowManager.onScreenWindows()
                    let front = SkyLight.isFrontProcess(pid)
                    let hiddenApp = NSRunningApplication(processIdentifier: pid)?.isHidden ?? false
                    DispatchQueue.main.async { done(nil, nil, front, hiddenApp, [:], [], onScreenMap, nil) }
                    return
                }
                if hErr == .success, let dict = hRaw as? NSDictionary,
                   let appEntry = dict.object(forKey: axApp) as? NSDictionary,
                   let winEntry = appEntry.object(forKey: kAXWindowsAttribute) as? NSDictionary {
                    if let wErr = AppWorker.hierarchyError(winEntry),
                       wErr != .noValue && wErr != .attributeUnsupported {
                        apiDenied.set(wErr == .apiDisabled ? 1 : 0)
                        let onScreenMap = WindowManager.onScreenWindows()
                        let front = SkyLight.isFrontProcess(pid)
                        let hiddenApp = NSRunningApplication(processIdentifier: pid)?.isHidden ?? false
                        DispatchQueue.main.async { done(nil, nil, front, hiddenApp, [:], [], onScreenMap, nil) }
                        return
                    }
                    apiDenied.set(0)
                    wins = winEntry.object(forKey: "value") as? [AXUIElement] ?? []
                    if let fEntry = appEntry.object(forKey: kAXFocusedWindowAttribute) as? NSDictionary,
                       let fVal = fEntry.object(forKey: "value"),
                       CFGetTypeID(fVal as CFTypeRef) == AXUIElementGetTypeID() {
                        let fel = fVal as! AXUIElement
                        if let cached = elementToWid[fel] {
                            hierFocused = cached
                        } else {
                            var fw: CGWindowID = 0
                            if _AXUIElementGetWindow(fel, &fw) == .success { hierFocused = fw }
                        }
                    }
                    haveFocused = true
                    hierRoot = dict
                    usedHierarchy = true
                }
            }

            if !usedHierarchy {
                var value: CFTypeRef?
                let err = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &value)
                if err != .success && err != .noValue && err != .attributeUnsupported {
                    apiDenied.set(err == .apiDisabled ? 1 : 0)
                    let onScreenMap = WindowManager.onScreenWindows()
                    let front = SkyLight.isFrontProcess(pid)
                    let hiddenApp = NSRunningApplication(processIdentifier: pid)?.isHidden ?? false
                    DispatchQueue.main.async { done(nil, nil, front, hiddenApp, [:], [], onScreenMap, nil) }
                    return
                }
                apiDenied.set(0)
                if err == .success, let w = value as? [AXUIElement] { wins = w }
            }

            for w in wins {
                var wid: CGWindowID = 0
                if let cached = elementToWid[w], !seen.contains(cached) {
                    wid = cached
                } else {
                    // May fail transiently; a later rescan picks it up.
                    guard _AXUIElementGetWindow(w, &wid) == .success, wid != 0 else { continue }
                    elementToWid[w] = wid
                }
                var batch: [AnyObject?]?
                if let winDict = hierRoot?.object(forKey: w) as? NSDictionary {
                    var timedOut = false
                    var vals: [AnyObject?] = []
                    vals.reserveCapacity(AppWorker.discoverAttrs.count)
                    for name in AppWorker.discoverAttrs {
                        let attrEntry = winDict.object(forKey: name) as? NSDictionary
                        if AppWorker.hierarchyError(attrEntry) == .cannotComplete {
                            timedOut = true
                            break
                        }
                        vals.append(attrEntry?.object(forKey: "value") as AnyObject?)
                    }
                    if timedOut {
                        stuck.insert(wid); seen.insert(wid)   // didn't answer: ask again later
                        continue
                    }
                    batch = vals
                }
                if batch == nil {
                    // Everything about the window in one round trip (one call per attribute was ~10).
                    var axErr = AXError.success
                    batch = AppWorker.failBatch.load() > 0 ? nil : attributes(w, AppWorker.discoverAttrs, error: &axErr)
                    if batch == nil, AppWorker.failBatch.load() > 0 { axErr = .failure }
                    if batch == nil, axErr == .cannotComplete {
                        stuck.insert(wid); seen.insert(wid)   // didn't answer: ask again later
                        continue
                    }
                    // The batched call refused for another reason: one attribute at a time, as before.
                    if batch == nil { batch = AppWorker.discoverAttrs.map { name -> AnyObject? in
                        var v: CFTypeRef?
                        return AXUIElementCopyAttributeValue(w, name as CFString, &v) == .success ? v : nil
                    } }
                }
                guard let a = batch else { continue }
                let role = a[0] as? String, subrole = a[1] as? String ?? ""
                let minimized = (a[3] as? NSNumber)?.boolValue == true, fullscreen = (a[4] as? NSNumber)?.boolValue == true
                let dialog = dialogSubroles.contains(subrole) || dialogIdentifiers.contains(a[2] as? String ?? "")
                guard role == (kAXWindowRole as String),
                      subrole == (kAXStandardWindowSubrole as String) || dialog,
                      !minimized, !fullscreen,
                      let frame = AppWorker.rect(a[5], a[6]) else {
                    skipped[wid] = "\(role ?? "?")/\(a[1] as? String ?? "?")" + (minimized ? " minimised" : "") + (fullscreen ? " fullscreen" : "")
                    continue
                }
                let resizable: Bool
                if dialog {
                    resizable = false
                } else if resizableCache[wid] == true {
                    resizable = true
                } else {
                    var settable: DarwinBoolean = false
                    AXUIElementIsAttributeSettable(w, kAXSizeAttribute as CFString, &settable)
                    resizable = settable.boolValue
                    if resizable { resizableCache[wid] = true }
                }
                AXUIElementSetMessagingTimeout(w, AppWorker.messagingTimeout)
                // Carried on every scan once read. Single `SLSWindowQueryWindows` iterator fetches
                // both `minSize` and `cornerRadius`; `limitReads` retries up to 6 scans for late limits.
                if (limits[wid] == nil && limitReads[wid, default: 0] < 6) || cornersCache[wid] == nil {
                    limitReads[wid, default: 0] += 1
                    if let meta = SkyLight.windowMetadata(wid) {
                        if limits[wid] == nil { limits[wid] = meta.min }
                        if cornersCache[wid] == nil { cornersCache[wid] = meta.corner }
                    }
                }
                if levelsCache[wid] == nil { levelsCache[wid] = SkyLight.level(wid) }
                elements[wid] = w
                lock.lock(); axElementsCache[wid] = w; axElementToWidCache[w] = wid; lock.unlock()
                lastSeen[wid] = frame
                seen.insert(wid)
                let isFinder = bundleID == "com.apple.finder"
                let volInfo = isFinder ? Self.finderVolumeInfo(w) : (onVolume: false, knownDoc: true)
                found.append(DiscoveredWindow(wid: wid, frame: frame, resizable: resizable,
                                              title: a[7] as? String ?? "", dialog: dialog,
                                              minSize: limits[wid], cornerRadius: cornersCache[wid],
                                              level: levelsCache[wid], dmgVolume: volInfo.onVolume,
                                              dmgDocPending: isFinder && !volInfo.knownDoc))
            }
            var hadUnlisted = false
            for gone in Set(elements.keys).subtracting(seen) {
                // An invalid handle means the window really closed, not an AX glitch.
                var closed = false
                if let el = elements[gone] {
                    var role: CFTypeRef?
                    if AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &role) == .invalidUIElement {
                        skipped[gone] = "closed"
                        closed = true
                    }
                }
                // Keep `elements[gone]` when the element is still valid and not explicitly skipped
                // (or when the app is Miter-hidden/asleep and only transiently changed subrole —
                // `rescan`'s `skippedKept` keeps those windows managed, so dropping their AX handle
                // would leave zombie windows that cannot be parked, tiled, focused, or closed).
                let transientHiddenSkip = preserveHidden && !closed
                    && (skipped[gone].map { !$0.hasSuffix(" fullscreen") } ?? false)
                guard closed || (skipped[gone] != nil && !transientHiddenSkip) else { hadUnlisted = true; continue }
                let removedEl = elements.removeValue(forKey: gone)
                if let el = removedEl { elementToWid[el] = nil }
                dropRawChan(gone)
                lock.lock()
                axElementsCache[gone] = nil
                if let el = removedEl { axElementToWidCache[el] = nil }
                lock.unlock()
                lastApplied[gone] = nil
                snappedSize[gone] = nil
                prePlacedWids.remove(gone)
                generation[gone] = nil
                landedGen[gone] = nil
                offTarget.remove(gone)
                lastSeen[gone] = nil
                unverified.remove(gone)
                limits[gone] = nil
                limitReads[gone] = nil
                cornersCache[gone] = nil
                levelsCache[gone] = nil
                resizableCache[gone] = nil
                healRefused[gone] = nil
                recentlyUnparkedAt[gone] = nil
                if closed { parkedFrom[gone] = nil }
            }
            let focused = haveFocused ? hierFocused : focusedWindowID().windowID
            let front = SkyLight.isFrontProcess(pid)
            let hiddenApp = NSRunningApplication(processIdentifier: pid)?.isHidden ?? false
            let onScreenMap = WindowManager.onScreenWindows()
            // Only pay for `existingWindowIDs()` off-main when this app actually has tracked/hidden
            // windows that may be unlisted (prevents startup/wake/Space-switch thundering herd from windowless apps).
            let needExisting = hadUnlisted || (preserveHidden && !skipped.isEmpty)
                || (found.isEmpty && !launching && (!elements.isEmpty || preserveHidden))
            let existingIDs: Set<WindowID>? = needExisting ? WindowManager.existingWindowIDs() : nil
            DispatchQueue.main.async { done(found, focused, front, hiddenApp, skipped, stuck, onScreenMap, existingIDs) }
        }
    }

    /// The app's focused window and, with `andFront`, whether the app is the one in front.
    /// Runs on a dedicated coalescing focus queue so bursts of `AXFocusedWindowChanged` +
    /// `AXMainWindowChanged` + `didActivate` never stall `worker.queue` (`inspectCreated` / `applyFrames`).
    func readFocused(andFront: Bool = false, _ done: @escaping @MainActor (FocusedWindowResult, Bool) -> Void) {
        focusLock.lock()
        focusPending.append((andFront, done))
        let schedule = !focusDrainScheduled
        focusDrainScheduled = true
        focusLock.unlock()
        if schedule { focusQueue.async { [self] in drainFocusReads() } }
    }

    private func drainFocusReads() {
        while true {
            focusLock.lock()
            let batch = focusPending
            focusPending = []
            if batch.isEmpty {
                focusDrainScheduled = false
                focusLock.unlock()
                return
            }
            focusLock.unlock()
            let f = focusedWindowID()
            let needFront = batch.contains(where: \.andFront)
            let front = needFront && SkyLight.isFrontProcess(pid)
            DispatchQueue.main.async {
                for item in batch { item.done(f, item.andFront && front) }
            }
        }
    }

    private let focusLock = NSLock()
    private var focusPending: [(andFront: Bool, done: @MainActor (FocusedWindowResult, Bool) -> Void)] = []
    private var focusDrainScheduled = false

    private func focusedWindowID() -> FocusedWindowResult {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &value)
        if err == .noValue || err == .attributeUnsupported { return .none }
        guard err == .success, let v = value, CFGetTypeID(v) == AXUIElementGetTypeID() else { return .error }
        var wid: CGWindowID = 0
        return _AXUIElementGetWindow(v as! AXUIElement, &wid) == .success && wid != 0 ? .window(wid) : .error
    }

    // MARK: Applying frames

    // Mailbox: callers overwrite each window's desired frame; the queue applies the newest,
    // so a slow app gets fewer, larger steps and the final frame always lands.
    private let lock = NSLock()
    private var pending: [WindowID: (rect: Rect, final: Bool, moveOnly: Bool, isPark: Bool, parkDisplay: CGDirectDisplayID?)] = [:]
    private var pendingDone: [@Sendable (UInt64, Int) -> Void] = []
    private var drainScheduled = false
    private var priority: [() -> Void] = []   // lock-guarded; runs before animation frames
    private var frontPriority: [() -> Void] = []   // lock-guarded FIFO ahead of priority (inspectCreated arrivals)
    private var deferred: [() -> Void] = []     // lock-guarded; runs after the next frames
    private var stepsSinceFinal = 0   // queue-owned
    // Leased `AXEnhancedUserInterface` suppression (queue-owned): read fresh when starting a new
    // lease, held `false` across nested/consecutive writes (eliminating 240 IPC/s + Chromium AX
    // churn during animations), and restored once ~220 ms after the last write settles.
    private var euiLeaseDepth = 0
    private var euiHeldOff = false
    private var euiCheckedUntil: UInt64 = 0
    private var euiLeaseGen = 0
    private var euiRestoreWork: DispatchWorkItem?
    /// Called on this queue with the width and/or height a window won't shrink below.
    var onMinSize: (@Sendable (WindowID, Double?, Double?) -> Void)?
    /// Called on this queue when a window rests somewhere other than the frame asked for
    /// (wid, asked, actual), and once more when it is back where asked.
    var onLanded: (@Sendable (WindowID, Rect, Rect) -> Void)?
    /// The landing check of the latest resting frame sent for a window is over. `verifiedAt` is
    /// non-nil ONLY when an actual bounds/AX read confirmed landing (timestamp captured before the read).
    var onSettled: (@Sendable (WindowID, UInt64?) -> Void)?
    /// Optional diagnostic callback when `close(_:)` falls back or fails (verbose logging).
    var onCloseInfo: (@Sendable (WindowID, String) -> Void)?
    /// Optional verbose diagnostic callback for MovePlan, heals, retries, and parks (IDs/sizes/ms only).
    var onDiag: (@Sendable (WindowID, String) -> Void)?
    /// Fired early (+25/+55/+90 ms after `AXCloseButton` press) as soon as `SLSWindowIsOrderedIn`
    /// reports `false` (~17 µs, zero AX IPC) so `WindowManager` rescans before `AXUIElementDestroyed`
    /// while still preserving native tab promotion.
    var onCloseOrderedOut: (@Sendable (WindowID) -> Void)?
    /// Fired when a window we asked to close ordered itself off screen (`SLSWindowIsOrderedIn == false`)
    /// without destroying its window or firing `kAXUIElementDestroyed` (e.g. Mac Catalyst Clock).
    var onCloseGone: (@Sendable (WindowID) -> Void)?
    /// Above a terminal's cell snapping (the 4 px slack below). A window this little over
    /// is asked for less before it counts as a minimum.
    static let minSizeSlack = 24.0
    private var closeOrderNotified: [WindowID: Int] = [:]   // queue-owned: closeGen already notified ordered-out
    private var offTarget: Set<WindowID> = []   // queue-owned: reported as resting off their frame
    private var lastSeen: [WindowID: Rect] = [:]   // queue-owned: each window's frame as last read
    private var unverified: Set<WindowID> = []     // queue-owned: last written as an animation step
    private var snapsToSteps = false            // queue-owned: this app rounds sizes (terminal cells)
    /// Per-window verified cell-snapped size (`asked` tile size → `actual` cell-rounded size).
    private var snappedSize: [WindowID: (asked: CGSize, actual: CGSize)] = [:]
    /// Per-window `(asked, actual)` that a +25 ms heal could not change (e.g. max-size window).
    private var healRefused: [WindowID: (asked: Rect, actual: Rect)] = [:]
    /// Timestamp of the last non-park move for `wid` so rapid `1→2→3` switches never skip parking
    /// on stale WindowServer bounds.
    private var recentlyUnparkedAt: [WindowID: UInt64] = [:]
    private var resizeCostEMA: Double = 0   // ms; guarded by `lock`
    private var rawSizesSinceSample = 0     // queue-owned: raw size writes since last successful sync timedSetSize
    private var unresponsiveRetries = 0     // queue-owned backoff counter when app is beachballing
    private var unresponsiveRetryWork: DispatchWorkItem?

    /// Cached display IDs + bounds (updated on startup and `displaysChanged()`, never touches `NSScreen` off-main).
    nonisolated(unsafe) private static var displayBoundsLock = os_unfair_lock()
    nonisolated(unsafe) private static var cachedDisplays: [(id: CGDirectDisplayID, bounds: CGRect)] = []

    static func setDisplayBounds(_ displays: [(id: CGDirectDisplayID, frame: CGRect)]) {
        os_unfair_lock_lock(&displayBoundsLock)
        cachedDisplays = displays.map { ($0.id, $0.frame) }
        os_unfair_lock_unlock(&displayBoundsLock)
    }

    private static func displayEntries() -> [(id: CGDirectDisplayID, bounds: CGRect)] {
        os_unfair_lock_lock(&displayBoundsLock)
        let cached = cachedDisplays
        os_unfair_lock_unlock(&displayBoundsLock)
        if !cached.isEmpty { return cached }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map { ($0, CGDisplayBounds($0)) }
    }

    private static func displayBounds() -> [CGRect] {
        displayEntries().map(\.bounds)
    }

    /// Display index + ID + bounds owning `r` by maximum intersection area (fallback: nearest center).
    /// Safe for corner-parked windows whose midpoint lies past the display edge.
    private static func displayInfo(for r: Rect) -> (index: Int, id: CGDirectDisplayID, bounds: CGRect)? {
        let displays = displayEntries()
        guard !displays.isEmpty else { return nil }
        let cr = CGRect(x: r.x, y: r.y, width: max(1, r.width), height: max(1, r.height))
        var bestIdx = 0
        var bestArea: CGFloat = -1
        for (i, d) in displays.enumerated() {
            let inter = d.bounds.intersection(cr)
            let area = inter.isNull ? 0 : inter.width * inter.height
            if area > bestArea { bestArea = area; bestIdx = i }
        }
        if bestArea > 0 { return (bestIdx, displays[bestIdx].id, displays[bestIdx].bounds) }
        let cx = r.midX, cy = r.midY
        var nearestIdx = 0
        var bestDist = Double.greatestFiniteMagnitude
        for (i, d) in displays.enumerated() {
            let dx = min(max(cx, d.bounds.minX), d.bounds.maxX) - cx
            let dy = min(max(cy, d.bounds.minY), d.bounds.maxY) - cy
            let dist = dx * dx + dy * dy
            if dist < bestDist { bestDist = dist; nearestIdx = i }
        }
        return (nearestIdx, displays[nearestIdx].id, displays[nearestIdx].bounds)
    }

    /// Moving average of this app's resize time (ms).
    var resizeCostMs: Double {
        lock.lock(); defer { lock.unlock() }
        return resizeCostEMA
    }

    private func timedSetSize(_ el: AXUIElement, _ r: Rect) {
        let t0 = nowNS()
        let err = setSize(el, r)
        let ms = Double(nowNS() - t0) / 1e6
        // Never learn resize cost from failed/timed-out writes (250 ms timeout spike or 0.1 ms refusal).
        guard err == .success else { return }
        rawSizesSinceSample = 0
        lock.lock()
        resizeCostEMA = resizeCostEMA == 0 ? ms : resizeCostEMA * 0.7 + ms * 0.3
        lock.unlock()
    }

    /// Whether a frame at this origin and size lies within one display.
    static func fitsOnScreen(x: Double, y: Double, width: Double, height: Double) -> Bool {
        let displays = displayBounds()
        guard !displays.isEmpty else { return true }
        let r = CGRect(x: x, y: y, width: width, height: height).insetBy(dx: 1, dy: 1)
        return displays.contains { $0.contains(r) }
    }

    /// True when `b` is already tucked into the bottom corner of its own target display `displayID`
    /// with at most `ParkingCovers.stripWidth` horizontally visible on EVERY connected display
    /// (matching `WindowManager.isCornerParked` so a window parked on the wrong display is never skipped).
    private static func isAlreadyCornerParked(_ b: CGRect, targetY: Double, on displayID: CGDirectDisplayID?) -> Bool {
        let entries = displayEntries()
        guard !entries.isEmpty else { return false }
        if let displayID, let own = entries.first(where: { $0.id == displayID })?.bounds {
            guard b.minY >= own.maxY - ParkingCovers.maxStripHeight, b.minY <= own.maxY + 2 else { return false }
            let ownVisW = max(0, min(b.maxX, own.maxX) - max(b.minX, own.minX))
            guard ownVisW > 0 && ownVisW <= ParkingCovers.stripWidth else { return false }
            for (id, other) in entries where id != displayID {
                let visH = min(b.maxY, other.maxY) - max(b.minY, other.minY)
                guard visH > 0 else { continue }
                let visW = max(0, min(b.maxX, other.maxX) - max(b.minX, other.minX))
                if visW > ParkingCovers.stripWidth { return false }
            }
            return true
        }
        guard b.minY >= targetY - ParkingCovers.maxStripHeight, b.minY <= targetY + 2 else { return false }
        var maxVisW = 0.0
        for (_, d) in entries {
            let visH = min(b.maxY, d.maxY) - max(b.minY, d.minY)
            guard visH > 0 else { continue }
            let visW = max(0, min(b.maxX, d.maxX) - max(b.minX, d.minX))
            if visW > maxVisW { maxVisW = visW }
        }
        return maxVisW > 0 && maxVisW <= ParkingCovers.stripWidth
    }

    /// Request frames. Only `final` (resting) frames are verified and retried.
    /// `onDone(ns, steps)` runs on this queue after the drain that applies them.
    /// Runs `work` on the worker's serial queue after all previously submitted frames are applied.
    func runAfterPending(_ work: @escaping @Sendable () -> Void) {
        queue.async(execute: work)
    }

    func submit(_ batch: [(WindowID, Rect)], final: Bool, moveOnly: Bool = false, isPark: Bool = false,
                parkDisplay: CGDirectDisplayID? = nil,
                onDone: (@Sendable (UInt64, Int) -> Void)? = nil) {
        guard !batch.isEmpty else { return }
        lock.lock()
        for (wid, rect) in batch {
            // Never let a subsequent non-park `moveOnly` step overwrite an un-drained single-shot size write.
            let hadPendingSize = pending[wid].map { !$0.moveOnly && !$0.isPark } ?? false
            let effMoveOnly = isPark ? true : (moveOnly && !hadPendingSize)
            pending[wid] = (rect, final, effMoveOnly, isPark, isPark ? parkDisplay : nil)
        }
        if let onDone { pendingDone.append(onDone) }
        let schedule = !drainScheduled
        drainScheduled = true
        lock.unlock()
        if schedule { queue.async { [self] in drain() } }
    }

    /// Queue only. Clears `drainScheduled` only once nothing is left, so no work is stranded.
    private func drain() {
        while true {
            lock.lock()
            if !frontPriority.isEmpty {
                let next = frontPriority.removeFirst()
                lock.unlock()
                next()
                continue
            }
            if !priority.isEmpty {
                let next = priority.removeFirst()
                lock.unlock()
                next()
                continue
            }
            let batch = pending
            let dones = pendingDone
            let after = deferred
            pending = [:]
            pendingDone = []
            deferred = []
            if batch.isEmpty && dones.isEmpty && after.isEmpty {
                drainScheduled = false
                lock.unlock()
                return
            }
            lock.unlock()
            let applied = applyFrames(batch, dones)
            if !applied {
                lock.lock()
                // Frames deferred on hung app: run afterFrames work only AFTER those frames apply,
                // and always yield queue so unresponsiveRetryWork can fire (no hot-spin on deferred).
                deferred.insert(contentsOf: after, at: 0)
                drainScheduled = false
                lock.unlock()
                return
            }
            for w in after {
                runPriority()
                w()
            }
        }
    }

    /// Display rect + sibling display rects + ID owning `r`.
    private static func displayLayout(for r: Rect) -> (own: Rect, others: [Rect], id: CGDirectDisplayID)? {
        guard let info = displayInfo(for: r) else { return nil }
        let entries = displayEntries()
        let own = Rect(x: info.bounds.minX, y: info.bounds.minY, width: info.bounds.width, height: info.bounds.height)
        let others = entries.filter { $0.id != info.id }.map {
            Rect(x: $0.bounds.minX, y: $0.bounds.minY, width: $0.bounds.width, height: $0.bounds.height)
        }
        return (own, others, info.id)
    }

    /// Synchronous per-window fallback order after parallel raw send: if prime failed (`bit 4`), replay
    /// sync prime BEFORE `pos` and `size`; otherwise fall back only the failed steps (`bit 1` pos,
    /// `bit 2` size) since prime already queued. Tested for all 8 status bit combinations.
    static func applyParallelFallback(_ status: Int32, prime: () -> Void, pos: () -> Void, size: () -> Void) {
        if (status & 4) != 0 {
            prime()
            pos()
            size()
            return
        }
        if (status & 1) != 0 { pos() }
        if (status & 2) != 0 { size() }
    }

    private static func primeNudgeRect(cur: Rect, target: Rect) -> Rect? {
        let candidates: [(Double, Double)] = [
            (cur.x + 1, cur.y), (cur.x - 1, cur.y),
            (cur.x, cur.y + 1), (cur.x, cur.y - 1),
        ]
        for (px, py) in candidates {
            if abs(px - target.x) < 0.5 && abs(py - target.y) < 0.5 { continue }
            if AppWorker.fitsOnScreen(x: px, y: py, width: cur.width, height: cur.height) {
                return Rect(x: px, y: py, width: cur.width, height: cur.height)
            }
        }
        return nil
    }

    /// Sends a 1 px position nudge distinct from both `cur` and `target` (trying X then Y) to open
    /// AppKit's `UpdateCycle` transaction on SDK 26+ windows. Returns the nudged rect when written.
    @discardableResult
    private func primeUpdateCycle(_ el: AXUIElement, cur: Rect, target: Rect) -> Rect? {
        guard let nudged = AppWorker.primeNudgeRect(cur: cur, target: target) else { return nil }
        setPosition(el, nudged)
        return nudged
    }

    /// Executes `plan` on `el`. On SDK 26+ with `updateCycle` true, primes THIS window's own
    /// `UpdateCycle` with a 1 px `AXPosition` nudge immediately before its steps (never a shared
    /// batch prime — priming window 1 does not open window 2's UpdateCycle; measured `halfVBL`
    /// 0.00% vs 7.8–41.5% on 27.3.1). `useRawAX` dispatches steps as non-blocking `mach_msg` AX
    /// writes with a bounded send timeout and per-step sync fallback; landing is verified async.
    private func applyPlannedMoveResize(_ el: AXUIElement, wid: WindowID, cur: Rect, target: Rect,
                                        plan: MovePlan, posChanged: Bool,
                                        updateCycle: Bool,
                                        useRawAX: Bool = false) {
        if useRawAX, let ch = rawChan(for: wid, el: el) {
            var channelBroken = false
            // Once channelBroken is set, never send on `ch` again; destroy `ch` only after all steps finish
            // so no closure touches a freed channel pointer.
            let posStep: (Rect) -> Void = { r in
                if !channelBroken {
                    let kr = RawAX.sendPos(ch, r.x, r.y, timeoutMs: 2)
                    if kr == 0 { return }
                    if kr != RawAX.sendTimedOut { channelBroken = true }
                }
                self.setPosition(el, r)
            }
            let sizeStep: (Rect) -> Void = { r in
                if !channelBroken {
                    let kr = RawAX.sendSize(ch, r.width, r.height, timeoutMs: 2)
                    if kr == 0 { self.rawSizesSinceSample += 1; return }
                    if kr != RawAX.sendTimedOut { channelBroken = true }
                }
                self.timedSetSize(el, r)
            }
            if updateCycle, let nudge = AppWorker.primeNudgeRect(cur: cur, target: target) {
                posStep(nudge)
            }
            switch plan {
            case .via(let vx, let vy):
                let via = Rect(x: vx, y: vy, width: cur.width, height: cur.height)
                posStep(via)
                sizeStep(target)
                posStep(target)
            case .moveThenSize:
                if posChanged { posStep(target) }
                sizeStep(target)
            case .sizeThenMove:
                sizeStep(target)
                if posChanged { posStep(target) }
            }
            if channelBroken {
                rawFailedWids.insert(wid)
                dropRawChan(wid, clearFailure: false)
            }
            return
        }
        if updateCycle { _ = primeUpdateCycle(el, cur: cur, target: target) }
        switch plan {
        case .via(let vx, let vy):
            let via = Rect(x: vx, y: vy, width: cur.width, height: cur.height)
            setPosition(el, via)
            timedSetSize(el, target)
            setPosition(el, target)
            if let onDiag {
                onDiag(wid, String(format: "plan via(%.0f,%.0f) from %.0f,%.0f %.0fx%.0f -> %.0f,%.0f %.0fx%.0f",
                                   vx, vy, cur.x, cur.y, cur.width, cur.height,
                                   target.x, target.y, target.width, target.height))
            }
        case .moveThenSize:
            if posChanged { setPosition(el, target) }
            timedSetSize(el, target)
        case .sizeThenMove:
            timedSetSize(el, target)
            if posChanged { setPosition(el, target) }
        }
    }

    private func isHealRefused(_ wid: WindowID, asked: Rect, actual: Rect) -> Bool {
        guard let prev = healRefused[wid] else { return false }
        return !AppWorker.differ(prev.asked, asked, by: 1) && !AppWorker.differ(prev.actual, actual, by: 1)
    }

    private func applyFrames(_ batch: [WindowID: (rect: Rect, final: Bool, moveOnly: Bool, isPark: Bool, parkDisplay: CGDirectDisplayID?)],
                             _ dones: [@Sendable (UInt64, Int) -> Void]) -> Bool {
        let t0 = nowNS()
        // Fast WindowServer hung-app guard (~11 µs): if WindowServer already flagged this app
        // unresponsive (beachballing), defer non-park / park writes back into `pending` with backoff
        // instead of stalling `queue` for 250 ms OR losing the frames (especially parks) on thaw!
        let unresponsive = psn.map { SkyLight.isAppUnresponsive(psn: $0) } ?? SkyLight.isAppUnresponsive(pid: pid)
        if !batch.isEmpty, unresponsive {
            lock.lock()
            for (wid, req) in batch {
                if let cur = pending[wid] {
                    // Keep newer pending rect/flags, but never lose an un-applied size write from older req.
                    let effMoveOnly = cur.isPark ? true : (cur.moveOnly && req.moveOnly)
                    pending[wid] = (cur.rect, cur.final, effMoveOnly, cur.isPark, cur.parkDisplay)
                } else {
                    pending[wid] = req
                }
            }
            if !dones.isEmpty {
                pendingDone.insert(contentsOf: dones, at: 0)
            }
            lock.unlock()
            let delaySec = min(1.0, 0.25 * Double(1 << min(unresponsiveRetries, 2)))
            unresponsiveRetries = min(unresponsiveRetries + 1, 4)
            unresponsiveRetryWork?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.unresponsiveRetryWork = nil
                self.lock.lock()
                let hasWork = !self.pending.isEmpty || !self.pendingDone.isEmpty || !self.deferred.isEmpty
                    || !self.priority.isEmpty || !self.frontPriority.isEmpty
                let schedule = hasWork && !self.drainScheduled
                if schedule { self.drainScheduled = true }
                self.lock.unlock()
                if schedule { self.drain() }
            }
            unresponsiveRetryWork = item
            queue.asyncAfter(deadline: .now() + delaySec, execute: item)
            return false
        }
        if unresponsiveRetries > 0 {
            unresponsiveRetries = 0
            unresponsiveRetryWork?.cancel()
            unresponsiveRetryWork = nil
        }
        var finals: [(WindowID, Rect, AXUIElement, Int, Rect?, Bool)] = []   // …, frame before, crossed displays
        // Strict 3-tier order: 0 = non-park moveOnly, 1 = non-park resize, 2 = park (incoming unparks ALWAYS precede outgoing parks).
        let workRank: ((WindowID, Rect, AXUIElement, Bool, Bool, Bool, CGDirectDisplayID?, Int)) -> Int = { [self] w in
            if w.5 { return 2 }
            let isMove = w.4 || (self.lastApplied[w.0].map { $0.width == w.1.width && $0.height == w.1.height } ?? false)
            return isMove ? 0 : 1
        }
        let work = batch.compactMap { (wid, req) -> (WindowID, Rect, AXUIElement, Bool, Bool, Bool, CGDirectDisplayID?, Int)? in
            guard let el = elements[wid] else {
                if req.final { onSettled?(wid, nil) }
                return nil
            }
            if !req.moveOnly, !req.isPark, lastApplied[wid] == req.rect {
                // An animation's last steps round to its target: nothing to write, but the
                // frame is a resting one now, and is checked as one.
                if req.final {
                    if unverified.remove(wid) != nil {
                        finals.append((wid, req.rect, el, generation[wid] ?? 0, lastSeen[wid], false))
                    } else {
                        onSettled?(wid, nil)
                    }
                }
                return nil
            }
            return (wid, req.rect, el, req.final, req.moveOnly, req.isPark, req.parkDisplay, generation[wid] ?? 0)
        }.sorted { a, b in
            let ra = workRank(a), rb = workRank(b)
            if ra != rb { return ra < rb }
            // Within resizing items, put position-changing windows first (deterministic order and
            // lets `.via` or prime open AppKit's UpdateCycle before size-only siblings).
            if ra == 1 {
                let pa = lastApplied[a.0].map { abs($0.x - a.1.x) > 0.5 || abs($0.y - a.1.y) > 0.5 } ?? false
                let pb = lastApplied[b.0].map { abs($0.x - b.1.x) > 0.5 || abs($0.y - b.1.y) > 0.5 } ?? false
                if pa != pb { return pa }
            }
            return a.0 < b.0
        }
        // Pre-filter already-parked `isPark` windows via SkyLight (~12 µs) BEFORE entering `quietly`
        // so we never wake an App-Napped app with an `AXEnhancedUserInterface` read when nothing needs moving.
        var toRun: [(WindowID, Rect, AXUIElement, Bool, Bool, Bool, CGDirectDisplayID?, Int)] = []
        toRun.reserveCapacity(work.count)
        let prefilterNow = nowNS()
        for item in work {
            let (wid, rect, _, _, moveOnly, isPark, parkDisplay, _) = item
            let recentUnpark = recentlyUnparkedAt[wid].map { prefilterNow &- $0 < 80_000_000 } ?? false
            if moveOnly, isPark, !recentUnpark, let b = SkyLight.bounds(wid),
               AppWorker.isAlreadyCornerParked(b, targetY: rect.y, on: parkDisplay) {
                let prev = lastApplied[wid]
                lastApplied[wid] = Rect(x: rect.x, y: rect.y,
                                        width: prev?.width ?? b.width,
                                        height: prev?.height ?? b.height)
                generation[wid] = (generation[wid] ?? 0) + 1
                unverified.remove(wid)
                continue
            }
            toRun.append(item)
        }
        if !toRun.isEmpty {
            let isSDK26 = isSDK26Cached()
            func applyBody() {
                let orderedRun: [(WindowID, Rect, AXUIElement, Bool, Bool, Bool, CGDirectDisplayID?, Int)]
                if toRun.count > 1 {
                    let runOrder = VacateOrder.indices(targets: toRun.map(\.1),
                                                       currents: toRun.map { lastApplied[$0.0] },
                                                       ranks: toRun.map(workRank))
                    orderedRun = runOrder.map { toRun[$0] }
                } else {
                    orderedRun = toRun
                }

                // Split strict Tier-0 (`workRank == 0`: non-park moves) ahead of Tier-1/2 so
                // incoming `moveOnly` moves never wait behind a sibling resize's vblank sleep.
                let firstNonMoveIdx = orderedRun.firstIndex { workRank($0) != 0 } ?? orderedRun.count
                let tier0 = orderedRun[..<firstNonMoveIdx]
                let tierRest = orderedRun[firstNonMoveIdx...]

                func executeMoveOnlyItem(_ item: (WindowID, Rect, AXUIElement, Bool, Bool, Bool, CGDirectDisplayID?, Int), batchSize: Int) {
                    let (wid, rect, el, final, _, isPark, _, startGen) = item
                    runPriority()
                    guard elements[wid] != nil, (generation[wid] ?? 0) == startGen else { return }
                    lock.lock()
                    let superseded = pending[wid].map { !$0.moveOnly || $0.isPark } ?? false
                    lock.unlock()
                    if superseded { return }
                    let previous = lastApplied[wid]
                    if let ch = rawChan(for: wid, el: el) {
                        if !final && !isPark {
                            // Drop stale intermediate 120 Hz frames when >= 2 raw writes are already queued.
                            if RawAX.inFlight(ch) >= 2 { return }
                            let kr = RawAX.sendPos(ch, rect.x, rect.y, timeoutMs: 0)
                            if kr == 0 {
                                lastApplied[wid] = Rect(x: rect.x, y: rect.y,
                                                        width: previous?.width ?? rect.width,
                                                        height: previous?.height ?? rect.height)
                                let g = (generation[wid] ?? 0) + 1
                                generation[wid] = g
                                recentlyUnparkedAt[wid] = nowNS()
                                unverified.insert(wid)
                                return
                            }
                            if kr == RawAX.sendTimedOut { return }
                            rawFailedWids.insert(wid)
                            dropRawChan(wid, clearFailure: false)
                        } else if batchSize >= 2 {
                            // Multi-window same-app switches/parks: non-blocking RawAX with bounded 2 ms
                            // enqueue timeout avoids serializing 1–15 ms AX replies across sibling windows.
                            let kr = RawAX.sendPos(ch, rect.x, rect.y, timeoutMs: 2)
                            if kr == 0 {
                                lastApplied[wid] = Rect(x: rect.x, y: rect.y,
                                                        width: previous?.width ?? rect.width,
                                                        height: previous?.height ?? rect.height)
                                let g = (generation[wid] ?? 0) + 1
                                generation[wid] = g
                                if isPark {
                                    unverified.remove(wid)
                                    recentlyUnparkedAt[wid] = nil
                                } else {
                                    recentlyUnparkedAt[wid] = nowNS()
                                    finals.append((wid, rect, el, g, lastSeen[wid], false))
                                    unverified.remove(wid)
                                }
                                return
                            }
                            if kr != RawAX.sendTimedOut {
                                rawFailedWids.insert(wid)
                                dropRawChan(wid, clearFailure: false)
                            }
                        }
                    }
                    setPosition(el, rect)
                    lastApplied[wid] = Rect(x: rect.x, y: rect.y,
                                            width: previous?.width ?? rect.width,
                                            height: previous?.height ?? rect.height)
                    let g = (generation[wid] ?? 0) + 1
                    generation[wid] = g
                    if isPark {
                        unverified.remove(wid)
                        recentlyUnparkedAt[wid] = nil
                    } else {
                        recentlyUnparkedAt[wid] = nowNS()
                        if final {
                            finals.append((wid, rect, el, g, lastSeen[wid], false))
                            unverified.remove(wid)
                        } else {
                            unverified.insert(wid)
                        }
                    }
                }

                for item in tier0 where item.4 {
                    executeMoveOnlyItem(item, batchSize: orderedRun.count)
                }

                // Batch-level vblank headroom for SDK 26+ resizes (including `final: false` up-front
                // resizes when `animate_resizes = false`). Skips waiting on single-window size-only
                // resizes (no position move to tear from) and uses live-Hz `optimalSendPhaseNS`.
                if isSDK26 && !tierRest.isEmpty {
                    var resizeCount = 0
                    var hasPosResize = false
                    var hasSizeThenMove = false
                    var batchDispID: CGDirectDisplayID? = nil
                    for (wid, rect, _, _, moveOnly, isPark, _, _) in tierRest where !moveOnly && !isPark {
                        let cur = lastApplied[wid] ?? SkyLight.bounds(wid).map {
                            Rect(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height)
                        }
                        guard let cur else { continue }
                        let srcDisp = AppWorker.displayInfo(for: cur)
                        let dstDisp = AppWorker.displayInfo(for: rect)
                        if srcDisp != nil && dstDisp != nil && srcDisp!.index != dstDisp!.index { continue }
                        let snapSkip: Bool = {
                            guard let snap = snappedSize[wid] else { return false }
                            return abs(snap.asked.width - rect.width) <= 0.5 && abs(snap.asked.height - rect.height) <= 0.5
                                && abs(cur.width - snap.actual.width) <= 1.0 && abs(cur.height - snap.actual.height) <= 1.0
                        }()
                        if snapSkip { continue }
                        let szChg = abs(cur.width - rect.width) > 0.5 || abs(cur.height - rect.height) > 0.5
                        guard szChg else { continue }
                        resizeCount += 1
                        let posChg = abs(cur.x - rect.x) > 0.5 || abs(cur.y - rect.y) > 0.5
                        if posChg { hasPosResize = true }
                        if let layout = AppWorker.displayLayout(for: rect) {
                            if batchDispID == nil { batchDispID = layout.id }
                            let p = MovePlan.resizePlan(from: cur, to: rect, on: layout.own, others: layout.others, allowDirect: isSDK26)
                            if case .sizeThenMove = p { hasSizeThenMove = true }
                        }
                    }
                    if resizeCount > 0, (resizeCount > 1 || hasPosResize), let dispID = batchDispID,
                       let vbl = SkyLight.remainingToVBLNS(displayID: dispID),
                       vbl.intervalNS > 3_000_000 {
                        let perResizeMs = max(resizeCostMs > 0 ? resizeCostMs : 4.0, 3.0)
                        let estNS = UInt64(Double(resizeCount) * perResizeMs * 1e6) + UInt64(tierRest.count) * 400_000
                        let maxFitNS = vbl.intervalNS &- 1_500_000
                        let phaseMinNeed: UInt64 = hasPosResize
                            ? UInt64(Double(vbl.intervalNS) * (hasSizeThenMove ? 0.78 : 0.60))
                            : 0
                        let rawNeed = max(estNS &+ 1_500_000, phaseMinNeed)
                        let fallbackNeed = max(UInt64(1_500_000), min(maxFitNS, phaseMinNeed))
                        let needNS = (rawNeed <= maxFitNS) ? rawNeed : fallbackNeed
                        if vbl.remainingNS < needNS {
                            let postVBLNS = SkyLight.optimalSendPhaseNS(for: vbl.intervalNS)
                            let waitNS = vbl.remainingNS &+ postVBLNS
                            if waitNS > 100_000, waitNS <= vbl.intervalNS &+ 2_500_000 {
                                SkyLight.sleepUntilUptimeNS(nowNS() &+ waitNS)
                            }
                        }
                    }
                }

                // Parallel raw send for `final: true` fast-resizer SDK 26+ resize groups only: sending
                // A's primed pos+size and B's primed pos+size concurrently at one instant lets AppKit
                // ingest them in one runloop turn (measured `halfVBL` 0.0% and `tornVBL` ~18–20% vs sync
                // ~30%). Non-final (`final: false`) frames stay sequential per-window primed.
                var parallelDone = Set<WindowID>()
                if isSDK26, resizeCostMs > 0, resizeCostMs < 12.0, rawSizesSinceSample < 24 {
                    var group: [ParallelRawJob.Item] = []
                    for (wid, rect, el, final, moveOnly, isPark, _, startGen) in tierRest {
                        guard final, !moveOnly, !isPark, elements[wid] != nil, (generation[wid] ?? 0) == startGen else { continue }
                        lock.lock()
                        let superseded = pending[wid].map { !$0.moveOnly || $0.isPark } ?? false
                        lock.unlock()
                        if superseded { continue }
                        guard let cur = lastApplied[wid] ?? SkyLight.bounds(wid).map({ Rect(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height) }) else { continue }
                        let matchesSnapped: Bool = {
                            guard let snap = snappedSize[wid] else { return false }
                            return abs(snap.asked.width - rect.width) <= 0.5 && abs(snap.asked.height - rect.height) <= 0.5
                                && abs(cur.width - snap.actual.width) <= 1.0 && abs(cur.height - snap.actual.height) <= 1.0
                        }()
                        let sizeChanged = !matchesSnapped && (abs(cur.width - rect.width) > 0.5 || abs(cur.height - rect.height) > 0.5)
                        let posChanged = abs(cur.x - rect.x) > 0.5 || abs(cur.y - rect.y) > 0.5
                        guard sizeChanged, posChanged else { continue }
                        let srcDisp = AppWorker.displayInfo(for: cur), dstDisp = AppWorker.displayInfo(for: rect)
                        if srcDisp != nil && dstDisp != nil && srcDisp!.index != dstDisp!.index { continue }
                        guard let layout = AppWorker.displayLayout(for: rect),
                              MovePlan.resizePlan(from: cur, to: rect, on: layout.own, others: layout.others, allowDirect: true) == .moveThenSize
                        else { continue }
                        guard let ch = rawChan(for: wid, el: el) else { continue }
                        group.append(ParallelRawJob.Item(wid: wid, el: el, rect: rect, cur: cur, nudge: AppWorker.primeNudgeRect(cur: cur, target: rect),
                                                         ch: ch, final: final, startGen: startGen))
                    }
                    if group.count >= 2 {
                        let job = ParallelRawJob(items: group)
                        DispatchQueue.concurrentPerform(iterations: job.items.count) { idx in
                            let it = job.items[idx]
                            if let nudge = it.nudge {
                                let nk = RawAX.sendPos(it.ch, nudge.x, nudge.y, timeoutMs: 2)
                                if nk != 0 {
                                    job.status[idx] = Int32(4) | (nk != RawAX.sendTimedOut ? Int32(0x100) : 0)
                                    return
                                }
                            }
                            let k1 = RawAX.sendPos(it.ch, it.rect.x, it.rect.y, timeoutMs: 2)
                            if k1 != 0 {
                                job.status[idx] = Int32(3) | (k1 != RawAX.sendTimedOut ? Int32(0x100) : 0)
                                return
                            }
                            let k2 = RawAX.sendSize(it.ch, it.rect.width, it.rect.height, timeoutMs: 2)
                            job.status[idx] = (k2 != 0 ? Int32(2) : Int32(0)) | (k2 != 0 && k2 != RawAX.sendTimedOut ? Int32(0x100) : 0)
                        }
                        for (i, it) in group.enumerated() {
                            let st = job.status[i]
                            parallelDone.insert(it.wid)
                            // Always retire broken channels BEFORE checking supersede/generation.
                            if (st & 0x100) != 0 {
                                rawFailedWids.insert(it.wid)
                                dropRawChan(it.wid, clearFailure: false)
                            }
                            guard elements[it.wid] != nil else { continue }
                            lock.lock()
                            let superseded = pending[it.wid].map { !$0.moveOnly || $0.isPark } ?? false
                            lock.unlock()
                            if (generation[it.wid] ?? 0) != it.startGen { continue }
                            if superseded {
                                // If raw writes succeeded, record `it.rect` so a follow-up `R2 == oldBounds`
                                // won't be wrongly skipped; only clear `lastApplied` when sends failed.
                                if (st & 0x7) == 0 {
                                    lastApplied[it.wid] = it.rect
                                    unverified.insert(it.wid)
                                    rawSizesSinceSample += 1
                                } else {
                                    lastApplied[it.wid] = nil
                                }
                                generation[it.wid] = it.startGen &+ 1
                                continue
                            }
                            if (st & 0x7) != 0 {
                                AppWorker.applyParallelFallback(st & 0x7, prime: {
                                    _ = self.primeUpdateCycle(it.el, cur: it.cur, target: it.rect)
                                }, pos: {
                                    self.setPosition(it.el, it.rect)
                                }, size: {
                                    self.timedSetSize(it.el, it.rect)
                                })
                            }
                            if (st & 6) == 0 { rawSizesSinceSample += 1 }
                            lastApplied[it.wid] = it.rect
                            recentlyUnparkedAt[it.wid] = nowNS()
                            let g = (generation[it.wid] ?? 0) + 1
                            generation[it.wid] = g
                            if it.final { finals.append((it.wid, it.rect, it.el, g, lastSeen[it.wid], false)); unverified.remove(it.wid) } else { unverified.insert(it.wid) }
                        }
                    }
                }

                // Finish any non-`moveOnly` Tier-0 items (same-size full-frame updates) + Tier-1/2 items.
                let remainingItems = Array(tier0.filter { !$0.4 }) + Array(tierRest)
                for item in remainingItems {
                    let (wid, rect, el, final, moveOnly, _, _, startGen) = item
                    if parallelDone.contains(wid) { continue }
                    if moveOnly {
                        executeMoveOnlyItem(item, batchSize: orderedRun.count)
                        continue
                    }
                    runPriority()
                    guard elements[wid] != nil, (generation[wid] ?? 0) == startGen else { continue }
                    lock.lock()
                    let superseded = pending[wid].map { !$0.moveOnly || $0.isPark } ?? false
                    lock.unlock()
                    if superseded { continue }
                    let previous = lastApplied[wid]
                    let cur = previous ?? SkyLight.bounds(wid).map { Rect(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height) }
                    let matchesSnapped: Bool = {
                        guard let cur, let snap = snappedSize[wid] else { return false }
                        return abs(snap.asked.width - rect.width) <= 0.5 && abs(snap.asked.height - rect.height) <= 0.5
                            && abs(cur.width - snap.actual.width) <= 1.0 && abs(cur.height - snap.actual.height) <= 1.0
                    }()
                    if previous == nil, let cur,
                       (!AppWorker.differ(cur, rect, by: 0.5)
                        || (matchesSnapped && abs(cur.x - rect.x) <= 1.0 && abs(cur.y - rect.y) <= 1.0)) {
                        // Already resting at the exact (or verified cell-snapped) target frame.
                        let verifiedAt = nowNS()
                        lastApplied[wid] = rect
                        let g = (generation[wid] ?? 0) + 1
                        generation[wid] = g
                        lastSeen[wid] = cur
                        if final { landedGen[wid] = g; noteLanding(wid, rect, cur); onSettled?(wid, verifiedAt); unverified.remove(wid) }
                        continue
                    }
                    let srcDisp = cur.flatMap { AppWorker.displayInfo(for: $0) }
                    let dstDisp = AppWorker.displayInfo(for: rect)
                    let crossingDisplays = srcDisp != nil && dstDisp != nil && srcDisp!.index != dstDisp!.index
                    if crossingDisplays { snappedSize[wid] = nil }
                    let sizeChanged = matchesSnapped ? false
                        : (cur.map { abs($0.width - rect.width) > 0.5 || abs($0.height - rect.height) > 0.5 } ?? true)
                    let posChanged = cur.map { abs($0.x - rect.x) > 0.5 || abs($0.y - rect.y) > 0.5 } ?? true
                    if !sizeChanged {
                        if posChanged { setPosition(el, rect) }
                    } else if crossingDisplays {
                        let shrinkingBoth = cur.map { rect.width <= $0.width + 0.5 && rect.height <= $0.height + 0.5 } ?? false
                        if shrinkingBoth {
                            timedSetSize(el, rect)
                            if posChanged { setPosition(el, rect) }
                        } else {
                            if posChanged { setPosition(el, rect) }
                            timedSetSize(el, rect)
                        }
                        if let actual = frame(of: el) {
                            let posClamped = abs(actual.x - rect.x) > 2 || abs(actual.y - rect.y) > 2
                            let sizeClamped = abs(actual.width - rect.width) > 4 || abs(actual.height - rect.height) > 4
                            if posClamped { setPosition(el, rect) }
                            if sizeClamped {
                                timedSetSize(el, rect)
                                if let after = frame(of: el),
                                   abs(after.x - rect.x) > 2 || abs(after.y - rect.y) > 2 {
                                    setPosition(el, rect)
                                }
                            }
                        } else if let cur, let dst = dstDisp?.bounds,
                                  rect.x + cur.width > dst.maxX + 1 || rect.y + cur.height > dst.maxY + 1 {
                            setPosition(el, rect)
                        }
                    } else {
                        let usesUpdateCycle = sizeChanged && posChanged && cur != nil && isSDK26
                        if let cur, let layout = AppWorker.displayLayout(for: rect) {
                            let plan = MovePlan.resizePlan(from: cur, to: rect, on: layout.own, others: layout.others,
                                                          allowDirect: usesUpdateCycle)
                            // Fast resizers (<12 ms) use RawAX for combined pos+size; slow-resizer siblings
                            // in multi-window splits also use RawAX for pure size-only (`!posChanged`) writes
                            // since there is no position write to split across frames.
                            let sizeOnlySibling = !posChanged && orderedRun.count >= 2
                            let allowRawResize = (sizeOnlySibling || (resizeCostMs > 0 && resizeCostMs < 12.0))
                                && rawSizesSinceSample < 24
                            applyPlannedMoveResize(el, wid: wid, cur: cur, target: rect, plan: plan,
                                                   posChanged: posChanged, updateCycle: usesUpdateCycle,
                                                   useRawAX: allowRawResize)
                        } else {
                            let shrinking = cur.map { rect.width <= $0.width && rect.height <= $0.height } ?? false
                            let fitsHere = cur.map { AppWorker.fitsOnScreen(x: $0.x, y: $0.y, width: rect.width, height: rect.height) } ?? false
                            if shrinking || fitsHere {
                                timedSetSize(el, rect)
                                if posChanged { setPosition(el, rect) }
                            } else {
                                if posChanged { setPosition(el, rect) }
                                timedSetSize(el, rect)
                            }
                        }
                    }
                    lastApplied[wid] = rect
                    recentlyUnparkedAt[wid] = nowNS()
                    let g = (generation[wid] ?? 0) + 1
                    generation[wid] = g
                    if final { finals.append((wid, rect, el, g, lastSeen[wid], crossingDisplays)); unverified.remove(wid) } else { unverified.insert(wid) }
                }
            }
            // Parking-only moves never animate under `AXEnhancedUserInterface`: skip the extra EUI AX round-trip.
            if toRun.allSatisfy({ $0.5 }) { applyBody() } else { quietly(applyBody) }
            stepsSinceFinal += 1
        }
        let steps = stepsSinceFinal
        if batch.values.contains(where: \.final) { stepsSinceFinal = 0 }
        let elapsed = nowNS() - t0
        for done in dones { done(elapsed, steps) }

        // Retire RawAX channels whose async MIG replies reported repeated AXErrors on EVERY batch
        // (non-final 120 Hz stretches must fall back immediately, never freeze until a `final` batch).
        if !rawChans.isEmpty {
            var badWids: [WindowID]? = nil
            for (wid, ch) in rawChans where RawAX.errorCount(ch) >= 4 {
                if badWids == nil { badWids = [wid] } else { badWids!.append(wid) }
            }
            if let badWids {
                for wid in badWids {
                    rawFailedWids.insert(wid)
                    dropRawChan(wid, clearFailure: false)
                }
            }
        }

        guard !finals.isEmpty else { return true }
        // Fast 1-frame (+8 ms) heal for cross-display async screen-change clamps (e.g. Chromium
        // finishing `NSWindowDidChangeScreenNotification` one runloop turn after `applyFrames`).
        let crossedFinals = finals.filter(\.5)
        if !crossedFinals.isEmpty {
            queue.asyncAfter(deadline: .now() + 0.008) { [self] in
                for (wid, rect, el, g, _, _) in crossedFinals where generation[wid] == g && landedGen[wid] != g {
                    if let b = SkyLight.bounds(wid),
                       !AppWorker.differ(Rect(x: b.minX, y: b.minY, width: b.width, height: b.height), rect, by: 2) {
                        continue
                    }
                    guard let actual = frame(of: el), AppWorker.differ(actual, rect, by: 4) else { continue }
                    quietly {
                        if abs(actual.x - rect.x) > 2 || abs(actual.y - rect.y) > 2 { setPosition(el, rect) }
                        if abs(actual.width - rect.width) > 4 || abs(actual.height - rect.height) > 4 { timedSetSize(el, rect) }
                        if let after = frame(of: el), abs(after.x - rect.x) > 2 || abs(after.y - rect.y) > 2 {
                            setPosition(el, rect)
                        }
                    }
                }
            }
        }
        // Where they came to rest, read a few frames later, and again a moment after that
        // if it isn't where asked (`settle`).
        let settled = finals
        queue.asyncAfter(deadline: .now() + 0.025) { [self] in
            let sdk26 = isSDK26Cached()
            let allowRaw = resizeCostMs > 0 && resizeCostMs < 12.0 && rawSizesSinceSample < 24
            var off: [(WindowID, Rect, AXUIElement, Int, Rect?, Rect)] = []
            for (wid, rect, el, g, before, crossed) in settled where generation[wid] == g {
                // Fast path: WindowServer bounds (~12 µs, zero app IPC) confirm exact or cell-snapped landing.
                let readAt = nowNS()
                if let b = SkyLight.bounds(wid) {
                    let sl = Rect(x: b.minX, y: b.minY, width: b.width, height: b.height)
                    let exactMatch = !AppWorker.differ(sl, rect, by: 1)
                    let snapMatch: Bool = {
                        guard !exactMatch, let snap = snappedSize[wid] else { return false }
                        return abs(snap.asked.width - rect.width) <= 0.5 && abs(snap.asked.height - rect.height) <= 0.5
                            && abs(sl.x - rect.x) <= 2 && abs(sl.y - rect.y) <= 2
                            && abs(sl.width - snap.actual.width) <= 1 && abs(sl.height - snap.actual.height) <= 1
                    }()
                    if exactMatch || snapMatch {
                        lastSeen[wid] = sl
                        landedGen[wid] = g
                        noteLanding(wid, rect, sl)
                        onSettled?(wid, readAt)
                        continue
                    }
                }
                let axReadAt = nowNS()
                guard var actual = frame(of: el)
                    ?? SkyLight.bounds(wid).map({ Rect(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height) }) else {
                    onSettled?(wid, nil)
                    continue
                }
                let short = rect.width - actual.width > AppWorker.minSizeSlack || rect.height - actual.height > AppWorker.minSizeSlack
                let over = actual.width > rect.width + 4 || actual.height > rect.height + 4
                let displaced = !over && (abs(actual.x - rect.x) > 4 || abs(actual.y - rect.y) > 4)
                let changed = before.map { AppWorker.differ(actual, $0, by: 1) } ?? true
                let sizeChanged = before.map { abs(actual.width - $0.width) > 1 || abs(actual.height - $0.height) > 1 } ?? true
                if AppWorker.differ(actual, rect, by: 4),
                   crossed || (((short && sizeChanged) || (displaced && changed)) && !isHealRefused(wid, asked: rect, actual: actual)) {
                    let preHeal = actual
                    quietly {
                        let healPos = abs(actual.x - rect.x) > 0.5 || abs(actual.y - rect.y) > 0.5
                        let healSize = abs(actual.width - rect.width) > 0.5 || abs(actual.height - rect.height) > 0.5
                        if !healSize {
                            if healPos { setPosition(el, rect) }
                        } else if let layout = AppWorker.displayLayout(for: rect), !crossed {
                            let uc = sdk26 && healPos
                            let plan = MovePlan.resizePlan(from: actual, to: rect, on: layout.own, others: layout.others, allowDirect: uc)
                            applyPlannedMoveResize(el, wid: wid, cur: actual, target: rect, plan: plan,
                                                   posChanged: healPos, updateCycle: uc, useRawAX: allowRaw)
                        } else if rect.width <= actual.width && rect.height <= actual.height {
                            setSize(el, rect)
                            setPosition(el, rect)
                        } else {
                            setPosition(el, rect)
                            setSize(el, rect)
                        }
                    }
                    if let healed = frame(of: el) {
                        actual = healed
                        if !AppWorker.differ(actual, preHeal, by: 1) {
                            healRefused[wid] = (rect, actual)
                        } else {
                            healRefused[wid] = nil
                        }
                        if let onDiag {
                            onDiag(wid, String(format: "+25ms heal(%@): %.0f,%.0f %.0fx%.0f -> %.0f,%.0f %.0fx%.0f (want %.0f,%.0f %.0fx%.0f)",
                                               crossed ? "crossed" : (short ? "short" : "displaced"),
                                               preHeal.x, preHeal.y, preHeal.width, preHeal.height,
                                               actual.x, actual.y, actual.width, actual.height,
                                               rect.x, rect.y, rect.width, rect.height))
                        }
                        if !AppWorker.differ(actual, rect, by: 1) {
                            lastSeen[wid] = actual
                            landedGen[wid] = g
                            noteLanding(wid, rect, actual)
                            onSettled?(wid, nowNS())
                            continue
                        }
                    }
                }
                lastSeen[wid] = actual
                if AppWorker.differ(actual, rect, by: 1) {
                    off.append((wid, rect, el, g, before, actual))
                } else {
                    landedGen[wid] = g
                    noteLanding(wid, rect, actual)
                    onSettled?(wid, axReadAt)
                }
            }
            guard !off.isEmpty else { return }
            let held = off
            queue.asyncAfter(deadline: .now() + 0.03) { [self] in
                for (wid, rect, el, g, before, first) in held where generation[wid] == g { settle(wid, rect, el, g, before, first) }
            }
        }
        // Re-apply resting frames that didn't land at +25 ms.
        queue.asyncAfter(deadline: .now() + 0.15) { [self] in
            for (wid, rect, el, g, _, _) in settled where generation[wid] == g && landedGen[wid] != g {
                let readAt = nowNS()
                guard let actual = frame(of: el)
                    ?? SkyLight.bounds(wid).map({ Rect(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height) }) else {
                    onSettled?(wid, nil)
                    continue
                }
                lastSeen[wid] = actual
                // 4 px slack: terminals snap to whole cells.
                guard AppWorker.differ(actual, rect, by: 4) else { noteLanding(wid, rect, actual); onSettled?(wid, readAt); continue }
                if let onDiag {
                    onDiag(wid, String(format: "+150ms retry: got %.0f,%.0f %.0fx%.0f want %.0f,%.0f %.0fx%.0f",
                                       actual.x, actual.y, actual.width, actual.height,
                                       rect.x, rect.y, rect.width, rect.height))
                }
                quietly {
                    let retryPos = abs(actual.x - rect.x) > 0.5 || abs(actual.y - rect.y) > 0.5
                    let retrySize = abs(actual.width - rect.width) > 0.5 || abs(actual.height - rect.height) > 0.5
                    let sdk26 = isSDK26Cached()
                    let allowRaw = resizeCostMs > 0 && resizeCostMs < 12.0 && rawSizesSinceSample < 24
                    if !retrySize {
                        if retryPos { setPosition(el, rect) }
                    } else if let layout = AppWorker.displayLayout(for: rect) {
                        let uc = sdk26 && retryPos
                        let plan = MovePlan.resizePlan(from: actual, to: rect, on: layout.own, others: layout.others, allowDirect: uc)
                        applyPlannedMoveResize(el, wid: wid, cur: actual, target: rect, plan: plan,
                                               posChanged: retryPos, updateCycle: uc, useRawAX: allowRaw)
                    } else if rect.width <= actual.width && rect.height <= actual.height {
                        setSize(el, rect)
                        setPosition(el, rect)
                    } else {
                        setPosition(el, rect)
                        setSize(el, rect)
                    }
                }
                let wider = actual.width > rect.width + AppWorker.minSizeSlack
                let taller = actual.height > rect.height + AppWorker.minSizeSlack
                queue.asyncAfter(deadline: .now() + 0.3) { [self] in
                    guard generation[wid] == g else { return }
                    guard let now = frame(of: el)
                        ?? SkyLight.bounds(wid).map({ Rect(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height) }) else {
                        onSettled?(wid, nil)
                        return
                    }
                    lastSeen[wid] = now
                    noteLanding(wid, rect, now)
                    // Still bigger after the second try: that's its minimum.
                    let w = wider && now.width > rect.width + AppWorker.minSizeSlack ? now.width : nil
                    let h = taller && now.height > rect.height + AppWorker.minSizeSlack ? now.height : nil
                    if w != nil || h != nil { onMinSize?(wid, w, h) }
                    onSettled?(wid, nil)
                }
            }
        }
        return true
    }

    private static func differ(_ a: Rect, _ b: Rect, by px: Double) -> Bool {
        abs(a.x - b.x) > px || abs(a.y - b.y) > px || abs(a.width - b.width) > px || abs(a.height - b.height) > px
    }

    /// Tells main when a window rests off the frame asked for, and when it's back on it.
    private func noteLanding(_ wid: WindowID, _ asked: Rect, _ actual: Rect) {
        if AppWorker.differ(actual, asked, by: 0.5) { offTarget.insert(wid) } else if offTarget.remove(wid) == nil { return }
        onLanded?(wid, asked, actual)
    }

    /// `first` was read shortly after asking for `rect`, `before` is the frame it had. Not
    /// where asked, unchanged since `first`, and a size other than before: the app took the
    /// request at once and holds the window there. Report it; if it's bigger than asked,
    /// that's its minimum. A size still as before says nothing (at its limit already, or an
    /// app that hasn't started resizing), and one still changing is an app animating its
    /// own frame: both are left to the later check.
    private func settle(_ wid: WindowID, _ rect: Rect, _ el: AXUIElement, _ g: Int, _ before: Rect?, _ first: Rect) {
        let readAt = nowNS()
        guard let now = frame(of: el) else { return }
        lastSeen[wid] = now
        guard AppWorker.differ(now, rect, by: 1) else {
            landedGen[wid] = g
            noteLanding(wid, rect, now)
            onSettled?(wid, readAt)
            return
        }
        guard !AppWorker.differ(now, first, by: 0.5) else { return }
        // A cell-snapping app (e.g. Terminal / Ghostty) often settles at the exact requested origin
        // a few pixels smaller than `rect` (up to one character cell). Accept it immediately and
        // cache its snapped size so subsequent same-size moves skip `setSize` and confirm in 12 µs.
        if abs(now.x - rect.x) <= 2 && abs(now.y - rect.y) <= 2
            && now.width <= rect.width + 1 && now.height <= rect.height + 1
            && rect.width - now.width <= AppWorker.minSizeSlack
            && rect.height - now.height <= AppWorker.minSizeSlack {
            snapsToSteps = true
            snappedSize[wid] = (CGSize(width: rect.width, height: rect.height), CGSize(width: now.width, height: now.height))
            landedGen[wid] = g
            noteLanding(wid, rect, now)
            onSettled?(wid, readAt)
            return
        }
        let wrongOrigin = abs(now.x - rect.x) > 4 || abs(now.y - rect.y) > 4
        let sameAsBefore = before.map { abs(now.width - $0.width) <= 0.5 && abs(now.height - $0.height) <= 0.5 } ?? false
        if sameAsBefore || (before == nil && wrongOrigin) {
            // Window sat motionless (`now == first`) at its pre-tile size (e.g. Electron overwrote
            // pre-show `prePlace`) or at a stale origin after unhide/wake: re-apply immediately at
            // +55 ms instead of waiting for the +150 ms retry (or a 1 s self-resize fallback).
            if AppWorker.differ(now, rect, by: 4) {
                if let onDiag {
                    onDiag(wid, String(format: "+55ms re-apply: got %.0f,%.0f %.0fx%.0f want %.0f,%.0f %.0fx%.0f",
                                       now.x, now.y, now.width, now.height,
                                       rect.x, rect.y, rect.width, rect.height))
                }
                quietly {
                    let rePos = abs(now.x - rect.x) > 0.5 || abs(now.y - rect.y) > 0.5
                    let reSize = abs(now.width - rect.width) > 0.5 || abs(now.height - rect.height) > 0.5
                    let sdk26 = isSDK26Cached()
                    let allowRaw = resizeCostMs > 0 && resizeCostMs < 12.0 && rawSizesSinceSample < 24
                    if !reSize {
                        if rePos { setPosition(el, rect) }
                    } else if let layout = AppWorker.displayLayout(for: rect) {
                        let uc = sdk26 && rePos
                        let plan = MovePlan.resizePlan(from: now, to: rect, on: layout.own, others: layout.others, allowDirect: uc)
                        applyPlannedMoveResize(el, wid: wid, cur: now, target: rect, plan: plan,
                                               posChanged: rePos, updateCycle: uc, useRawAX: allowRaw)
                    } else if rect.width <= now.width && rect.height <= now.height {
                        setSize(el, rect)
                        setPosition(el, rect)
                    } else {
                        setPosition(el, rect)
                        setSize(el, rect)
                    }
                }
            }
            return
        }
        guard before != nil else { return }
        noteLanding(wid, rect, now)
        guard onMinSize != nil else { return }
        var w = now.width > rect.width + 4 ? now.width : nil
        var h = now.height > rect.height + 4 ? now.height : nil
        guard w != nil || h != nil else { return }
        // A few pixels over may be a terminal rounding to whole cells, not a minimum:
        // ask for less and see whether it can.
        let slightW = w != nil && now.width <= rect.width + AppWorker.minSizeSlack
        let slightH = h != nil && now.height <= rect.height + AppWorker.minSizeSlack
        if slightW || slightH {
            if !snapsToSteps {
                let less = Rect(x: now.x, y: now.y,
                                width: slightW ? max(50, now.width - 2 * AppWorker.minSizeSlack) : now.width,
                                height: slightH ? max(50, now.height - 2 * AppWorker.minSizeSlack) : now.height)
                quietly { setSize(el, less) }
                if let got = frame(of: el),
                   (slightW && got.width < now.width - 4) || (slightH && got.height < now.height - 4) {
                    snapsToSteps = true
                }
                quietly { setPosition(el, rect); setSize(el, rect) }
            }
            if snapsToSteps {
                if slightW { w = nil }
                if slightH { h = nil }
            }
        }
        if w != nil || h != nil {
            onMinSize?(wid, w, h)
        } else if snapsToSteps && abs(now.x - rect.x) <= 2 && abs(now.y - rect.y) <= 2 {
            snappedSize[wid] = (CGSize(width: rect.width, height: rect.height), CGSize(width: now.width, height: now.height))
            landedGen[wid] = g
            onSettled?(wid, readAt)
        }
    }

    /// Run AX writes with `AXEnhancedUserInterface` held `false` via a re-entrant idle lease.
    /// Confirmed-false checks are also leased (2 s TTL) so animation frames, resizes, and unparks
    /// never pay a redundant blocking `AXEnhancedUserInterface` read IPC on normal apps.
    private func quietly(_ writes: () -> Void) {
        if euiLeaseDepth == 0 {
            euiRestoreWork?.cancel()
            euiRestoreWork = nil
            if !euiHeldOff {
                let now = nowNS()
                if now >= euiCheckedUntil {
                    var v: CFTypeRef?
                    let err = AXUIElementCopyAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, &v)
                    if err == .success, (v as? NSNumber)?.boolValue == true {
                        AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
                        euiHeldOff = true
                        euiCheckedUntil = 0
                        lock.lock(); euiWarmUntil = 0; lock.unlock()
                    } else if err == .success || err == .attributeUnsupported || err == .noValue {
                        let until = now &+ 2_000_000_000
                        euiCheckedUntil = until
                        lock.lock(); euiWarmUntil = until; lock.unlock()
                    }
                }
            }
        }
        euiLeaseDepth += 1
        writes()
        euiLeaseDepth -= 1
        if euiLeaseDepth == 0 && euiHeldOff { scheduleEUIRestore() }
    }

    /// Queue only. Re-arms itself while `pending` still has work (including isPark-only batches that
    /// skip `quietly`), so `AXEnhancedUserInterface` is never leaked at `false` after park/no-op drains.
    private func scheduleEUIRestore() {
        euiRestoreWork?.cancel()
        euiLeaseGen &+= 1
        let g = euiLeaseGen
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.euiLeaseDepth == 0, self.euiHeldOff, self.euiLeaseGen == g else { return }
            self.lock.lock()
            let busy = !self.pending.isEmpty || !self.frontPriority.isEmpty || !self.priority.isEmpty
            self.lock.unlock()
            if busy {
                self.scheduleEUIRestore()
                return
            }
            self.euiHeldOff = false
            self.euiCheckedUntil = 0
            self.lock.lock(); self.euiWarmUntil = 0; self.lock.unlock()
            self.euiRestoreWork = nil
            AXUIElementSetAttributeValue(self.axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
        euiRestoreWork = work
        queue.asyncAfter(deadline: .now() + 0.22, execute: work)
    }

    /// Checks a minimum that's only supposed (another window's, or one a resize ran into): asks
    /// `wid` for less, after the frames already queued, and reports the frame it took (nil if
    /// that can't be told). A real minimum shows nothing; a window that shrank stays so, for
    /// the caller to lay out again.
    func askForLess(_ wid: WindowID, width: Double?, height: Double?, done: @escaping @Sendable (Rect?) -> Void) {
        afterFrames { [self] in
            guard let el = elements[wid], let was = frame(of: el) else { return done(nil) }
            // Cancel any pending +150 ms retry for the larger frame so it can't overwrite this probe.
            let g = (generation[wid] ?? 0) + 1
            generation[wid] = g
            let less = Rect(x: was.x, y: was.y, width: width ?? was.width, height: height ?? was.height)
            quietly { setSize(el, less) }
            if let got = frame(of: el), got.width < was.width - 1 || got.height < was.height - 1 {
                return done(tookLess(wid, was, got))
            }
            // No change at once: an app that resizes late may still take it.
            queue.asyncAfter(deadline: .now() + 0.25) { [self] in
                done(generation[wid] == g ? tookLess(wid, was, frame(of: el)) : nil)
            }
        }
    }

    /// `askForLess`'s answer: a window that shrank is written again by the next layout.
    private func tookLess(_ wid: WindowID, _ was: Rect, _ got: Rect?) -> Rect? {
        guard let got else { return nil }
        lastSeen[wid] = got
        if got.width < was.width - 1 || got.height < was.height - 1 {
            lastApplied[wid] = nil
            generation[wid] = (generation[wid] ?? 0) + 1
        }
        return got
    }

    /// Run `work` on this app's queue after the frames already queued.
    private func afterFrames(_ work: @escaping () -> Void) {
        lock.lock()
        deferred.append(work)
        let schedule = !drainScheduled
        drainScheduled = true
        lock.unlock()
        if schedule { queue.async { [self] in drain() } }
    }

    /// Dry-run predicted tile passed from `@MainActor` on `kAXWindowCreatedNotification` so
    /// `inspectCreated` can size and position standard tiled windows on the very first AX turn
    /// (zero extra `@MainActor` → `worker.queue` hop, zero premature neighbor hole).
    struct PrePlaceSpec: Sendable {
        let rect: Rect
        let existingTiles: [(wid: WindowID, frame: Rect)]
        let titleSkipRules: [AppRule]
        let displayID: CGDirectDisplayID
        let otherAppNeighbors: [(pid: pid_t, wid: WindowID, rect: Rect)]
    }

    /// Phase 1 of synchronized new-window arrival: batched AX inspection of a just-created element
    /// plus immediate zero-hop pre-placement to `prePlace.rect` when validated as a standard,
    /// resizable, non-tab tiled window. Zero slow `SLSWindowQueryWindows` iterator on critical path.
    func inspectCreated(_ el: AXUIElement, eventAt: UInt64, prePlace: PrePlaceSpec? = nil,
                        done: @escaping @MainActor (DiscoveredWindow?, Bool, UInt64, UInt64, String) -> Void) {
        urgentFront { [self] in
            let t0 = nowNS()
            var wid: CGWindowID = 0
            if let cached = elementToWid[el] {
                wid = cached
            } else {
                guard _AXUIElementGetWindow(el, &wid) == .success, wid != 0 else {
                    let doneAt = nowNS()
                    DispatchQueue.main.async { done(nil, false, doneAt &- t0, doneAt, "") }
                    return
                }
                elementToWid[el] = wid
            }
            let t1 = nowNS()
            var batch: [AnyObject?]? = AppWorker.failBatch.load() > 0 ? nil : attributes(el, AppWorker.discoverAttrs)
            if batch == nil {
                batch = AppWorker.discoverAttrs.map { name -> AnyObject? in
                    var v: CFTypeRef?
                    return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
                }
            }
            let t2 = nowNS()
            guard let a = batch else {
                let doneAt = nowNS()
                DispatchQueue.main.async { done(nil, false, doneAt &- t0, doneAt, "") }
                return
            }
            let role = a[0] as? String, subrole = a[1] as? String ?? ""
            let minimized = (a[3] as? NSNumber)?.boolValue == true, fullscreen = (a[4] as? NSNumber)?.boolValue == true
            let dialog = dialogSubroles.contains(subrole) || dialogIdentifiers.contains(a[2] as? String ?? "")
            guard role == (kAXWindowRole as String),
                  subrole == (kAXStandardWindowSubrole as String) || dialog,
                  !minimized, !fullscreen,
                  let frame = AppWorker.rect(a[5], a[6]) else {
                let doneAt = nowNS()
                DispatchQueue.main.async { done(nil, false, doneAt &- t0, doneAt, "") }
                return
            }
            let title = a[7] as? String ?? ""
            let resizable: Bool
            if dialog {
                resizable = false
            } else if resizableCache[wid] == true {
                resizable = true
            } else {
                var settable: DarwinBoolean = false
                AXUIElementIsAttributeSettable(el, kAXSizeAttribute as CFString, &settable)
                resizable = settable.boolValue
                if resizable { resizableCache[wid] = true }
            }
            let t3 = nowNS()
            AXUIElementSetMessagingTimeout(el, AppWorker.messagingTimeout)
            let onScreen = dialog ? (SkyLight.isOrderedIn(wid) ?? (WindowManager.onScreenWindows()[wid] != nil)) : true
            elements[wid] = el
            lock.lock(); axElementsCache[wid] = el; axElementToWidCache[el] = wid; lock.unlock()
            lastSeen[wid] = frame

            let isFinder = bundleID == "com.apple.finder"
            let volInfo: (onVolume: Bool, knownDoc: Bool) = isFinder ? Self.finderVolumeInfo(el) : (false, true)
            var prePlaceTarget: Rect? = nil
            if let pre = prePlace, !dialog, resizable, !volInfo.onVolume, !(isFinder && !volInfo.knownDoc) {
                // Defer any same-app, same-frame arrival to `rescanNow` so `sync()` can tell
                // cleanly whether the old tab left `AXWindows` (native tab) or stayed (new window).
                let isNativeTab = pre.existingTiles.contains { existing in
                    abs(existing.frame.x - frame.x) <= 6 && abs(existing.frame.y - frame.y) <= 6
                        && abs(existing.frame.width - frame.width) <= 6 && abs(existing.frame.height - frame.height) <= 6
                }
                let matchesSkipRule = pre.titleSkipRules.contains {
                    $0.matches(bundleID: bundleID, appName: name, title: title)
                }
                if !isNativeTab && !matchesSkipRule {
                    prePlaceTarget = pre.rect
                    lastApplied[wid] = pre.rect
                    generation[wid] = (generation[wid] ?? 0) + 1
                    unverified.insert(wid)
                }
            }
            let t4 = nowNS()
            let win = DiscoveredWindow(wid: wid, frame: frame, resizable: resizable,
                                       title: title, dialog: dialog,
                                       minSize: limits[wid], cornerRadius: cornersCache[wid],
                                       level: levelsCache[wid], dmgVolume: volInfo.onVolume,
                                       dmgDocPending: isFinder && !volInfo.knownDoc)
            let ns = t4 &- t0
            let detail = String(format: "q=%.1f wid=%.1f attr=%.1f set=%.1f%@",
                                Double(t0 &- eventAt) / 1e6, Double(t1 &- t0) / 1e6,
                                Double(t2 &- t1) / 1e6, Double(t3 &- t2) / 1e6,
                                prePlaceTarget != nil ? " pre=1" : "")
            DispatchQueue.main.async { done(win, onScreen, ns, t4, detail) }

            if let target = prePlaceTarget, AppWorker.differ(frame, target, by: 0.5) {
                prePlacedWids.insert(wid)
                let srcDisp = AppWorker.displayInfo(for: frame)
                let dstDisp = AppWorker.displayInfo(for: target)
                let crossing = srcDisp != nil && dstDisp != nil && srcDisp!.index != dstDisp!.index
                let posChanged = abs(frame.x - target.x) > 0.5 || abs(frame.y - target.y) > 0.5
                let sizeChanged = abs(frame.width - target.width) > 0.5 || abs(frame.height - target.height) > 0.5
                let sdk26 = isSDK26Cached()
                let allowRaw = resizeCostMs > 0 && resizeCostMs < 12.0 && rawSizesSinceSample < 24
                quietly {
                    if !sizeChanged {
                        if posChanged { setPosition(el, target) }
                    } else if crossing {
                        if posChanged { setPosition(el, target) }
                        timedSetSize(el, target)
                        if let actual = self.frame(of: el) {
                            let posClamped = abs(actual.x - target.x) > 2 || abs(actual.y - target.y) > 2
                            let sizeClamped = abs(actual.width - target.width) > 4 || abs(actual.height - target.height) > 4
                            if posClamped { setPosition(el, target) }
                            if sizeClamped {
                                timedSetSize(el, target)
                                if let after = self.frame(of: el),
                                   abs(after.x - target.x) > 2 || abs(after.y - target.y) > 2 {
                                    setPosition(el, target)
                                }
                            }
                        } else if let dst = dstDisp?.bounds,
                                  target.x + frame.width > dst.maxX + 1 || target.y + frame.height > dst.maxY + 1 {
                            setPosition(el, target)
                        }
                    } else if let layout = AppWorker.displayLayout(for: target) {
                        let uc = sdk26 && posChanged
                        let plan = MovePlan.resizePlan(from: frame, to: target, on: layout.own, others: layout.others, allowDirect: uc)
                        applyPlannedMoveResize(el, wid: wid, cur: frame, target: target, plan: plan,
                                               posChanged: posChanged, updateCycle: uc, useRawAX: allowRaw)
                    } else {
                        let shrinking = target.width <= frame.width && target.height <= frame.height
                        let fitsHere = AppWorker.fitsOnScreen(x: frame.x, y: frame.y, width: target.width, height: target.height)
                        if shrinking || fitsHere {
                            timedSetSize(el, target)
                            if posChanged { setPosition(el, target) }
                        } else {
                            if posChanged { setPosition(el, target) }
                            timedSetSize(el, target)
                        }
                    }
                }
            }
        }
    }

    /// Run `work` on this app's queue ahead of animation frames.
    func urgent(_ work: @escaping () -> Void) {
        lock.lock()
        priority.append(work)
        let schedule = !drainScheduled
        drainScheduled = true
        lock.unlock()
        if schedule { queue.async { [self] in drain() } }
    }

    /// Run `work` at the very front of `priority` (used by `inspectCreated` so new-window placement
    /// never waits behind queued rescans or focus reads).
    private func urgentFront(_ work: @escaping () -> Void) {
        lock.lock()
        // FIFO among front-priority arrivals (window-creation order), ahead of older `urgent` items.
        frontPriority.append(work)
        let schedule = !drainScheduled
        drainScheduled = true
        lock.unlock()
        if schedule { queue.async { [self] in drain() } }
    }

    /// Run any urgent work (queue only).
    private func runPriority() {
        lock.lock()
        let front = frontPriority
        frontPriority = []
        let urgent = priority
        priority = []
        lock.unlock()
        for w in front { w() }
        for w in urgent { w() }
    }

    /// Forget what we last applied, so the next layout pass rewrites the window.
    func invalidate(_ wid: WindowID) {
        urgent { [self] in lastApplied[wid] = nil }
    }

    /// Purge cached AX state once WindowManager removes `wid` (e.g. `orderOut`-hidden windows).
    func forget(_ wid: WindowID) {
        urgent { [self] in
            let removedEl = elements.removeValue(forKey: wid)
            if let el = removedEl { elementToWid[el] = nil }
            dropRawChan(wid)
            lock.lock()
            axElementsCache[wid] = nil
            if let el = removedEl { axElementToWidCache[el] = nil }
            lock.unlock()
            lastApplied[wid] = nil
            snappedSize[wid] = nil
            prePlacedWids.remove(wid)
            generation[wid] = (generation[wid] ?? 0) + 1
            closeOrderNotified[wid] = nil
            landedGen[wid] = nil
            offTarget.remove(wid)
            lastSeen[wid] = nil
            unverified.remove(wid)
            limits[wid] = nil
            limitReads[wid] = nil
            cornersCache[wid] = nil
            levelsCache[wid] = nil
            resizableCache[wid] = nil
            healRefused[wid] = nil
            recentlyUnparkedAt[wid] = nil
            parkedFrom[wid] = nil
        }
    }

    /// True when this app's `AXEnhancedUserInterface` lease is warm (verified within 2 s) and it is
    /// not a slow resizer, so a `moveOnly` workspace switch can safely fire in a single vblank wave.
    var isWarmForSingleWave: Bool {
        let now = nowNS()
        lock.lock(); defer { lock.unlock() }
        return now < euiWarmUntil && (resizeCostEMA == 0 || resizeCostEMA < 14.0)
    }

    /// Speculative modifier-down pre-wakeup: runs a non-mutating `AXEnhancedUserInterface` read
    /// from a `Workgroup` `USER_INTERACTIVE` thread so XNU's Mach QoS voucher (`voucher_mach_msg_set`)
    /// wakes App-Napped background apps onto P-cores 40–100 ms before the switch key lands, while
    /// pre-populating `euiCheckedUntil` so the switch pays zero EUI read overhead.
    var needsPrewarm: Bool {
        let now = nowNS()
        lock.lock(); defer { lock.unlock() }
        return now >= euiWarmUntil && now >= euiPrewarmBackoffUntil
            && now &- lastPrewarmAt >= 400_000_000 && pending.isEmpty
    }

    func prewarm() {
        let now = nowNS()
        lock.lock()
        let skip = now < euiWarmUntil || now < euiPrewarmBackoffUntil || now &- lastPrewarmAt < 400_000_000 || !pending.isEmpty
        if !skip { lastPrewarmAt = now }
        lock.unlock()
        guard !skip else { return }
        queue.async { [self] in
            if euiLeaseDepth > 0 || euiHeldOff { return }
            let hung = psn.map { SkyLight.isAppUnresponsive(psn: $0) } ?? SkyLight.isAppUnresponsive(pid: pid)
            if hung { return }
            if nowNS() < euiCheckedUntil { return }
            var v: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, &v)
            let end = nowNS()
            if err == .success, (v as? NSNumber)?.boolValue == true {
                // App has EUI enabled: do not leave it toggled off on a speculative modifier press.
                lock.lock(); euiPrewarmBackoffUntil = end &+ 1_000_000_000; lock.unlock()
            } else if err == .success || err == .attributeUnsupported || err == .noValue {
                let until = end &+ 2_000_000_000
                euiCheckedUntil = until
                lock.lock(); euiWarmUntil = until; lock.unlock()
            } else {
                // Timeout/error: back off 2 s on queue without marking EUI confirmed-warm.
                lock.lock(); euiPrewarmBackoffUntil = end &+ 2_000_000_000; lock.unlock()
            }
        }
    }

    // MARK: Focus / actions

    /// Make `wid` key.
    /// - Cross-app (`frontFirst == true`): fires `_SLPSSetFrontProcessWithOptions(wid: 0)` on
    ///   `frontFocusWorkloop` **in parallel** with `AXMain` + `2× SLPSPostEventRecordTo(wid)` on
    ///   `focusQueue` (decoupled from `worker.queue` AX frames). Passing `wid = 0` lets AppKit's
    ///   `_handleActivatedEvent:` promote the `AXMain`-primed window immediately instead of waiting
    ///   for `SetFront` to return (`KEYWIN` 23.9 → 11.1–13.7 ms).
    /// - Same-app (`frontFirst == false`): runs `AXMain` first on `focusQueue`, then make-key.
    func focus(_ wid: WindowID, raise: Bool, afterFrames: Bool = false, frontFirst: Bool = false,
               dontUnhide: Bool = false, skipSetFront: Bool = false, singleWindow: Bool = false,
               epoch: UInt64? = nil, done: (@MainActor @Sendable () -> Void)? = nil) {
        let runFocus: @Sendable () -> Void = { [self] in
            if let epoch, !WindowManager.appSwitch.isCurrentFocusEpoch(epoch) {
                if let done { DispatchQueue.main.async { done() } }
                return
            }
            lock.lock(); let el = axElementsCache[wid]; lock.unlock()
            if frontFirst, let psn {
                // Only pass `wid = 0` when the app has a single window (avoids activating an old
                // sibling on a hidden workspace or swooshing Spaces); for multi-window apps, pass
                // `wid` concurrently with `AXMain` + make-key (`14.7 ms` KEYWIN, 0 Space/WS yanks).
                let sfWid: CGWindowID = singleWindow ? 0 : wid
                var deferredRecords = false
                if !skipSetFront {
                    let busy = AppWorker.frontFocusInFlight.withLock { n -> Bool in
                        let wasBusy = n > 0
                        n += 1
                        return wasBusy
                    }
                    deferredRecords = busy
                    AppWorker.frontFocusWorkloop.async {
                        defer { AppWorker.frontFocusInFlight.withLock { $0 -= 1 } }
                        if let epoch, !WindowManager.appSwitch.isCurrentFocusEpoch(epoch) { return }
                        _ = SkyLight.setFrontProcessOnly(psn: psn, wid: sfWid, dontUnhide: dontUnhide)
                        if busy {
                            if let epoch, !WindowManager.appSwitch.isCurrentFocusEpoch(epoch) { return }
                            _ = SkyLight.postMakeKeyRecords(psn: psn, wid: wid)
                        }
                    }
                }
                if let el { AXUIElementSetAttributeValue(el, kAXMainAttribute as CFString, kCFBooleanTrue) }
                if let epoch, !WindowManager.appSwitch.isCurrentFocusEpoch(epoch) {
                    if let done { DispatchQueue.main.async { done() } }
                    return
                }
                if !deferredRecords {
                    _ = SkyLight.postMakeKeyRecords(psn: psn, wid: wid)
                }
                if raise, let el { AXUIElementPerformAction(el, kAXRaiseAction as CFString) }
                if let done { DispatchQueue.main.async { done() } }
                return
            }
            if !frontFirst {
                // AXMain first: make-key alone doesn't switch between one app's windows.
                if let el { AXUIElementSetAttributeValue(el, kAXMainAttribute as CFString, kCFBooleanTrue) }
                if let epoch, !WindowManager.appSwitch.isCurrentFocusEpoch(epoch) {
                    if let done { DispatchQueue.main.async { done() } }
                    return
                }
            }
            if !skipSetFront {
                if let psn {
                    SkyLight.makeKeyWindow(psn: psn, wid: wid, dontUnhide: dontUnhide)
                } else {
                    SkyLight.makeKeyWindow(pid: pid, wid: wid)
                }
            } else if let psn {
                _ = SkyLight.postMakeKeyRecords(psn: psn, wid: wid)
            }
            if frontFirst {
                if let epoch, !WindowManager.appSwitch.isCurrentFocusEpoch(epoch) {
                    if let done { DispatchQueue.main.async { done() } }
                    return
                }
                if let el { AXUIElementSetAttributeValue(el, kAXMainAttribute as CFString, kCFBooleanTrue) }
            }
            if raise, let el { AXUIElementPerformAction(el, kAXRaiseAction as CFString) }
            if let done { DispatchQueue.main.async { done() } }
        }
        if afterFrames {
            self.afterFrames(runFocus)
        } else {
            focusQueue.async(execute: runFocus)
        }
    }

    /// A tab replaced `old` at the same frame: `rect` counts as applied, so nothing is written
    /// (discover has already dropped `old`'s state). Only heals physical size when `inspectCreated`
    /// actually executed a speculative `prePlace` on `new` (never resizes ordinary cell-snapped tabs).
    func adopt(_ old: WindowID, as new: WindowID, at rect: Rect?) {
        urgent { [self] in
            lastApplied[new] = rect
            if let snap = snappedSize.removeValue(forKey: old) { snappedSize[new] = snap }
            if let r = parkedFrom.removeValue(forKey: old) { parkedFrom[new] = r }
            guard prePlacedWids.remove(new) != nil, let rect, let el = elements[new],
                  let b = SkyLight.bounds(new) else { return }
            let cur = Rect(x: b.minX, y: b.minY, width: b.width, height: b.height)
            guard AppWorker.differ(cur, rect, by: 2) else { return }
            let posChg = abs(cur.x - rect.x) > 1 || abs(cur.y - rect.y) > 1
            let sizeChg = abs(cur.width - rect.width) > 2 || abs(cur.height - rect.height) > 2
            quietly {
                if !sizeChg {
                    if posChg { setPosition(el, rect) }
                } else if let layout = AppWorker.displayLayout(for: rect) {
                    let uc = isSDK26Cached() && posChg
                    let plan = MovePlan.resizePlan(from: cur, to: rect, on: layout.own, others: layout.others, allowDirect: uc)
                    applyPlannedMoveResize(el, wid: new, cur: cur, target: rect, plan: plan,
                                           posChanged: posChg, updateCycle: uc, useRawAX: false)
                } else {
                    if sizeChg { timedSetSize(el, rect) }
                    if posChg { setPosition(el, rect) }
                }
            }
        }
    }

    func raise(_ wid: WindowID) {
        urgent { [self] in
            if let el = elements[wid] { AXUIElementPerformAction(el, kAXRaiseAction as CFString) }
        }
    }

    private var menuItems: [String: AXUIElement] = [:]   // queue-owned
    private var missingMenuItems: Set<String> = []       // lock-guarded; negative cache for apps without File › New Window

    /// Whether `menu` › `item` was already confirmed absent from this app's menu bar (0 µs on main).
    func hasKnownMissingMenuItem(menu: String, item: String) -> Bool {
        let key = menu + "\u{1f}" + item
        lock.lock(); defer { lock.unlock() }
        return missingMenuItems.contains(key)
    }

    /// Press `menu` › `item` in the menu bar (e.g. File › New Window). Elements and missing items are cached.
    /// `afterFrames`: run after queued corner-parks so an app unhiding from another workspace
    /// finishes parking hidden siblings while idle instead of colliding with new-window creation.
    func pressMenuItem(menu: String, item: String, afterFrames: Bool = false, done: @escaping @MainActor (Bool, UInt64) -> Void) {
        let work = { [self] in
            let t0 = nowNS()
            let key = menu + "\u{1f}" + item
            var ok = false
            if let cached = menuItems[key] {
                ok = AXUIElementPerformAction(cached, kAXPressAction as CFString) == .success
            }
            if !ok {
                let lookup = findMenuItem(menu: menu, item: item)
                if let el = lookup.element {
                    menuItems[key] = el
                    lock.lock(); missingMenuItems.remove(key); lock.unlock()
                    ok = AXUIElementPerformAction(el, kAXPressAction as CFString) == .success
                } else if lookup.menuBarReady {
                    // Only negative-cache when the app's menu bar is actually populated (never during cold launch).
                    lock.lock(); missingMenuItems.insert(key); lock.unlock()
                }
            }
            let ns = nowNS() - t0
            DispatchQueue.main.async { done(ok, ns) }
        }
        if afterFrames { self.afterFrames(work) } else { urgent(work) }
    }

    private func findMenuItem(menu: String, item: String) -> (element: AXUIElement?, menuBarReady: Bool) {
        func children(_ el: AXUIElement) -> [AXUIElement]? {
            var v: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &v)
            guard err == .success else { return nil }
            return v as? [AXUIElement] ?? []
        }
        var bar: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXMenuBarAttribute as CFString, &bar) == .success,
              let bar, CFGetTypeID(bar) == AXUIElementGetTypeID() else { return (nil, false) }
        guard let topMenus = children(bar as! AXUIElement) else { return (nil, false) }
        // Require >= 3 top-level menus (past the cold-launch `[Apple, AppName]` placeholder)
        // AND error-free child reads before negative-caching `missingMenuItems`.
        let ready = topMenus.count >= 3
        guard let barItem = topMenus.first(where: { string($0, kAXTitleAttribute) == menu }) else { return (nil, ready) }
        guard let barChildren = children(barItem) else { return (nil, false) }
        guard let menuEl = barChildren.first else { return (nil, ready) }
        guard let items = children(menuEl) else { return (nil, false) }
        let found = items.first { string($0, kAXTitleAttribute) == item }
        return (found, ready)
    }

    private var parkedFrom: [WindowID: Rect] = [:]   // queue-owned: frames before parking
    private var limits: [WindowID: CGSize] = [:]     // queue-owned: each window's published minimum
    private var limitReads: [WindowID: Int] = [:]
    private var cornersCache: [WindowID: CGFloat] = [:]
    private var levelsCache: [WindowID: Int] = [:]
    private var resizableCache: [WindowID: Bool] = [:]
    /// Tests (`simulate-fault ax-batch`): the batched read of a window's attributes is refused.
    nonisolated static let failBatch = AtomicCount()

    private static let hierarchyAttrs: [String] = [kAXWindowsAttribute, kAXFocusedWindowAttribute] + discoverAttrs

    private static func hierarchyError(_ entry: NSDictionary?) -> AXError? {
        guard let raw = entry?.object(forKey: "error"),
              CFGetTypeID(raw as CFTypeRef) == AXValueGetTypeID(),
              AXValueGetType(raw as! AXValue) == .axError else { return nil }
        var err = AXError.success
        return AXValueGetValue(raw as! AXValue, .axError, &err) ? err : nil
    }

    /// Park a floating window off-screen, remembering where it was.
    /// `remembered` gets the frame it will come back to (for the parking journal).
    /// `carry` maps the frame it comes back to (its workspace moved to another display).
    func park(_ wid: WindowID, display: Rect, others: [Rect], carry: (@Sendable (Rect) -> Rect)? = nil,
              urgentFirst: Bool = false,
              remembered: (@Sendable (Rect) -> Void)? = nil, done: (@Sendable () -> Void)? = nil) {
        let body: () -> Void = { [self] in
            defer { done?() }
            guard let el = elements[wid], let f = frame(of: el) else { return }
            if parkedFrom[wid] == nil { parkedFrom[wid] = f }
            if let carry, let r = parkedFrom[wid] { parkedFrom[wid] = carry(r) }
            if let r = parkedFrom[wid] { remembered?(r) }
            let r = WindowManager.parkRect(display: display, width: f.width, height: f.height, others: others)
            quietly { setPosition(el, r) }
            lastApplied[wid] = nil
            generation[wid] = (generation[wid] ?? 0) + 1   // a pending recheck mustn't bring it back
        }
        if urgentFirst { urgentFront(body) } else { urgent(body) }
    }

    /// Put a parked floating window back where it was; `done(nil)` if that isn't known.
    func unpark(_ wid: WindowID, carry: (@Sendable (Rect) -> Rect)? = nil, done: (@Sendable (Rect?) -> Void)? = nil) {
        urgent { [self] in
            var restored: Rect? = nil
            if let el = elements[wid], let f = parkedFrom.removeValue(forKey: wid) {
                let target = carry?(f) ?? f
                quietly { setPosition(el, target) }
                generation[wid] = (generation[wid] ?? 0) + 1
                restored = target
            }
            done?(restored)
        }
    }

    /// Where a window parked before a restart came from (from the parking journal).
    func seedParked(_ wid: WindowID, _ frame: Rect) {
        urgent { [self] in if parkedFrom[wid] == nil { parkedFrom[wid] = frame } }
    }

    /// Toggle native fullscreen: take the app's fullscreen window out, else put `wid` in.
    func toggleFullscreen(_ wid: WindowID?) {
        urgent { [self] in
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &value) == .success,
               let v = value, CFGetTypeID(v) == AXUIElementGetTypeID() {
                let el = v as! AXUIElement
                if bool(el, "AXFullScreen") == true {
                    AXUIElementSetAttributeValue(el, "AXFullScreen" as CFString, kCFBooleanFalse)
                    return
                }
            }
            guard let wid, let el = elements[wid] else { return }
            AXUIElementSetAttributeValue(el, "AXFullScreen" as CFString, kCFBooleanTrue)
        }
    }

    func close(_ wid: WindowID) {
        urgent { [self] in
            let closeGen = (generation[wid] ?? 0) + 1
            generation[wid] = closeGen
            guard let el = elements[wid] else {
                onCloseInfo?(wid, "no AX element")
                return
            }
            func pressClose() -> (ok: Bool, pressed: Bool, detail: String) {
                var button: CFTypeRef?
                let berr = AXUIElementCopyAttributeValue(el, kAXCloseButtonAttribute as CFString, &button)
                guard berr == .success, let b = button, CFGetTypeID(b) == AXUIElementGetTypeID() else {
                    return (false, false, "closeButton err=\(berr.rawValue)")
                }
                let bel = b as! AXUIElement
                if bool(bel, kAXEnabledAttribute) == false {
                    return (false, false, "closeButton disabled")
                }
                let perr = AXUIElementPerformAction(bel, kAXPressAction as CFString)
                return (perr == .success, true, "closeButton press err=\(perr.rawValue)")
            }
            var res = pressClose()
            if !res.pressed, !manualAXEnabled {
                // Lazy fallback for Electron/custom-titlebar apps that expose AXCloseButton only after AXManualAccessibility.
                manualAXEnabled = true
                AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                res = pressClose()
            }
            if !res.pressed {
                let menuDetail = pressCloseMenu(wid, el)
                onCloseInfo?(wid, "\(res.detail); fallback: \(menuDetail)")
                return
            }
            // Early `SLSWindowIsOrderedIn` (~17 µs, zero AX IPC) polls catch windows that order out
            // before `kAXUIElementDestroyed` / `804` arrives, triggering an 8 ms rescan (safe for tabs).
            for delay in [0.025, 0.055, 0.090] {
                queue.asyncAfter(deadline: .now() + delay) { [self] in
                    guard closeOrderNotified[wid] != closeGen, generation[wid] == closeGen, elements[wid] != nil else { return }
                    if SkyLight.isOrderedIn(wid) == false {
                        closeOrderNotified[wid] = closeGen
                        onCloseOrderedOut?(wid)
                    }
                }
            }
            // Verify via `SLSWindowIsOrderedIn` (17 µs) 120 ms later:
            // - If ordered out (`false`), notify WindowManager immediately so `orderOut:` / Mac Catalyst
            //   apps (e.g. Clock) that neither destroy the window nor emit `kAXUIElementDestroyed`
            //   don't linger as ghost tiles.
            // - If still ordered in (`true`), fall back to File › Close (when focused with no sheet).
            queue.asyncAfter(deadline: .now() + 0.12) { [self] in
                guard generation[wid] == closeGen, let el = elements[wid] else { return }
                let orderedIn = SkyLight.isOrderedIn(wid)
                if orderedIn == false {
                    onCloseGone?(wid)
                    return
                }
                guard orderedIn == true else { return }
                let menuDetail = pressCloseMenu(wid, el)
                onCloseInfo?(wid, "closeButton still open at +120 ms; fallback: \(menuDetail)")
            }
        }
    }

    private func pressCloseMenu(_ wid: WindowID, _ el: AXUIElement) -> String {
        guard case .window(let fw) = focusedWindowID(), fw == wid else { return "not focused" }
        var sheets: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, "AXSheets" as CFString, &sheets) == .success,
           let arr = sheets as? [AnyObject], !arr.isEmpty {
            return "sheet open"
        }
        let candidates: [(String, String)] = [
            ("File", "Close Window"), ("File", "Close"), ("Window", "Close Window"), ("Window", "Close"),
        ]
        for (menu, item) in candidates {
            if let mel = findMenuItem(menu: menu, item: item).element,
               bool(mel, kAXEnabledAttribute) != false,
               AXUIElementPerformAction(mel, kAXPressAction as CFString) == .success {
                return "closed via \(menu) › \(item)"
            }
        }
        return "no enabled Close menu item"
    }

    // MARK: AX helpers (queue only)

    private func setPosition(_ el: AXUIElement, _ r: Rect) {
        var p = CGPoint(x: r.x, y: r.y)
        if let v = AXValueCreate(.cgPoint, &p) {
            AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, v)
        }
    }

    @discardableResult
    private func setSize(_ el: AXUIElement, _ r: Rect) -> AXError {
        var s = CGSize(width: r.width, height: r.height)
        guard let v = AXValueCreate(.cgSize, &s) else { return .failure }
        return AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, v)
    }

    private func frame(of el: AXUIElement) -> Rect? {
        guard let a = attributes(el, [kAXPositionAttribute as String, kAXSizeAttribute as String]) else { return nil }
        return AppWorker.rect(a[0], a[1])
    }

    static let discoverAttrs = [kAXRoleAttribute, kAXSubroleAttribute, "AXIdentifier", kAXMinimizedAttribute, "AXFullScreen",
                                kAXPositionAttribute, kAXSizeAttribute, kAXTitleAttribute] as [String]

    /// Several attributes in one round trip; an attribute that errs is nil. Nil if the app
    /// didn't answer.
    private func attributes(_ el: AXUIElement, _ names: [String], error: UnsafeMutablePointer<AXError>? = nil) -> [AnyObject?]? {
        var raw: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(el, names as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &raw)
        error?.pointee = err
        guard err == .success, let values = raw as? [AnyObject], values.count == names.count else { return nil }
        return values.map { v in
            if CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetType(v as! AXValue) == .axError { return nil }
            return v
        }
    }

    private static func rect(_ pos: AnyObject?, _ size: AnyObject?) -> Rect? {
        guard let pos, let size, CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        guard AXValueGetValue(pos as! AXValue, .cgPoint, &p), AXValueGetValue(size as! AXValue, .cgSize, &s) else { return nil }
        return Rect(x: p.x, y: p.y, width: s.width, height: s.height)
    }

    private func string(_ el: AXUIElement, _ attr: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
        return v as? String
    }

    private func bool(_ el: AXUIElement, _ attr: String) -> Bool? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
        return (v as? NSNumber)?.boolValue
    }
}

/// Scratch state for one parallel `RawAX` resize group: threads read immutable `items` and write
/// only their own `status[i]` slot inside `concurrentPerform` (barrier before caller reads results).
private final class ParallelRawJob: @unchecked Sendable {
    struct Item {
        let wid: WindowID
        let el: AXUIElement
        let rect: Rect
        let cur: Rect
        let nudge: Rect?
        let ch: UnsafeMutableRawPointer
        let final: Bool
        let startGen: Int
    }
    let items: [Item]
    let status: UnsafeMutablePointer<Int32>

    init(items: [Item]) {
        self.items = items
        status = UnsafeMutablePointer<Int32>.allocate(capacity: max(1, items.count))
        status.initialize(repeating: 0, count: max(1, items.count))
    }

    deinit {
        status.deinitialize(count: max(1, items.count))
        status.deallocate()
    }
}

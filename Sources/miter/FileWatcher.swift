import Foundation

/// Calls `changed` (main queue) after a file is written or replaced. Event-driven:
/// no work while idle. Watches the file (in-place writes) and its directory
/// (editors and Miter replace the file by rename); follows a symlink to its target.
@MainActor
final class FileWatcher {
    private let path: String
    private let changed: () -> Void
    nonisolated(unsafe) private var fileSource: DispatchSourceFileSystemObject?
    nonisolated(unsafe) private var dirSource: DispatchSourceFileSystemObject?
    nonisolated(unsafe) private var linkDirSource: DispatchSourceFileSystemObject?
    nonisolated(unsafe) private var pending: DispatchWorkItem?
    private var watchedTargetDir = ""
    private var watchedLinkDir = ""

    init(path: String, changed: @escaping () -> Void) {
        self.path = path
        self.changed = changed
        armFile()
    }

    deinit {
        pending?.cancel()
        fileSource?.cancel()
        dirSource?.cancel()
        linkDirSource?.cancel()
    }

    private static func nearestExistingDir(_ dir: String) -> String {
        var cur = dir
        let fm = FileManager.default
        while !cur.isEmpty && cur != "/" && !fm.fileExists(atPath: cur) {
            cur = (cur as NSString).deletingLastPathComponent
        }
        return cur.isEmpty ? "/" : cur
    }

    private func armFile() {
        let target = (path as NSString).resolvingSymlinksInPath
        let linkDir = FileWatcher.nearestExistingDir((path as NSString).deletingLastPathComponent)
        if linkDir != watchedLinkDir {
            linkDirSource?.cancel()
            watchedLinkDir = linkDir
            linkDirSource = source(for: linkDir, events: .write)
        }
        let targetDir = FileWatcher.nearestExistingDir((target as NSString).deletingLastPathComponent)
        if targetDir != watchedTargetDir {
            dirSource?.cancel()
            watchedTargetDir = targetDir
            dirSource = targetDir == linkDir ? nil : source(for: targetDir, events: .write)
        }
        fileSource?.cancel()
        fileSource = source(for: target, events: [.write, .extend, .delete, .rename, .attrib])
    }

    private func source(for p: String, events: DispatchSource.FileSystemEvent) -> DispatchSourceFileSystemObject? {
        let fd = open(p, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: events, queue: .main)
        s.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.fired() } }
        s.setCancelHandler { close(fd) }
        s.resume()
        return s
    }

    /// Coalesce a burst (write + rename + attrib) into one callback; re-arm on the new file.
    private func fired() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.armFile()
            self.changed()
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
    }
}

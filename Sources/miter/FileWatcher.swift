import Foundation

/// Calls `changed` (main queue) after a file is written or replaced. Event-driven:
/// no work while idle. Watches the file (in-place writes) and its directory
/// (editors and Miter replace the file by rename); follows a symlink to its target.
@MainActor
final class FileWatcher {
    private let path: String
    private let changed: () -> Void
    private var fileSource: DispatchSourceFileSystemObject?
    private var dirSource: DispatchSourceFileSystemObject?
    private var pending: DispatchWorkItem?

    init(path: String, changed: @escaping () -> Void) {
        self.path = path
        self.changed = changed
        let target = (path as NSString).resolvingSymlinksInPath
        dirSource = source(for: (target as NSString).deletingLastPathComponent, events: .write)
        armFile()
    }

    private func armFile() {
        fileSource?.cancel()
        fileSource = source(for: (path as NSString).resolvingSymlinksInPath, events: [.write, .extend, .delete, .rename, .attrib])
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

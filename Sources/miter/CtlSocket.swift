import Foundation

/// `miter ctl` transport: a unix socket in a 0700 directory, same-user peers
/// only (sandboxed apps can't reach it). See CLAUDE.md › Security.
enum CtlSocket {
    static var directory: String { NSString(string: "~/Library/Application Support/miter").expandingTildeInPath }
    static var path: String { directory + "/ctl.sock" }
    static var lockPath: String { directory + "/miter.lock" }
    nonisolated(unsafe) private static var listener: DispatchSourceRead?
    nonisolated(unsafe) private static var lockFD: Int32 = -1

    /// Acquires an exclusive non-blocking process lock in `directory` so two simultaneous launches
    /// cannot race past `otherRunning()` and unlink each other's socket.
    static func acquireInstanceLock() -> Bool {
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        chmod(directory, 0o700)
        let fd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return true }   // fail open to socket check if filesystem disallows flock
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            return false
        }
        lockFD = fd
        return true
    }

    private static func address() -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.enumerated() { buf[i] = UInt8(bitPattern: b) }
        }
        return addr
    }

    /// A socket connected to the running Miter, or nil.
    private static func connected() -> Int32? {
        guard var addr = address() else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        if ok != 0 { close(fd); return nil }
        return fd
    }

    /// Is another Miter answering on the socket?
    static func otherRunning() -> Bool {
        guard let fd = connected() else { return false }
        close(fd)
        return true
    }

    /// Start accepting commands; `handle` runs on the main queue, its reply goes back to the sender.
    static func listen(_ handle: @escaping @MainActor (String) -> String) {
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        chmod(directory, 0o700)
        guard var addr = address() else { print("ctl socket path too long"); return }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        unlink(path)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chmod(path, 0o600) == 0, Darwin.listen(fd, 8) == 0 else {
            print("couldn't listen on \(path): \(String(cString: strerror(errno)))"); close(fd); return
        }
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .userInteractive))
        src.setEventHandler {
            let conn = accept(fd, nil, nil)
            guard conn >= 0 else { return }
            defer { close(conn) }
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(conn, &uid, &gid) == 0, uid == getuid() else { return }
            var tv = timeval(tv_sec: 1, tv_usec: 0)      // a stalled client mustn't block later ones
            setsockopt(conn, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(conn, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var data = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            var readFailed = false
            while data.count <= 65_536 {
                let n = read(conn, &buf, buf.count)
                if n == 0 { break }
                if n < 0 {
                    if errno == EINTR { continue }
                    readFailed = true
                    break
                }
                data.append(buf, count: n)
            }
            guard !readFailed else { return }
            if data.count > 65_536 {
                let msg = Array("refused: payload too large\n".utf8)
                _ = msg.withUnsafeBufferPointer { write(conn, $0.baseAddress, $0.count) }
                return
            }
            guard let text = String(data: data, encoding: .utf8), !text.isEmpty else { return }   // empty: otherRunning's probe
            Workgroup.shared.beginBurstSync()
            let reply = DispatchQueue.main.sync { MainActor.assumeIsolated { handle(text) } }
            let bytes = Array((reply + "\n").utf8)       // always one byte at least: "answered"
            var sent = 0
            while sent < bytes.count {
                let n = bytes[sent...].withUnsafeBufferPointer { write(conn, $0.baseAddress, $0.count) }
                if n < 0 { if errno == EINTR { continue }; break }
                if n == 0 { break }
                sent += n
            }
        }
        src.resume()
        listener = src
    }

    /// Why a command got no reply.
    static let noAnswer = "Miter is running but not answering (5 s)"
    static let wentAway = "Miter stopped before answering"

    /// Send one command to the running daemon: its reply ("" if there was none: see
    /// `silence`), or nil if it isn't running.
    static func send(_ text: String) -> String? {
        guard let fd = connected() else { return nil }
        defer { close(fd) }
        let bytes = Array(text.utf8)
        var sent = 0
        while sent < bytes.count {
            let n = bytes[sent...].withUnsafeBufferPointer { write(fd, $0.baseAddress, $0.count) }
            if n < 0 { if errno == EINTR { continue }; return nil }
            if n == 0 { return nil }
            sent += n
        }
        shutdown(fd, SHUT_WR)
        var tv = timeval(tv_sec: 5, tv_usec: 0)          // a stuck daemon mustn't hang the terminal
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var reply = Data(), buf = [UInt8](repeating: 0, count: 4096)
        silence = noAnswer
        while true {                                     // until the daemon closes
            let n = read(fd, &buf, buf.count)
            if n < 0 { if errno == EINTR { continue }; break }
            if n == 0 { silence = wentAway; break }      // closed with nothing said: it exited or crashed
            reply.append(buf, count: n)
        }
        return String(decoding: reply, as: UTF8.self)
    }
    /// After a `send` that returned "": timed out, or the daemon went away.
    nonisolated(unsafe) static var silence = noAnswer
}

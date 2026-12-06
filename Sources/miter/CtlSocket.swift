import Foundation

/// `miter ctl` transport: a unix socket in a 0700 directory, same-user peers
/// only (sandboxed apps can't reach it). See CLAUDE.md › Security.
enum CtlSocket {
    static var directory: String { NSString(string: "~/Library/Application Support/miter").expandingTildeInPath }
    static var path: String { directory + "/ctl.sock" }
    nonisolated(unsafe) private static var listener: DispatchSourceRead?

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

    /// Is another Miter answering on the socket?
    static func otherRunning() -> Bool {
        guard var addr = address() else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        } == 0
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
            var one: Int32 = 1        // a sender that hung up mustn't kill Miter with SIGPIPE
            setsockopt(conn, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            var data = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while data.count < 65_536 {
                let n = read(conn, &buf, buf.count)
                if n <= 0 { break }
                data.append(buf, count: n)
            }
            guard let text = String(data: data, encoding: .utf8), !text.isEmpty else { return }   // empty: otherRunning's probe
            let reply = DispatchQueue.main.sync { MainActor.assumeIsolated { handle(text) } }
            let bytes = Array((reply.isEmpty ? "" : reply + "\n").utf8)
            var sent = 0
            while sent < bytes.count {
                let n = bytes[sent...].withUnsafeBufferPointer { write(conn, $0.baseAddress, $0.count) }
                if n <= 0 { break }
                sent += n
            }
        }
        src.resume()
        listener = src
    }

    /// Send one command to the running daemon; its reply, or nil if it isn't running.
    static func send(_ text: String) -> String? {
        guard var addr = address() else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard ok == 0 else { return nil }
        let bytes = Array(text.utf8)
        guard write(fd, bytes, bytes.count) == bytes.count else { return nil }
        shutdown(fd, SHUT_WR)
        var tv = timeval(tv_sec: 5, tv_usec: 0)          // a stuck daemon mustn't hang the terminal
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var reply = Data(), buf = [UInt8](repeating: 0, count: 4096)
        while true {                                     // until the daemon closes
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            reply.append(buf, count: n)
        }
        return String(decoding: reply, as: UTF8.self)
    }
}

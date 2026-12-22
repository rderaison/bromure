import Foundation

/// Takes a listening socket's connections for as long as it is open. An
/// accept that fails (no descriptor left, a caller that hung up first) is
/// tried again after a pause: ending there left the socket in place with
/// nobody answering it until a restart.
enum AcceptLoop {
    static func run(_ listener: Int32, pause: TimeInterval = 0.1, failed: (String) -> Void,
                    accept: (Int32) -> Int32 = { Darwin.accept($0, nil, nil) }, _ take: (Int32) -> Void) {
        while true {
            let c = accept(listener)
            guard c >= 0 else {
                let e = errno
                if e == EINTR { continue }
                failed(String(cString: strerror(e)))
                if e == EBADF || e == EINVAL || e == ENOTSOCK { return }   // closed
                Thread.sleep(forTimeInterval: pause)
                continue
            }
            var one: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            take(c)
        }
    }
}

import Foundation
import Darwin

/// Single BSD UDP socket used for both sending (HELLO/PING/TOUCH/...) and
/// receiving (WELCOME/VIDEO/PONG), so the Zenfone can reply to our source
/// address. Receiving runs on a dedicated thread; the callback is invoked
/// on that thread.
final class UDPClient {
    /// (datagram bytes, source IPv4 string, source port)
    var onDatagram: (([UInt8], String, UInt16) -> Void)?

    private var fd: Int32 = -1
    private var recvThread: Thread?
    private let lock = NSLock()
    private(set) var isOpen = false
    /// Bumped on every open/close so a receive thread from a previous
    /// socket generation exits instead of competing for datagrams if
    /// the OS reuses the same fd number for the new socket.
    private var generation = 0
    /// Kernel receive buffer actually granted (read back after bind);
    /// iOS may cap the requested size. 0 until the socket is open.
    private var actualReceiveBufferBytesValue = 0

    var actualReceiveBufferBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return actualReceiveBufferBytesValue
    }

    @discardableResult
    func open() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if isOpen { return true }

        let socketFd = socket(AF_INET, SOCK_DGRAM, 0)
        guard socketFd >= 0 else { return false }

        var yes: Int32 = 1
        _ = setsockopt(socketFd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        // Keyframes arrive as a burst of ~1200-byte fragments; a large
        // receive buffer absorbs the burst while the receive thread is
        // reassembling. iOS may grant less than requested, so the
        // granted size is read back after bind and shown in the UI
        // instead of assuming the request took effect.
        var rcvBuf: Int32 = 8 * 1024 * 1024
        _ = setsockopt(socketFd, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))
        // Receive timeout so closeSocket() reliably ends the receive
        // thread: shutdown() on an unconnected UDP socket does not
        // guarantee waking a blocked recvfrom() on Darwin.
        var timeout = timeval(tv_sec: 0, tv_usec: 500_000)
        _ = setsockopt(socketFd, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                       socklen_t(MemoryLayout<timeval>.size))

        // Bind to an ephemeral port so replies come back to this socket.
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(0).bigEndian
        addr.sin_addr.s_addr = in_addr_t(0) // INADDR_ANY
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(socketFd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            _ = close(socketFd)
            return false
        }

        var granted: Int32 = 0
        var grantedLen = socklen_t(MemoryLayout<Int32>.size)
        if getsockopt(socketFd, SOL_SOCKET, SO_RCVBUF, &granted, &grantedLen) == 0 {
            actualReceiveBufferBytesValue = Int(granted)
        } else {
            actualReceiveBufferBytesValue = 0
        }

        fd = socketFd
        isOpen = true
        generation += 1
        let gen = generation
        let thread = Thread { [weak self] in self?.recvLoop(socketFd, generation: gen) }
        thread.name = "zid.udp.recv"
        thread.qualityOfService = .userInteractive
        recvThread = thread
        thread.start()
        return true
    }

    func closeSocket() {
        lock.lock()
        let socketFd = fd
        fd = -1
        isOpen = false
        generation += 1
        lock.unlock()
        if socketFd >= 0 {
            // Best effort wake-up; the SO_RCVTIMEO + generation check
            // in recvLoop is what guarantees the thread exits.
            _ = shutdown(socketFd, SHUT_RDWR)
            _ = close(socketFd)
        }
        recvThread = nil
    }

    private func isCurrent(generation gen: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isOpen && generation == gen
    }

    @discardableResult
    func send(_ bytes: [UInt8], to ip: String, port: UInt16) -> Bool {
        lock.lock()
        let socketFd = fd
        lock.unlock()
        guard socketFd >= 0, !bytes.isEmpty else { return false }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        // inet_pton, not inet_addr: inet_addr("255.255.255.255") returns
        // INADDR_NONE (0xFFFFFFFF), which would reject the broadcast
        // HELLO used for auto-discovery.
        let parsed = ip.withCString { cstr in
            withUnsafeMutablePointer(to: &addr.sin_addr) { inet_pton(AF_INET, cstr, $0) }
        }
        guard parsed == 1 else { return false }

        let sent = bytes.withUnsafeBufferPointer { buf -> Int in
            withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(socketFd, buf.baseAddress, bytes.count, 0, sa,
                           socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        return sent == bytes.count
    }

    private func recvLoop(_ socketFd: Int32, generation gen: Int) {
        var buffer = [UInt8](repeating: 0, count: 2048)

        // One recvfrom; returns bytes received or -1 with errno captured
        // immediately (the callback path may change errno).
        func receiveOnce(flags: Int32) -> (count: Int, error: Int32, src: sockaddr_in) {
            var src = sockaddr_in()
            var srcLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let received = buffer.withUnsafeMutableBufferPointer { buf -> Int in
                withUnsafeMutablePointer(to: &src) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        recvfrom(socketFd, buf.baseAddress, buf.count, flags, sa, &srcLen)
                    }
                }
            }
            return (received, received < 0 ? errno : 0, src)
        }

        func deliver(count: Int, src: sockaddr_in) {
            let datagram = Array(buffer[0..<count])
            var ipBuffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var srcAddr = src.sin_addr
            let ipString: String
            if inet_ntop(AF_INET, &srcAddr, &ipBuffer, socklen_t(INET_ADDRSTRLEN)) != nil {
                ipString = String(cString: ipBuffer)
            } else {
                ipString = ""
            }
            let srcPort = UInt16(bigEndian: src.sin_port)
            self.onDatagram?(datagram, ipString, srcPort)
        }

        while isCurrent(generation: gen) {
            let first = receiveOnce(flags: 0)
            if first.count < 0 {
                // EAGAIN/EWOULDBLOCK is the SO_RCVTIMEO tick: re-check
                // the generation and keep receiving. EINTR is transient.
                // Anything else (e.g. fd closed under us) ends the thread.
                if first.error == EINTR || first.error == EAGAIN || first.error == EWOULDBLOCK {
                    continue
                }
                break
            }
            if first.count > 0 {
                deliver(count: first.count, src: first.src)
            }
            // Drain the rest of the burst without blocking: a keyframe
            // is dozens to hundreds of fragments back to back, and
            // emptying the kernel buffer promptly is what keeps it from
            // overflowing (silently dropped fragments) while this
            // thread reassembles. Bounded so a flood cannot starve the
            // generation check forever.
            var drained = 0
            while drained < 255, isCurrent(generation: gen) {
                let next = receiveOnce(flags: MSG_DONTWAIT)
                if next.count < 0 {
                    break // EAGAIN: burst drained; anything else retries blocking
                }
                drained += 1
                if next.count > 0 {
                    deliver(count: next.count, src: next.src)
                }
            }
        }
    }
}

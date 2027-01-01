import Foundation
import Combine
import CoreVideo

enum ConnectionState: String {
    case disconnected = "未接続"
    case connecting = "接続中"
    case connected = "接続済み"
}

/// Owns the UDP socket, reassembler and decoder, and publishes statistics
/// for the overlay. Network callbacks arrive on the receive/decode threads;
/// published properties are only touched on the main queue.
final class SessionController: ObservableObject {
    @Published private(set) var state: ConnectionState = .disconnected
    @Published private(set) var serverIP: String = ""
    @Published private(set) var videoWidth: Int = 1600
    @Published private(set) var videoHeight: Int = 1200
    @Published private(set) var remoteFPS: Int = 0
    @Published private(set) var recvFPS: Double = 0
    @Published private(set) var recvKbps: Double = 0
    @Published private(set) var rttMs: Double = 0
    @Published private(set) var decodeMs: Double = 0
    @Published private(set) var droppedFrames: Int = 0
    @Published private(set) var statusMessage: String = ""

    let frameStore = VideoFrameStore()

    private let udp = UDPClient()
    private let reassembler = FrameReassembler()
    private let decoder = H264Decoder()
    /// Serialises reassembler access (receive thread + sweep timer).
    private let ingestQueue = DispatchQueue(label: "zid.ingest", qos: .userInteractive)

    private var manualIP: String = ""
    private var code: String = ""
    private var learnedServerIP: String = ""
    private let stateLock = NSLock()

    private var pingSeq: UInt32 = 0
    private var touchSeq: UInt32 = 0
    private var lastKeyframeRequestMs: UInt64 = 0
    private var lastVideoMs: UInt64 = 0
    private var lastPongMs: UInt64 = 0
    private var connectStartedMs: UInt64 = 0

    // Counters sampled once per second on the main queue.
    private let counterLock = NSLock()
    private var framesThisWindow = 0
    private var bytesThisWindow = 0
    private var droppedTotal = 0
    private var latestDecodeMs: Double = 0
    private var latestRttMs: Double = 0

    private var helloTimer: Timer?
    private var pingTimer: Timer?
    private var statsTimer: Timer?
    private var sweepTimer: Timer?

    init() {
        udp.onDatagram = { [weak self] bytes, srcIP, _ in
            self?.handleDatagram(bytes, srcIP: srcIP)
        }
        reassembler.onFrame = { [weak self] frame in
            guard let self else { return }
            self.counterLock.lock()
            self.framesThisWindow += 1
            self.counterLock.unlock()
            self.stateLock.lock()
            self.lastVideoMs = ZID.nowMs()
            self.stateLock.unlock()
            self.decoder.submit(frame)
        }
        reassembler.onDropped = { [weak self] count in
            self?.addDropped(count)
            self?.requestKeyframeThrottled()
        }
        decoder.onPixelBuffer = { [weak self] buffer, width, height in
            guard let self else { return }
            self.frameStore.store(buffer)
            DispatchQueue.main.async {
                if self.videoWidth != width { self.videoWidth = width }
                if self.videoHeight != height { self.videoHeight = height }
                if self.state != .connected { self.state = .connected }
            }
        }
        decoder.onDecodeMs = { [weak self] ms in
            guard let self else { return }
            self.counterLock.lock()
            // Light smoothing so the overlay is readable.
            self.latestDecodeMs = self.latestDecodeMs == 0 ? ms : self.latestDecodeMs * 0.8 + ms * 0.2
            self.counterLock.unlock()
        }
        decoder.onNeedsKeyframe = { [weak self] in
            self?.requestKeyframeThrottled()
        }
        decoder.onDroppedFrame = { [weak self] in
            self?.addDropped(1)
        }
    }

    // MARK: - Connect / disconnect (main queue)

    func connect(manualIP: String, code: String) {
        disconnect(sendBye: false)
        // manualIP/learnedServerIP/lastVideoMs are read from the
        // receive/ingest threads under stateLock; write them under
        // the same lock here.
        stateLock.lock()
        self.manualIP = manualIP.trimmingCharacters(in: .whitespaces)
        self.code = code.trimmingCharacters(in: .whitespaces)
        learnedServerIP = ""
        lastVideoMs = 0
        lastPongMs = 0
        stateLock.unlock()
        serverIP = ""
        droppedFrames = 0
        counterLock.lock()
        droppedTotal = 0
        framesThisWindow = 0
        bytesThisWindow = 0
        latestRttMs = 0
        latestDecodeMs = 0
        counterLock.unlock()
        ingestQueue.async { [weak self] in self?.reassembler.reset() }
        decoder.reset()
        frameStore.clear()

        guard udp.open() else {
            state = .disconnected
            statusMessage = "UDPソケットを開けませんでした"
            return
        }
        state = .connecting
        statusMessage = "HELLO送信中（手入力IP + ブロードキャスト）"
        connectStartedMs = ZID.nowMs()
        stateLock.lock()
        lastVideoMs = 0
        lastPongMs = connectStartedMs
        stateLock.unlock()
        sendHello()

        helloTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            guard let self, self.state != .connected else { return }
            self.sendHello()
        }
        pingTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.sendPing()
            self?.sampleStats()
            self?.checkVideoTimeout()
        }
        statsTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.sendStats()
        }
        sweepTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.ingestQueue.async { [weak self] in
                guard let self else { return }
                if self.reassembler.sweepStale(nowMs: ZID.nowMs()) {
                    self.requestKeyframeThrottled()
                }
            }
        }
        for timer in [helloTimer, pingTimer, statsTimer, sweepTimer] {
            if let timer { RunLoop.main.add(timer, forMode: .common) }
        }
    }

    func disconnect(sendBye: Bool = true) {
        if sendBye, state != .disconnected {
            sendPacket(ZID.makePacket(type: .bye))
        }
        helloTimer?.invalidate(); helloTimer = nil
        pingTimer?.invalidate(); pingTimer = nil
        statsTimer?.invalidate(); statsTimer = nil
        sweepTimer?.invalidate(); sweepTimer = nil
        udp.closeSocket()
        decoder.reset()
        frameStore.clear()
        ingestQueue.async { [weak self] in self?.reassembler.reset() }
        if state != .disconnected {
            state = .disconnected
            statusMessage = ""
        }
    }

    // MARK: - Sending

    private func destinationIP() -> String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        if !learnedServerIP.isEmpty { return learnedServerIP }
        if !manualIP.isEmpty { return manualIP }
        return nil
    }

    private func sendPacket(_ packet: [UInt8]) {
        guard let ip = destinationIP() else { return }
        udp.send(packet, to: ip, port: ZID.port)
    }

    private func sendHello() {
        let packet = ZID.makePacket(type: .hello, payload: ZID.helloPayload(code: code))
        if !manualIP.isEmpty {
            udp.send(packet, to: manualIP, port: ZID.port)
        }
        // Auto-discovery: broadcast on the local network (AP direct link).
        udp.send(packet, to: "255.255.255.255", port: ZID.port)
    }

    private func sendPing() {
        guard destinationIP() != nil else { return }
        pingSeq &+= 1
        let packet = ZID.makePacket(
            type: .ping,
            payload: ZID.pingPayload(seq: pingSeq, clientMs: ZID.nowMs()))
        sendPacket(packet)
    }

    private func sendStats() {
        guard state == .connected else { return }
        let text = String(
            format: "fps=%.1f;kbps=%.0f;rttMs=%.1f;decodeMs=%.2f;dropped=%d",
            recvFPS, recvKbps, rttMs, decodeMs, droppedFrames)
        sendPacket(ZID.makePacket(type: .stats, payload: Array(text.utf8)))
    }

    func requestKeyframe() {
        stateLock.lock()
        lastKeyframeRequestMs = ZID.nowMs()
        stateLock.unlock()
        sendPacket(ZID.makePacket(type: .keyframeReq))
    }

    private func requestKeyframeThrottled() {
        let now = ZID.nowMs()
        stateLock.lock()
        let elapsed = now &- lastKeyframeRequestMs
        if elapsed >= 500 { lastKeyframeRequestMs = now }
        stateLock.unlock()
        guard elapsed >= 500 else { return }
        sendPacket(ZID.makePacket(type: .keyframeReq))
    }

    func sendTouch(_ event: TouchEvent) {
        guard state == .connected || state == .connecting else { return }
        touchSeq &+= 1
        let payload = ZID.touchPayload(
            action: event.action,
            pointerType: event.pointerType,
            buttons: event.buttons,
            xNorm: event.xNorm,
            yNorm: event.yNorm,
            seq: touchSeq,
            clientMs: ZID.nowMs())
        sendPacket(ZID.makePacket(type: .touch, payload: payload))
    }

    // MARK: - Receiving (UDP receive thread)

    private func handleDatagram(_ bytes: [UInt8], srcIP: String) {
        guard let (header, payload) = ZID.parse(bytes) else { return }

        counterLock.lock()
        bytesThisWindow += bytes.count
        counterLock.unlock()

        switch header.type {
        case .welcome:
            learnServer(ip: srcIP)
            let kv = ZID.parseKeyValues(payload)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let w = kv["w"], let value = Int(w) { self.videoWidth = value }
                if let h = kv["h"], let value = Int(h) { self.videoHeight = value }
                if let fps = kv["fps"], let value = Int(fps) { self.remoteFPS = value }
                self.state = .connected
                self.statusMessage = ""
                self.requestKeyframe()
            }
        case .video:
            learnServer(ip: srcIP)
            ingestQueue.async { [weak self] in
                self?.reassembler.ingest(header: header, payload: payload)
            }
        case .pong:
            if let pong = ZID.parsePong(payload) {
                let now = ZID.nowMs()
                stateLock.lock()
                lastPongMs = now
                stateLock.unlock()
                let rtt = Double(now &- pong.clientMs)
                // Ignore absurd values (stale/spoofed PONG): the
                // unsigned subtraction would otherwise poison the EMA.
                if rtt < 10_000 {
                    counterLock.lock()
                    latestRttMs = latestRttMs == 0 ? rtt : latestRttMs * 0.7 + rtt * 0.3
                    counterLock.unlock()
                }
            }
        case .hello, .ping, .touch, .keyframeReq, .stats, .bye:
            break
        }
    }

    private func learnServer(ip: String) {
        guard !ip.isEmpty else { return }
        stateLock.lock()
        let changed = learnedServerIP != ip
        learnedServerIP = ip
        stateLock.unlock()
        if changed {
            DispatchQueue.main.async { [weak self] in
                self?.serverIP = ip
            }
        }
    }

    private func addDropped(_ count: Int) {
        counterLock.lock()
        droppedTotal += count
        counterLock.unlock()
    }

    // MARK: - Periodic checks (main queue, 1 s)

    private func sampleStats() {
        counterLock.lock()
        let frames = framesThisWindow
        let bytes = bytesThisWindow
        framesThisWindow = 0
        bytesThisWindow = 0
        let dropped = droppedTotal
        let decode = latestDecodeMs
        let rtt = latestRttMs
        counterLock.unlock()

        recvFPS = Double(frames)
        recvKbps = Double(bytes) * 8.0 / 1000.0
        droppedFrames = dropped
        decodeMs = decode
        rttMs = rtt
    }

    private func checkVideoTimeout() {
        guard state == .connected || state == .connecting else { return }
        stateLock.lock()
        let last = lastVideoMs
        let lastPong = lastPongMs
        stateLock.unlock()
        let now = ZID.nowMs()
        // No PONG for 5 s while "connected": the server has likely
        // dropped us (30 s peer timeout, restart, takeover) and now
        // discards our PING/KEYFRAME_REQ as unauthenticated. Resend
        // HELLO (1 Hz here) to re-authenticate; a duplicate HELLO
        // from the same source is harmless per the spec. A static
        // screen still answers PING, so this does not fire then.
        if state == .connected, lastPong != 0, now &- lastPong > 5000 {
            statusMessage = "応答がありません（HELLO再送中）"
            sendHello()
            return
        }
        if last == 0 {
            // No video yet: keep asking for a keyframe once we know the peer.
            if destinationIP() != nil, now &- connectStartedMs > 1000 {
                requestKeyframeThrottled()
            }
        } else if now &- last > 1000 {
            // 1 s without video: request a keyframe (throttled).
            requestKeyframeThrottled()
            if state == .connected, now &- last > 5000 {
                statusMessage = "映像が止まっています（キーフレーム要求中）"
            }
        } else if !statusMessage.isEmpty, state == .connected {
            statusMessage = ""
        }
    }
}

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
    /// Drop breakdown: incomplete frames declared lost by the
    /// reassembler vs completed frames the decoder could not use.
    @Published private(set) var droppedReassembler: Int = 0
    @Published private(set) var droppedDecoder: Int = 0
    @Published private(set) var completedFrames: Int = 0
    /// dropped / (completed + dropped), percent.
    @Published private(set) var dropRatePercent: Double = 0
    @Published private(set) var keyframeRequests: Int = 0
    /// Kernel UDP receive buffer actually granted, KiB (0 = unknown).
    @Published private(set) var recvBufferKB: Int = 0
    /// Touch capture/send state for drag verification: last action with
    /// send result and age, last normalised coordinate, and counts.
    /// "cancel" means iPadOS took the touch away (system gesture).
    @Published private(set) var touchLastAction: String = "-"
    @Published private(set) var touchLastCoord: String = "-"
    @Published private(set) var touchDownCount: Int = 0
    @Published private(set) var touchMoveCount: Int = 0
    @Published private(set) var touchUpCount: Int = 0
    @Published private(set) var touchCancelCount: Int = 0
    @Published private(set) var decoderError: String = ""
    @Published private(set) var statusMessage: String = ""

    let frameStore = VideoFrameStore()

    private let udp = UDPClient()
    private let reassembler = FrameReassembler()
    private let decoder = H264Decoder()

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
    private var completedTotal = 0
    private var droppedReassemblerTotal = 0
    private var droppedDecoderTotal = 0
    private var latestDecodeMs: Double = 0
    private var latestRttMs: Double = 0

    // Touch bookkeeping (main queue only: TouchCaptureView callbacks).
    private var touchDownTotal = 0
    private var touchMoveTotal = 0
    private var touchUpTotal = 0
    private var touchCancelTotal = 0
    private var lastTouchLabel = "-"
    private var lastTouchCoordText = "-"
    private var lastTouchSentOK = false
    private var lastTouchMs: UInt64 = 0
    private var lastTouchPublishMs: UInt64 = 0
    private var keyframeRequestTotal = 0

    private var helloTimer: Timer?
    private var pingTimer: Timer?
    private var statsTimer: Timer?
    /// 10 ms sweep on its own queue: expires the reassembler's reorder
    /// grace promptly without depending on the main run loop (busy
    /// during touch drags). The reassembler lock serialises it against
    /// ingest on the UDP receive thread.
    private var sweepTimer: DispatchSourceTimer?
    private let sweepQueue = DispatchQueue(label: "zid.sweep", qos: .userInteractive)

    init() {
        udp.onDatagram = { [weak self] bytes, srcIP, _ in
            self?.handleDatagram(bytes, srcIP: srcIP)
        }
        reassembler.onFrame = { [weak self] frame in
            guard let self else { return }
            self.counterLock.lock()
            self.framesThisWindow += 1
            self.completedTotal += 1
            self.counterLock.unlock()
            self.stateLock.lock()
            self.lastVideoMs = ZID.nowMs()
            if frame.isKeyframe {
                // Recovery arrived: the next loss may request a
                // keyframe immediately instead of waiting out the
                // throttle interval.
                self.lastKeyframeRequestMs = 0
            }
            self.stateLock.unlock()
            self.decoder.submit(frame)
        }
        reassembler.onDropped = { [weak self] count in
            self?.addDroppedReassembler(count)
        }
        reassembler.onChainBroken = { [weak self] in
            guard let self else { return }
            // Order matters: this fires before the held newer frames
            // are delivered (see FrameReassembler), so the decoder is
            // in wait-for-keyframe state before they are submitted.
            self.decoder.markWaitingForKeyframe()
            self.requestKeyframeThrottled()
        }
        decoder.onPixelBuffer = { [weak self] buffer, width, height in
            guard let self else { return }
            self.frameStore.store(buffer)
            DispatchQueue.main.async {
                if self.videoWidth != width { self.videoWidth = width }
                if self.videoHeight != height { self.videoHeight = height }
                if self.state != .connected { self.state = .connected }
                if !self.decoderError.isEmpty { self.decoderError = "" }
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
            self?.addDroppedDecoder(1)
        }
        decoder.onError = { [weak self] message in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.decoderError != message { self.decoderError = message }
            }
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
        lastKeyframeRequestMs = 0
        stateLock.unlock()
        serverIP = ""
        droppedFrames = 0
        droppedReassembler = 0
        droppedDecoder = 0
        completedFrames = 0
        dropRatePercent = 0
        keyframeRequests = 0
        keyframeRequestTotal = 0
        decoderError = ""
        touchDownTotal = 0
        touchMoveTotal = 0
        touchUpTotal = 0
        touchCancelTotal = 0
        lastTouchLabel = "-"
        lastTouchCoordText = "-"
        lastTouchMs = 0
        publishTouchStats()
        counterLock.lock()
        completedTotal = 0
        droppedReassemblerTotal = 0
        droppedDecoderTotal = 0
        framesThisWindow = 0
        bytesThisWindow = 0
        latestRttMs = 0
        latestDecodeMs = 0
        counterLock.unlock()
        reassembler.reset()
        decoder.reset()
        frameStore.clear()

        guard udp.open() else {
            state = .disconnected
            statusMessage = "UDPソケットを開けませんでした"
            return
        }
        recvBufferKB = udp.actualReceiveBufferBytes / 1024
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
        let sweep = DispatchSource.makeTimerSource(queue: sweepQueue)
        sweep.schedule(deadline: .now() + 0.01, repeating: 0.01, leeway: .milliseconds(2))
        sweep.setEventHandler { [weak self] in
            self?.reassembler.sweepStale(nowMs: ZID.nowMs())
        }
        sweep.resume()
        sweepTimer = sweep
        for timer in [helloTimer, pingTimer, statsTimer] {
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
        sweepTimer?.cancel(); sweepTimer = nil
        udp.closeSocket()
        decoder.reset()
        frameStore.clear()
        reassembler.reset()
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

    @discardableResult
    private func sendPacket(_ packet: [UInt8]) -> Bool {
        guard let ip = destinationIP() else { return false }
        return udp.send(packet, to: ip, port: ZID.port)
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
        noteKeyframeRequestSent()
        sendPacket(ZID.makePacket(type: .keyframeReq))
    }

    /// Loss-driven keyframe requests: the first one after a keyframe
    /// was received goes out immediately (the throttle timestamp is
    /// reset on keyframe arrival); while waiting, re-request at most
    /// every 250 ms in case the request or the keyframe itself was
    /// lost. The old fixed 500 ms throttle cost ~12 frames at 24 fps
    /// per loss event before recovery could even start.
    private func requestKeyframeThrottled() {
        let now = ZID.nowMs()
        stateLock.lock()
        let elapsed = now &- lastKeyframeRequestMs
        if elapsed >= 250 { lastKeyframeRequestMs = now }
        stateLock.unlock()
        guard elapsed >= 250 else { return }
        noteKeyframeRequestSent()
        sendPacket(ZID.makePacket(type: .keyframeReq))
    }

    private func noteKeyframeRequestSent() {
        // Called from main (manual/timeout) and receive/sweep/decode
        // threads (loss-driven); publish via the main queue.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.keyframeRequestTotal += 1
            self.keyframeRequests = self.keyframeRequestTotal
        }
    }

    func sendTouch(_ event: TouchEvent) {
        // Capture bookkeeping first: even when not connected, the
        // overlay should show that the touch reached this app (and
        // whether it was actually sent), which is exactly what window
        // drag verification needs to distinguish.
        switch event.action {
        case .down: touchDownTotal += 1
        case .move: touchMoveTotal += 1
        case .up: touchUpTotal += 1
        case .cancel: touchCancelTotal += 1
        case .hover: break
        }
        lastTouchLabel = Self.touchLabel(event.action)
        lastTouchMs = ZID.nowMs()
        // Plain storage only; published in publishTouchStats() so a
        // drag does not re-render SwiftUI at touch rate.
        lastTouchCoordText = String(format: "(%.3f, %.3f)", event.xNorm, event.yNorm)

        var sent = false
        if state == .connected || state == .connecting {
            touchSeq &+= 1
            let payload = ZID.touchPayload(
                action: event.action,
                pointerType: event.pointerType,
                buttons: event.buttons,
                xNorm: event.xNorm,
                yNorm: event.yNorm,
                seq: touchSeq,
                clientMs: ZID.nowMs())
            sent = sendPacket(ZID.makePacket(type: .touch, payload: payload))
        }
        lastTouchSentOK = sent

        // Publish immediately for down/up/cancel; throttle move/hover
        // so a drag does not re-render SwiftUI at touch rate. The 1 s
        // stats sample also refreshes everything (including age).
        let now = ZID.nowMs()
        if event.action == .move || event.action == .hover {
            guard now &- lastTouchPublishMs >= 100 else { return }
        }
        lastTouchPublishMs = now
        publishTouchStats()
    }

    private static func touchLabel(_ action: ZID.TouchAction) -> String {
        switch action {
        case .down: return "down"
        case .move: return "move"
        case .up: return "up"
        case .cancel: return "cancel"
        case .hover: return "hover"
        }
    }

    /// Main queue only.
    private func publishTouchStats() {
        touchDownCount = touchDownTotal
        touchMoveCount = touchMoveTotal
        touchUpCount = touchUpTotal
        touchCancelCount = touchCancelTotal
        if lastTouchMs == 0 {
            touchLastAction = "-"
            touchLastCoord = "-"
            return
        }
        touchLastCoord = lastTouchCoordText
        let ageSec = Double(ZID.nowMs() &- lastTouchMs) / 1000.0
        let sentText = lastTouchSentOK ? "送信OK" : "未送信"
        if ageSec >= 1.0 {
            touchLastAction = String(
                format: "%@ %@ %.0f秒前", lastTouchLabel, sentText, ageSec)
        } else {
            touchLastAction = "\(lastTouchLabel) \(sentText)"
        }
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
                // A (re-)WELCOME may mean the sender restarted and its
                // frameIds went back to small values; without a reset
                // the reassembler watermark would ignore the new
                // stream as "already delivered". The keyframe request
                // below re-syncs the decoder.
                self.reassembler.reset()
                self.decoder.reset()
                if let w = kv["w"], let value = Int(w) { self.videoWidth = value }
                if let h = kv["h"], let value = Int(h) { self.videoHeight = value }
                if let fps = kv["fps"], let value = Int(fps) { self.remoteFPS = value }
                self.state = .connected
                self.statusMessage = ""
                self.requestKeyframe()
            }
        case .video:
            learnServer(ip: srcIP)
            // Ingest synchronously on the receive thread: the
            // reassembler is internally locked, and this removes a
            // queue hop plus its unbounded backlog (which turned into
            // latency and, once the kernel buffer filled, silent
            // fragment loss). Decode submission is non-blocking.
            reassembler.ingest(header: header, payload: payload)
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

    private func addDroppedReassembler(_ count: Int) {
        counterLock.lock()
        droppedReassemblerTotal += count
        counterLock.unlock()
    }

    private func addDroppedDecoder(_ count: Int) {
        counterLock.lock()
        droppedDecoderTotal += count
        counterLock.unlock()
    }

    // MARK: - Periodic checks (main queue, 1 s)

    private func sampleStats() {
        counterLock.lock()
        let frames = framesThisWindow
        let bytes = bytesThisWindow
        framesThisWindow = 0
        bytesThisWindow = 0
        let completed = completedTotal
        let droppedReassemblerCount = droppedReassemblerTotal
        let droppedDecoderCount = droppedDecoderTotal
        let decode = latestDecodeMs
        let rtt = latestRttMs
        counterLock.unlock()

        recvFPS = Double(frames)
        recvKbps = Double(bytes) * 8.0 / 1000.0
        completedFrames = completed
        droppedReassembler = droppedReassemblerCount
        droppedDecoder = droppedDecoderCount
        droppedFrames = droppedReassemblerCount + droppedDecoderCount
        let denominator = completed + droppedFrames
        dropRatePercent = denominator > 0
            ? Double(droppedFrames) * 100.0 / Double(denominator) : 0
        decodeMs = decode
        rttMs = rtt
        publishTouchStats()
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

import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox

/// Annex-B H.264 -> VTDecompressionSession (NV12 output).
/// Decoding is synchronous on a serial queue: no frame reordering, no
/// asynchronous queueing delay. Frames are dropped (and a keyframe is
/// requested by the owner via `onNeedsKeyframe`) whenever the reference
/// chain is broken.
final class H264Decoder {
    /// Called on the decode queue with each decoded pixel buffer.
    var onPixelBuffer: ((CVPixelBuffer, Int, Int) -> Void)?
    /// Called with the decode duration in milliseconds.
    var onDecodeMs: ((Double) -> Void)?
    /// Called when a frame had to be dropped because we are waiting for
    /// (or lost) a keyframe / parameter sets.
    var onNeedsKeyframe: (() -> Void)?
    /// Called when a submitted frame is dropped (queue backlog, or
    /// undecodable while waiting for a keyframe after playback started).
    var onDroppedFrame: (() -> Void)?
    /// Called with a human-readable message when decoder/session
    /// creation fails, so the UI can show it instead of a black screen.
    var onError: ((String) -> Void)?

    private let queue = DispatchQueue(label: "zid.decode", qos: .userInteractive)
    private var session: VTDecompressionSession?
    private var formatDescription: CMVideoFormatDescription?
    private var sps: Data?
    private var pps: Data?
    private var waitingForKeyframe = true
    /// Drops before the first decoded frame are connect-time sync, not
    /// playback loss, so they are not counted as dropped frames.
    private var hasDecodedOnce = false
    private var ptsCounter: Int64 = 0
    /// Set by the output callback (decode queue, synchronous decode)
    /// and checked by decode() right after DecodeFrame returns.
    private var callbackFailed = false

    private let depthLock = NSLock()
    private var queueDepth = 0
    /// If more than this many frames are waiting, drop new P-frames rather
    /// than building up latency. Decode takes ~3 ms against a ~41 ms
    /// frame interval at 24 fps, so a backlog is a burst (e.g. the
    /// reassembler releasing held frames after reordering), not
    /// sustained overload: 6 absorbs the burst, and dropping a P-frame
    /// would break the reference chain and cost a whole keyframe cycle.
    private let maxQueueDepth = 6

    func reset() {
        queue.async { [weak self] in
            guard let self else { return }
            self.teardownSession()
            self.sps = nil
            self.pps = nil
            self.waitingForKeyframe = true
            self.hasDecodedOnce = false
        }
    }

    /// The reassembler declared a frame lost, so the reference chain is
    /// broken even if VideoToolbox has not errored yet. Enqueued on the
    /// decode queue; the owner calls this before submitting the held
    /// newer frames, and the serial queue preserves that order, so
    /// those P-frames are dropped cleanly instead of decoding against a
    /// missing reference (artifacts / error) — an IDR among them still
    /// gets through via the hasIDR check in decode().
    func markWaitingForKeyframe() {
        queue.async { [weak self] in
            self?.waitingForKeyframe = true
        }
    }

    func submit(_ frame: CompletedFrame) {
        depthLock.lock()
        queueDepth += 1
        let depth = queueDepth
        depthLock.unlock()

        if depth > maxQueueDepth, !frame.isKeyframe {
            depthLock.lock()
            queueDepth -= 1
            depthLock.unlock()
            onDroppedFrame?()
            // Dropping a P-frame breaks the reference chain.
            queue.async { [weak self] in self?.waitingForKeyframe = true }
            onNeedsKeyframe?()
            return
        }

        queue.async { [weak self] in
            guard let self else { return }
            defer {
                self.depthLock.lock()
                self.queueDepth -= 1
                self.depthLock.unlock()
            }
            self.decode(frame)
        }
    }

    // MARK: - Annex-B parsing

    /// Splits Annex-B data into NAL units (start codes removed).
    private func splitNALUnits(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        var starts: [(nalStart: Int, codeStart: Int)] = []
        var i = 0
        while i + 3 <= bytes.count {
            if bytes[i] == 0, bytes[i + 1] == 0 {
                if bytes[i + 2] == 1 {
                    starts.append((nalStart: i + 3, codeStart: i))
                    i += 3
                    continue
                }
                if i + 4 <= bytes.count, bytes[i + 2] == 0, bytes[i + 3] == 1 {
                    starts.append((nalStart: i + 4, codeStart: i))
                    i += 4
                    continue
                }
            }
            i += 1
        }
        var units: [Data] = []
        for (index, start) in starts.enumerated() {
            let end = index + 1 < starts.count ? starts[index + 1].codeStart : bytes.count
            if end > start.nalStart {
                units.append(Data(bytes[start.nalStart..<end]))
            }
        }
        return units
    }

    // MARK: - Decoding (decode queue only)

    private func decode(_ frame: CompletedFrame) {
        let units = splitNALUnits(frame.annexB)
        var newSPS: Data?
        var newPPS: Data?
        var sliceUnits: [Data] = []
        var hasIDR = false

        for unit in units {
            guard let first = unit.first else { continue }
            switch first & 0x1F {
            case 7: newSPS = unit
            case 8: newPPS = unit
            case 5: hasIDR = true; sliceUnits.append(unit)
            case 9: break // AUD: drop
            case 6: break // SEI: drop (not needed for display)
            default: sliceUnits.append(unit)
            }
        }

        let paramsChanged = (newSPS != nil && newSPS != sps) || (newPPS != nil && newPPS != pps)
        if let newSPS { sps = newSPS }
        if let newPPS { pps = newPPS }

        if paramsChanged || session == nil {
            guard let sps, let pps else {
                waitingForKeyframe = true
                if hasDecodedOnce { onDroppedFrame?() }
                onNeedsKeyframe?()
                return
            }
            if !createSession(sps: sps, pps: pps, width: frame.width, height: frame.height) {
                waitingForKeyframe = true
                if hasDecodedOnce { onDroppedFrame?() }
                onError?("デコーダ初期化失敗（VTDecompressionSessionを作成できません）")
                onNeedsKeyframe?()
                return
            }
            // A fresh session needs an IDR before it can produce output.
            waitingForKeyframe = true
        }

        // A parameter-sets-only "keyframe" must not clear the wait:
        // the next P-frame would decode against a broken reference.
        guard !sliceUnits.isEmpty else {
            if waitingForKeyframe { onNeedsKeyframe?() }
            return
        }
        if waitingForKeyframe {
            guard hasIDR || frame.isKeyframe else {
                // Completed but undecodable: count it (after playback
                // started) so the drop rate reflects what the user
                // actually lost while waiting for the keyframe.
                if hasDecodedOnce { onDroppedFrame?() }
                onNeedsKeyframe?()
                return
            }
            waitingForKeyframe = false
        }

        guard let session, let formatDescription else { return }

        // Convert Annex-B slices to AVCC (4-byte big-endian length prefix).
        var avcc = Data()
        for unit in sliceUnits {
            var length = UInt32(unit.count).bigEndian
            withUnsafeBytes(of: &length) { avcc.append(contentsOf: $0) }
            avcc.append(unit)
        }

        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: nil,
            memoryBlock: nil,
            blockLength: avcc.count,
            blockAllocator: nil,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: avcc.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard blockStatus == kCMBlockBufferNoErr, let blockBuffer else { return }
        let replaceStatus = avcc.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: avcc.count
            )
        }
        guard replaceStatus == kCMBlockBufferNoErr else { return }

        ptsCounter += 1
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 60),
            presentationTimeStamp: CMTime(value: ptsCounter, timescale: 60),
            decodeTimeStamp: .invalid
        )
        var sampleSize = avcc.count
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: nil,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else { return }

        let startNs = DispatchTime.now().uptimeNanoseconds
        callbackFailed = false
        // No async flag: decode synchronously, callback fires before return.
        let decodeStatus = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [],
            frameRefcon: nil,
            infoFlagsOut: nil
        )
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
        onDecodeMs?(elapsedMs)

        if decodeStatus != noErr || callbackFailed {
            waitingForKeyframe = true
            onNeedsKeyframe?()
        }
    }

    private func createSession(sps: Data, pps: Data, width: Int, height: Int) -> Bool {
        teardownSession()

        var formatDesc: CMVideoFormatDescription?
        let formatStatus: OSStatus = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw in
                guard let spsBase = spsRaw.baseAddress, let ppsBase = ppsRaw.baseAddress else {
                    return OSStatus(-1)
                }
                let pointers: [UnsafePointer<UInt8>] = [
                    spsBase.assumingMemoryBound(to: UInt8.self),
                    ppsBase.assumingMemoryBound(to: UInt8.self)
                ]
                let sizes = [sps.count, pps.count]
                return pointers.withUnsafeBufferPointer { pointerBuffer in
                    sizes.withUnsafeBufferPointer { sizeBuffer in
                        guard let pointerBase = pointerBuffer.baseAddress,
                              let sizeBase = sizeBuffer.baseAddress else {
                            return OSStatus(-1)
                        }
                        return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: nil,
                            parameterSetCount: 2,
                            parameterSetPointers: pointerBase,
                            parameterSetSizes: sizeBase,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &formatDesc
                        )
                    }
                }
            }
        }
        guard formatStatus == noErr, let formatDesc else { return false }
        formatDescription = formatDesc

        let dimensions = CMVideoFormatDescriptionGetDimensions(formatDesc)
        let outWidth = width > 0 ? width : Int(dimensions.width)
        let outHeight = height > 0 ? height : Int(dimensions.height)

        let imageBufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String:
                NSNumber(value: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferWidthKey as String: outWidth,
            kCVPixelBufferHeightKey as String: outHeight
        ]

        var record = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: zidDecoderCallback,
            decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque()
        )

        // The hardware-decoder specification key exists only on iOS 17+.
        // On iOS 16 pass no specification: VideoToolbox still selects the
        // hardware H.264 decoder by default on supported devices.
        var hardwareSpec: CFDictionary?
        if #available(iOS 17.0, *) {
            hardwareSpec = [
                kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder as String: true
            ] as CFDictionary
        }

        var newSession: VTDecompressionSession?
        var status = VTDecompressionSessionCreate(
            allocator: nil,
            formatDescription: formatDesc,
            decoderSpecification: hardwareSpec,
            imageBufferAttributes: imageBufferAttributes as CFDictionary,
            outputCallback: &record,
            decompressionSessionOut: &newSession
        )
        if status != noErr || newSession == nil {
            // Fall back to the default decoder selection.
            status = VTDecompressionSessionCreate(
                allocator: nil,
                formatDescription: formatDesc,
                decoderSpecification: nil,
                imageBufferAttributes: imageBufferAttributes as CFDictionary,
                outputCallback: &record,
                decompressionSessionOut: &newSession
            )
        }
        guard status == noErr, let newSession else { return false }

        // Real-time mode: favour low latency over throughput.
        _ = VTSessionSetProperty(newSession,
                                 key: kVTDecompressionPropertyKey_RealTime,
                                 value: kCFBooleanTrue)

        session = newSession
        return true
    }

    private func teardownSession() {
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        formatDescription = nil
    }

    fileprivate func handleDecoded(status: OSStatus, imageBuffer: CVImageBuffer?) {
        guard status == noErr, let imageBuffer else {
            if status != noErr {
                // Synchronous decode: this runs on the decode queue
                // inside DecodeFrame, and decode() checks the flag
                // immediately after it returns, before any queued
                // P-frame can run against the broken reference chain.
                callbackFailed = true
                onNeedsKeyframe?()
            }
            return
        }
        hasDecodedOnce = true
        let width = CVPixelBufferGetWidth(imageBuffer)
        let height = CVPixelBufferGetHeight(imageBuffer)
        onPixelBuffer?(imageBuffer, width, height)
    }
}

private func zidDecoderCallback(
    refCon: UnsafeMutableRawPointer?,
    sourceFrameRefCon: UnsafeMutableRawPointer?,
    status: OSStatus,
    infoFlags: VTDecodeInfoFlags,
    imageBuffer: CVImageBuffer?,
    presentationTimeStamp: CMTime,
    presentationDuration: CMTime
) {
    guard let refCon else { return }
    let decoder = Unmanaged<H264Decoder>.fromOpaque(refCon).takeUnretainedValue()
    decoder.handleDecoded(status: status, imageBuffer: imageBuffer)
}

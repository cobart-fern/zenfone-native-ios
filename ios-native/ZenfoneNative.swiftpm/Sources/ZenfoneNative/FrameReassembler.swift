import Foundation

struct CompletedFrame {
    var frameId: UInt32
    var isKeyframe: Bool
    var width: Int
    var height: Int
    var sendElapsedMs: UInt64
    /// Annex-B H.264 access unit (fragments concatenated in order).
    var annexB: Data
}

/// Reassembles VIDEO fragments per frameId. Latest-frame priority: once a
/// newer frameId appears, older incomplete frames are dropped immediately,
/// and incomplete frames older than `staleMs` are dropped on sweep.
/// All methods must be called from one queue (the UDP receive thread plus
/// a periodic sweep dispatched onto the same serial queue by the owner).
final class FrameReassembler {
    var onFrame: ((CompletedFrame) -> Void)?
    /// Called with the number of frames dropped (incomplete / superseded).
    var onDropped: ((Int) -> Void)?

    private struct Assembly {
        var fragCount: Int
        var fragments: [Data?]
        var receivedCount: Int
        var isKeyframe: Bool
        var width: Int
        var height: Int
        var sendElapsedMs: UInt64
        var firstSeenMs: UInt64
    }

    private var assemblies: [UInt32: Assembly] = [:]
    private var newestFrameId: UInt32?
    private let staleMs: UInt64 = 250

    /// Signed distance handling u32 wraparound: positive if a is newer than b.
    private func isNewer(_ a: UInt32, than b: UInt32) -> Bool {
        Int32(bitPattern: a &- b) > 0
    }

    func reset() {
        assemblies.removeAll()
        newestFrameId = nil
    }

    func ingest(header: ZID.Header, payload: [UInt8]) {
        let fragCount = Int(header.fragCount)
        let fragIdx = Int(header.fragIdx)
        guard fragCount > 0, fragCount <= 512, fragIdx < fragCount else { return }

        if let newest = newestFrameId {
            if isNewer(header.frameId, than: newest) {
                // A newer frame started: drop every older incomplete frame.
                let staleIds = assemblies.keys.filter { isNewer(header.frameId, than: $0) }
                if !staleIds.isEmpty {
                    for id in staleIds { assemblies.removeValue(forKey: id) }
                    onDropped?(staleIds.count)
                }
                newestFrameId = header.frameId
            } else if isNewer(newest, than: header.frameId) {
                // Fragment of an already superseded frame: ignore.
                return
            }
        } else {
            newestFrameId = header.frameId
        }

        var assembly = assemblies[header.frameId] ?? Assembly(
            fragCount: fragCount,
            fragments: [Data?](repeating: nil, count: fragCount),
            receivedCount: 0,
            isKeyframe: header.isKeyframe,
            width: Int(header.width),
            height: Int(header.height),
            sendElapsedMs: header.sendElapsedMs,
            firstSeenMs: ZID.nowMs()
        )
        guard assembly.fragCount == fragCount else { return }
        if assembly.fragments[fragIdx] == nil {
            assembly.fragments[fragIdx] = Data(payload)
            assembly.receivedCount += 1
        }
        // Keep metadata from the freshest fragment header.
        assembly.isKeyframe = assembly.isKeyframe || header.isKeyframe
        if header.width > 0 { assembly.width = Int(header.width) }
        if header.height > 0 { assembly.height = Int(header.height) }

        if assembly.receivedCount == assembly.fragCount {
            assemblies.removeValue(forKey: header.frameId)
            var annexB = Data()
            annexB.reserveCapacity(assembly.fragments.reduce(0) { $0 + ($1?.count ?? 0) })
            for fragment in assembly.fragments {
                if let fragment { annexB.append(fragment) }
            }
            onFrame?(CompletedFrame(
                frameId: header.frameId,
                isKeyframe: assembly.isKeyframe,
                width: assembly.width,
                height: assembly.height,
                sendElapsedMs: assembly.sendElapsedMs,
                annexB: annexB
            ))
        } else {
            assemblies[header.frameId] = assembly
        }
    }

    /// Drops incomplete frames that have been waiting too long.
    /// Returns true if anything was dropped (caller may request a keyframe).
    @discardableResult
    func sweepStale(nowMs: UInt64) -> Bool {
        let staleIds = assemblies.filter { nowMs &- $0.value.firstSeenMs > staleMs }.map { $0.key }
        guard !staleIds.isEmpty else { return false }
        for id in staleIds { assemblies.removeValue(forKey: id) }
        onDropped?(staleIds.count)
        return true
    }
}

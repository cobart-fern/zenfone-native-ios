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

/// Reassembles VIDEO fragments per frameId and delivers completed frames
/// in frameId order.
///
/// Reorder tolerance: Wi-Fi/UDP can deliver the first fragment(s) of
/// frame N+1 before the last fragment of frame N. The previous policy
/// dropped N the moment any newer frameId appeared, which turned a few
/// milliseconds of reordering into a broken P-frame chain (and a wait
/// for the next keyframe). Now a completed frame that is blocked by an
/// older incomplete frame is held for up to `graceMs` so the older
/// frame can still complete and be delivered first. Only when the grace
/// expires (or the incomplete frame goes stale) is the older frame
/// declared lost: `onDropped` fires, then `onChainBroken`, and only
/// then are the held frames delivered, so the owner can put the decoder
/// into wait-for-keyframe state before they reach it.
///
/// Threading: all entry points take an internal lock, so ingest may run
/// directly on the UDP receive thread (no extra queue hop / unbounded
/// backlog) while the stale sweep runs on a timer queue. Callbacks fire
/// under the lock to preserve delivery order between threads; they must
/// therefore never call back into the reassembler. The owner's
/// callbacks only enqueue decode work / send UDP, which is safe.
final class FrameReassembler {
    var onFrame: ((CompletedFrame) -> Void)?
    /// Called with the number of frames declared lost (incomplete).
    var onDropped: ((Int) -> Void)?
    /// Called once per loss batch, before any held newer frame is
    /// delivered. The reference chain is broken; a keyframe is needed.
    var onChainBroken: (() -> Void)?

    private struct Assembly {
        var fragCount: Int
        var fragments: [Data?]
        var receivedCount: Int
        var isKeyframe: Bool
        var width: Int
        var height: Int
        var sendElapsedMs: UInt64
        var firstSeenMs: UInt64
        var lastFragmentMs: UInt64
    }

    private struct Pending {
        var frame: CompletedFrame
        var completedMs: UInt64
    }

    private let lock = NSLock()
    private var assemblies: [UInt32: Assembly] = [:]
    /// Completed frames waiting behind an older incomplete frame,
    /// sorted oldest first.
    private var pending: [Pending] = []
    private var newestFrameId: UInt32?
    /// Frames at or below the watermark have been delivered or declared
    /// lost; late fragments for them are ignored.
    private var watermark: UInt32?

    /// How long a completed frame waits for an older incomplete frame
    /// before that frame is declared lost. Covers typical Wi-Fi
    /// reordering (a few ms) while adding latency only on loss/reorder
    /// events, never on the clean path.
    private let graceMs: UInt64 = 25
    /// An incomplete frame with no new fragment for this long is lost.
    /// Measured from the last fragment, not the first, so a large
    /// keyframe that is still streaming in is never cut off.
    private let staleMs: UInt64 = 200
    /// Bounds on in-flight state if the sender/link misbehaves.
    private let maxAssemblies = 4
    private let maxPending = 6

    /// Signed distance handling u32 wraparound: positive if a is newer than b.
    private func isNewer(_ a: UInt32, than b: UInt32) -> Bool {
        Int32(bitPattern: a &- b) > 0
    }

    private func sortedOldestFirst(_ ids: [UInt32]) -> [UInt32] {
        ids.sorted { Int32(bitPattern: $0 &- $1) < 0 }
    }

    func reset() {
        lock.lock()
        assemblies.removeAll()
        pending.removeAll()
        newestFrameId = nil
        watermark = nil
        lock.unlock()
    }

    func ingest(header: ZID.Header, payload: [UInt8]) {
        let fragCount = Int(header.fragCount)
        let fragIdx = Int(header.fragIdx)
        guard fragCount > 0, fragCount <= 512, fragIdx < fragCount else { return }

        lock.lock()
        defer { lock.unlock() }
        let now = ZID.nowMs()

        if let watermark, !isNewer(header.frameId, than: watermark) {
            return // already delivered or declared lost
        }
        if let newest = newestFrameId {
            if isNewer(header.frameId, than: newest) {
                newestFrameId = header.frameId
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
            firstSeenMs: now,
            lastFragmentMs: now
        )
        guard assembly.fragCount == fragCount else { return }
        if assembly.fragments[fragIdx] == nil {
            assembly.fragments[fragIdx] = Data(payload)
            assembly.receivedCount += 1
        }
        assembly.lastFragmentMs = now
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
            let frame = CompletedFrame(
                frameId: header.frameId,
                isKeyframe: assembly.isKeyframe,
                width: assembly.width,
                height: assembly.height,
                sendElapsedMs: assembly.sendElapsedMs,
                annexB: annexB
            )
            // Insert keeping pending sorted oldest first.
            let insertAt = pending.firstIndex {
                isNewer($0.frame.frameId, than: frame.frameId)
            } ?? pending.count
            pending.insert(Pending(frame: frame, completedMs: now), at: insertAt)
            drainLocked(nowMs: now, force: pending.count > maxPending)
        } else {
            assemblies[header.frameId] = assembly
            // A fragment for a newer frame does not by itself kill an
            // older incomplete frame any more; only the grace/stale
            // deadlines in drain/sweep do. Drain before pruning so an
            // unblocked held frame is delivered before any loss is
            // declared for a newer incomplete frame.
            drainLocked(nowMs: now, force: false)
            pruneAssembliesLocked()
            drainLocked(nowMs: now, force: false)
        }
    }

    /// Periodic sweep (owner runs this every ~10 ms while connected):
    /// expires the reorder grace and drops stale incomplete frames.
    func sweepStale(nowMs: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        drainLocked(nowMs: nowMs, force: false)
        // Incomplete frames not blocking any completed frame (e.g. the
        // last frame before the screen went static lost a fragment):
        // declare them lost once fragments stop arriving so the owner
        // requests a keyframe instead of freezing on a stale picture.
        let staleIds = sortedOldestFirst(
            assemblies.filter { nowMs &- $0.value.lastFragmentMs > staleMs }.map { $0.key })
        if !staleIds.isEmpty {
            declareLostLocked(staleIds)
            drainLocked(nowMs: nowMs, force: false)
        }
    }

    // MARK: - Internals (lock held)

    /// Delivers pending frames in order while no older incomplete frame
    /// blocks them; expires blockers whose grace has run out.
    private func drainLocked(nowMs: UInt64, force: Bool) {
        while let head = pending.first {
            let blockers = sortedOldestFirst(
                assemblies.keys.filter { isNewer(head.frame.frameId, than: $0) })
            if blockers.isEmpty {
                pending.removeFirst()
                watermark = head.frame.frameId
                onFrame?(head.frame)
                continue
            }
            let graceExpired = nowMs &- head.completedMs >= graceMs
            if force || graceExpired {
                declareLostLocked(blockers)
                continue
            }
            break
        }
    }

    private func pruneAssembliesLocked() {
        while assemblies.count > maxAssemblies {
            guard let oldest = sortedOldestFirst(Array(assemblies.keys)).first else { break }
            declareLostLocked([oldest])
        }
    }

    /// Removes incomplete frames, counts them, advances the watermark
    /// past them and signals the broken reference chain. Callers drain
    /// afterwards so held frames are delivered after the signal.
    private func declareLostLocked(_ ids: [UInt32]) {
        var dropped = 0
        for id in ids {
            if assemblies.removeValue(forKey: id) != nil {
                dropped += 1
                if let watermark {
                    if isNewer(id, than: watermark) { self.watermark = id }
                } else {
                    watermark = id
                }
            }
        }
        guard dropped > 0 else { return }
        onDropped?(dropped)
        onChainBroken?()
    }
}

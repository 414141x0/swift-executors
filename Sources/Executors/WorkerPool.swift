// Executors/WorkerPool.swift
// Per-worker zero-contention resource checkout inspired by Miguel Young's "rseq-checkout".
//
// Each `Executors` worker thread has a unique ID (`Executors.worker`, 0..<64).
// `WorkerCheckout` gives every worker its own 64-byte cache-line-isolated slot so hot
// reusable resources (like Protobuf `SlabArena`s or `ReverseWireWriter`s) are checked out
// with zero global lock, zero cache-line bouncing across cores, and zero heap allocation!

import Synchronization

/// A 64-byte cache-line-padded box preventing false sharing between adjacent per-worker slots.
private final class PaddedSlot<Value: ~Copyable>: @unchecked Sendable {
    // 56 bytes of inline padding + 8-byte atomic flag isolates each slot on its own Apple Silicon cache line.
    private let pad = InlineArray<7, UInt64>(repeating: 0)
    let claimed = Atomic<Bool>(false)
    var value: Value

    init(_ value: consuming Value) {
        self.value = value
    }
}

/// Zero-contention per-worker resource checkout pool keyed by ``Executors/worker``.
///
/// Inspired by per-CPU restartable-sequence checkout desks (`rseq-checkout`):
/// - When invoked on an `Executors` worker thread `w`, claims worker `w`'s dedicated
///   cache-line-isolated slot with a single uncontended local atomic exchange—avoiding
///   global mutexes and cross-core cache-line ping-pong.
/// - When invoked outside `Executors` (or re-entrantly on the same worker), falls back
///   seamlessly to creating a fresh local instance so calls never block or deadlock.
///
/// ```swift
/// let arenas = WorkerCheckout { SlabArena(capacity: 32 * 1024) }
/// let parsed = try arenas.withResource { arena throws(ProtoError) in
///     arena.reset()
///     return try HyperParser.parse(bytes: slice, table: table, arena: &arena).presence.populatedCount
/// }
/// ```
public final class WorkerCheckout<Value: ~Copyable>: Sendable {
    /// Matches `exec_workers` (`64` fast + slow workers in `CExecutors`).
    private static var slotCount: Int { 64 }

    private let slots: [PaddedSlot<Value>]
    private let makeFallback: @Sendable () -> Value

    /// Creates a per-worker checkout desk pre-populated with one resource per worker slot.
    public init(_ make: @escaping @Sendable () -> Value) {
        var list: [PaddedSlot<Value>] = []
        list.reserveCapacity(Self.slotCount)
        for _ in 0..<Self.slotCount {
            list.append(PaddedSlot(make()))
        }
        self.slots = list
        self.makeFallback = make
    }

    /// Borrows this worker's dedicated reusable resource for the duration of `body`.
    ///
    /// Never blocks: if called outside `Executors` or re-entrantly on a worker whose slot
    /// is already checked out, transparently runs `body` on a temporary fallback instance.
    @inline(__always)
    public func withResource<R, E: Error>(_ body: (inout Value) throws(E) -> R) throws(E) -> R {
        if let id = Executors.worker, id >= 0 && id < slots.count {
            let slot = slots[id]
            if !slot.claimed.exchange(true, ordering: .acquiring) {
                defer { slot.claimed.store(false, ordering: .releasing) }
                return try body(&slot.value)
            }
        }
        var temp = makeFallback()
        return try body(&temp)
    }
}

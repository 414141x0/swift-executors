// Executors/WorkerPool.swift
// Per-worker contention-free resource checkout inspired by Miguel Young's "rseq-checkout".
//
// Each `Executors` worker thread has a unique ID (`Executors.worker`, 0..<64).
// `WorkerCheckout` gives every worker its own 128-byte `Sync.CacheAligned` inline `Sync.Mutex`
// slot (8-byte header, zero eager over-allocation, zero `@unchecked Sendable`, zero `unsafe` Swift).

import Sync

/// Per-worker contention-free resource checkout desk keyed by ``Executors/worker``.
///
/// Inspired by per-CPU checkout desks (`rseq-checkout`), adapted for strict-memory-safe
/// Embedded Swift on Apple Silicon:
/// - **Contiguous single allocation**: All 64 slots live inline in an `InlineArray<64, CacheAligned<Mutex<Value?>>>`,
///   guaranteeing 128-byte Apple Silicon L1/L2 cache-line isolation between neighbors.
/// - **Lazy per-worker construction**: A worker's resource is only constructed on its first
///   checkout, avoiding eager upfront allocation for idle or nonexistent cores.
/// - **Non-blocking fast path**: On worker `w`, `withResource` claims worker `w`'s uncontended
///   local slot via `withLockIfAvailable`. Outside `Executors`, during re-entrant calls on the
///   same worker, or while another thread is visiting that slot via ``forEach(_:)``, it
///   transparently falls back to a temporary local instance and never blocks or deadlocks.
/// - **Race-free aggregation**: ``forEach(_:)`` safely visits every initialized worker slot
///   (e.g. to sum per-worker counters or flush scratch buffers) without pausing workers.
public final class WorkerCheckout<Value: ~Copyable>: Sendable {
    /// Matches `exec_workers` (`64` fast + slow workers in `CExecutors`).
    private let slots = InlineArray<64, CacheAligned<Mutex<Value?>>> { _ in CacheAligned(Mutex(nil)) }
    private let make: @Sendable () -> sending Value

    /// Creates a lazy per-worker checkout desk.
    ///
    /// - Parameter make: Factory invoked lazily the first time a worker checks out its slot,
    ///   or when a fallback temporary instance is needed on a non-worker or re-entrant call.
    public init(_ make: @escaping @Sendable () -> sending Value) {
        self.make = make
    }

    /// Borrows this worker's dedicated reusable resource for the duration of `body`.
    ///
    /// Never blocks: if called outside `Executors`, re-entrantly on the same worker, or while
    /// ``forEach(_:)`` is visiting this slot, transparently runs `body` on a temporary instance.
    @inline(__always)
    public func withResource<R: ~Copyable, E: Error>(_ body: (inout sending Value) throws(E) -> sending R) throws(E) -> sending R {
        if let id = Executors.worker, id >= 0 && id < 64 {
            if let result = try slots[id].value.withLockIfAvailable({ slot throws(E) -> sending R in
                var value = slot.take() ?? make()
                do throws(E) {
                    let result = try body(&value)
                    slot = consume value
                    return result
                } catch {
                    slot = consume value
                    throw error
                }
            }) {
                return result
            }
        }
        var temp = make()
        return try body(&temp)
    }

    /// Visits every initialized worker slot in turn, holding only that single slot's lock at a time.
    ///
    /// Useful for aggregating per-worker counters, histograms, or resetting/flushing caches
    /// without blocking unrelated workers.
    public func forEach<E: Error>(_ body: (inout sending Value) throws(E) -> Void) throws(E) {
        for i in 0..<64 {
            try slots[i].value.withLock { slot throws(E) in
                guard var value = slot.take() else { return }
                do throws(E) {
                    try body(&value)
                    slot = consume value
                } catch {
                    slot = consume value
                    throw error
                }
            }
        }
    }
}

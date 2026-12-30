// Executors/WorkerCheckout.swift
// Something for each worker, such as room to work in, that isn't made anew for each task.

import Synchronization

/// Lends each worker something of its own, which is made when the worker first needs it, and is there again next time.
///
///     let room = WorkerCheckout { [UInt8](repeating: 0, count: 65_536) }
///     await tiles.indices.concurrentForEach { i in room.withResource { decode(tiles[i], in: &$0) } }
///
/// Nobody ever waits for it. On other threads than those of workers, and inside of another use by the same worker, there is a new one just for this
/// once.
public final class WorkerCheckout<Value: ~Copyable>: Sendable {
    /// With room before it, so that no two workers write to the same cache line.
    private struct Place: ~Copyable, Sendable { let gap = InlineArray<16, UInt64>(repeating: 0), value = Mutex<Value?>(nil) }
    private let places = InlineArray<64, Place> { _ in Place() }
    private let make: @Sendable () -> sending Value

    public init(_ make: @escaping @Sendable () -> sending Value) { self.make = make }

    /// - Parameter body: Mustn't wait for anything, so it can't be `async`: the task may be with another worker afterwards.
    public func withResource<R: ~Copyable, E: Error>(_ body: (inout Value) throws(E) -> sending R) throws(E) -> sending R {
        if let me = Executors.worker, let result = try places[me].value.withLockIfAvailable({ place throws(E) -> sending R in
            if place == nil { place = make() }
            return try body(&place!)
        }) { return result }
        var once = make()
        return try body(&once)
    }
    /// Does something with each one that was made, for example adds up what they counted. Who has one now is waited for.
    public func forEach<E: Error>(_ body: (inout Value) throws(E) -> Void) throws(E) {
        for i in places.indices { try places[i].value.withLock { place throws(E) in if place != nil { try body(&place!) } } }
    }
}

// Executors/Worker.swift
// One thread, and the jobs that were made on it.

import CExecutors
import Sync

/// Jobs that wait for one worker, unless another one that has nothing to do takes them.
final class Worker: Sendable {
    private static var size: UInt32 { 256 }
    /// The job that was made last. It mostly goes on with what the worker has at hand, so it is done next.
    let next = Atomic<UInt>(0)
    // Those before it, first come, first served. Only the worker itself adds some; anybody may take the first.
    private let end = Atomic<UInt32>(0)
    private let startBox = CacheAligned(Atomic<UInt32>(0))
    private let ringBox = CacheAligned(InlineArray<256, Atomic<UInt>> { _ in Atomic(0) })
    /// How many jobs it has done, and how many of them were others'.
    let done = Atomic<Int>(0), stolen = Atomic<Int>(0)

    var isEmpty: Bool { startBox.value.load(ordering: .acquiring) == end.load(ordering: .sequentiallyConsistent) }
    /// About how many there are.
    var count: Int { Int(end.load(ordering: .relaxed) &- startBox.value.load(ordering: .relaxed)) }
    var isFull: Bool { count >= 256 }
    /// Only for the worker itself. Returns whether there was room.
    @inline(__always) func add(_ job: UInt) -> Bool {
        let e = end.load(ordering: .relaxed)
        if e &- startBox.value.load(ordering: .acquiring) >= Self.size { return false }
        ringBox.value[Int(e & 255)].store(job, ordering: .relaxed)
        end.store(e &+ 1, ordering: .sequentiallyConsistent)
        return true
    }
    /// Takes the first one, or 0. A place is only used again when the start has moved past it, so what was read is right if nobody was quicker.
    @inline(__always) func take() -> UInt {
        var s = startBox.value.load(ordering: .acquiring)
        while s != end.load(ordering: .acquiring) {
            let job = ringBox.value[Int(s & 255)].load(ordering: .relaxed), r = startBox.value.weakCompareExchange(expected: s, desired: s &+ 1, ordering: .acquiringAndReleasing)
            if r.exchanged { return job }
            s = r.original
        }
        return 0
    }
}

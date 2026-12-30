// Executors/Lane.swift
// Workers that share what there is to do.

import CExecutors
import Sync

/// Some workers of the same kind. Who has nothing to do looks at what the others have, for a while, and then sleeps.
final class Lane: Sendable {
    /// The number of the first worker, and the queue for jobs from outside. The one before it is for what is urgent, if there is one.
    let first: Int, queue: Int32, urgent: Int32?, qos: UInt32
    let workers: [Worker]
    /// How many may work at once.
    let limit: Atomic<Int>
    /// How many threads there are, and which of them sleep, one bit each.
    private let started = Atomic<Int>(0)
    /// Apple Silicon 128-byte cache-line isolation via `Sync.CacheAligned`.
    private let asleepBox = CacheAligned(Atomic<UInt32>(0))
    /// How many look for something to do. As long as there is one, nobody has to be woken for a new job.
    private let looking = Atomic<Int>(0)
    /// How many of them do so for a while. If all did, the system would find no free core for a thread that has something to do.
    private let patient: Int
    /// How many jobs are in the queues, each on its own 128-byte cache line.
    private let waitingBox = CacheAligned(Atomic<Int>(0))
    private let waitingUrgentBox = CacheAligned(Atomic<Int>(0))
    private let wakesBox = CacheAligned(Atomic<Int>(0))

    var wakes: Int { wakesBox.value.load(ordering: .relaxed) }

    init(first: Int, count: Int, queue: Int32, urgent: Int32?, qos: UInt32) {
        self.first = first; self.queue = queue; self.urgent = urgent; self.qos = qos
        workers = (0..<count).map { _ in Worker() }
        limit = Atomic(count); patient = max(count / 3, 1)
    }

    // MARK: Who has a job

    @inline(__always) func enqueue(_ job: UInt, _ me: Int) {
        if let urgent, exec_priority(job) > 25 {
            exec_put(urgent, job)
            waitingUrgentBox.value.wrappingAdd(1, ordering: .sequentiallyConsistent)
        } else if workers.indices ~= me {
            let w = workers[me], before = w.next.exchange(job, ordering: .sequentiallyConsistent)
            if before != 0, !w.add(before) { put(before) }
        } else { put(job) }
        call()
    }
    private func put(_ job: UInt) { exec_put(queue, job); waitingBox.value.wrappingAdd(1, ordering: .sequentiallyConsistent) }

    /// Wakes one more worker, or makes one, if nobody is looking already.
    @inline(__always) private func call() {
        if looking.load(ordering: .sequentiallyConsistent) == 0 { wake() }
    }
    /// Lets one of those who sleep look at the clock.
    func callForTime() { wake() }
    private func wake() {
        let limit = limit.load(ordering: .relaxed), allowed: UInt32 = limit >= 32 ? .max : 1 << UInt32(limit) - 1
        var s = asleepBox.value.load(ordering: .sequentiallyConsistent)
        while s & allowed != 0 {
            let i = (s & allowed).trailingZeroBitCount, r = asleepBox.value.weakCompareExchange(expected: s, desired: s & ~(1 << UInt32(i)), ordering: .sequentiallyConsistent)
            if r.exchanged {
                looking.wrappingAdd(1, ordering: .sequentiallyConsistent)
                wakesBox.value.wrappingAdd(1, ordering: .relaxed)
                exec_unpark(Int32(first + i))
                return
            }
            s = r.original
        }
        var n = started.load(ordering: .relaxed)
        while n < min(limit, workers.count) {
            let r = started.compareExchange(expected: n, desired: n + 1, ordering: .acquiringAndReleasing)
            if r.exchanged {
                looking.wrappingAdd(1, ordering: .sequentiallyConsistent)
                if !exec_start(Int32(first + n), qos) { looking.wrappingSubtract(1, ordering: .sequentiallyConsistent) }
                return
            }
            n = r.original
        }
    }

    // MARK: Who wants a job

    /// What a thread does all its life.
    func work(_ me: Int) {
        let w = workers[me]
        var turn = 0, done = 0
        // Whoever starts was woken, and that means to look.
        var job = look(me, isLooking: true)
        while true {
            exec_run(job)
            turn &+= 1; done &+= 1
            w.done.store(done, ordering: .relaxed)
            job = 0
            if let urgent, waitingUrgentBox.value.load(ordering: .relaxed) > 0 { job = take(urgent, waitingUrgentBox.value) }
            // Now and then the others go first, so that two jobs that call each other don't keep them waiting for ever.
            if job == 0, turn & 63 == 0 { job = Scheduler.takeDue(); if job == 0, waitingBox.value.load(ordering: .relaxed) > 0 { job = take(queue, waitingBox.value) } }
            if job == 0, turn & 7 == 0 { job = w.take() }
            if job == 0, w.next.load(ordering: .relaxed) != 0 { job = w.next.exchange(0, ordering: .acquiringAndReleasing) }
            if job == 0 { job = w.take() }
            if job == 0 { job = takeSome(w) }
            if job == 0 { job = look(me, isLooking: false) }
        }
    }
    private func take(_ queue: Int32, _ count: borrowing Atomic<Int>) -> UInt {
        let job = exec_take(queue)
        if job != 0 { count.wrappingSubtract(1, ordering: .relaxed) }
        return job
    }
    /// Takes one from outside, and a fair share of the others for later.
    private func takeSome(_ w: Worker) -> UInt {
        let n = waitingBox.value.load(ordering: .sequentiallyConsistent)
        if n <= 0 { return 0 }
        let job = take(queue, waitingBox.value)
        if job == 0 { return 0 }
        for _ in 0..<min(n / workers.count, 64) {
            let more = take(queue, waitingBox.value)
            if more == 0 { break }
            if !w.add(more) { put(more); break }
        }
        return job
    }
    /// Takes half of what somebody else has.
    private func steal(_ w: Worker, from other: Worker) -> UInt {
        let job = other.take()
        if job == 0 { return 0 }
        var n = 1
        while n < 32, !other.isEmpty, !w.isFull {
            let more = other.take()
            if more == 0 { break }
            // There is room: nobody else adds here.
            _ = w.add(more)
            n += 1
            if other.count <= n { break }
        }
        w.stolen.wrappingAdd(n, ordering: .relaxed)
        return job
    }

    /// Looks for a job until there is one.
    private func look(_ me: Int, isLooking: Bool) -> UInt {
        let w = workers[me]
        // What the others were about to do next. It is only taken from them if it is still there a bit later.
        var seen = InlineArray<32, UInt>(repeating: 0), seed = UInt32(truncatingIfNeeded: me &* 7 &+ 1)
        if !isLooking { looking.wrappingAdd(1, ordering: .sequentiallyConsistent) }
        while true {
            // About twenty microseconds, in which most of what is waited for has come. If there are enough who wait, it looks only once.
            let most = looking.load(ordering: .relaxed) > patient ? 1 : 600
            var pauses = 0
            while pauses < most {
                var job = takeSome(w)
                if job == 0, let urgent, waitingUrgentBox.value.load(ordering: .relaxed) > 0 { job = take(urgent, waitingUrgentBox.value) }
                if job == 0, pauses & 63 == 0 { job = Scheduler.takeDue() }
                if job == 0 {
                    seed = seed &* 1_664_525 &+ 1_013_904_223
                    let n = started.load(ordering: .relaxed), from = Int(seed >> 16) % max(n, 1)
                    for k in 0..<n {
                        let i = (from &+ k) % n
                        if i == me { continue }
                        let other = workers[i]
                        if !other.isEmpty { job = steal(w, from: other); if job != 0 { break } }
                        let next = other.next.load(ordering: .relaxed)
                        if next != 0, next == seen[i], pauses & 31 == 31 {
                            if other.next.compareExchange(expected: next, desired: 0, ordering: .acquiringAndReleasing).exchanged { job = next; break }
                        }
                        if pauses & 31 == 0 || next == 0 { seen[i] = next }
                    }
                }
                if job != 0 {
                    // The last one to look calls the next one, as there may be more.
                    if looking.wrappingSubtract(1, ordering: .sequentiallyConsistent).newValue == 0 { wake() }
                    return job
                }
                exec_pause()
                pauses &+= 1
            }
            // Nothing. First it says that it sleeps, and then it looks once more, as somebody may have come in between.
            let bit: UInt32 = 1 << UInt32(me)
            asleepBox.value.bitwiseOr(bit, ordering: .sequentiallyConsistent)
            looking.wrappingSubtract(1, ordering: .sequentiallyConsistent)
            var isSomething = waitingBox.value.load(ordering: .sequentiallyConsistent) > 0 || waitingUrgentBox.value.load(ordering: .sequentiallyConsistent) > 0, isNext = false
            for i in workers.indices where i != me {
                if !workers[i].isEmpty { isSomething = true }
                if workers[i].next.load(ordering: .sequentiallyConsistent) != 0 { isNext = true }
            }
            if !isSomething {
                // Somebody has a job that comes next, but may be busy for long with another one.
                exec_park(Int32(first + me), min(exec_next_due(), isNext ? exec_now() + 100_000 : .max))
            }
            // Whoever wakes others takes them off the list, and counts them.
            if asleepBox.value.bitwiseAnd(~bit, ordering: .sequentiallyConsistent).oldValue & bit != 0 { looking.wrappingAdd(1, ordering: .sequentiallyConsistent) } else if isSomething { exec_park(Int32(first + me), .max) }
        }
    }
}

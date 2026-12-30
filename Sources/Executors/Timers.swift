// Executors/Timers.swift
// Jobs and tasks that wait for a time. The workers look here between jobs, and sleep no longer than until the next one is due.

import CExecutors
import Synchronization
import _Concurrency

enum Timers {
    /// One that waits: a job of the runtime, or a task that `Executors.sleep` stopped, which is found by its number.
    private struct Entry { var time: UInt64, number: UInt64, job: UInt }
    private struct All {
        /// The first is the next one, and none is later than those at twice its place and one or two more.
        var heap: [Entry] = []
        var tasks: [UInt64: CheckedContinuation<Bool, Never>] = [:]
        var number: UInt64 = 0
        /// About how many entries are of tasks that don't wait any more.
        var gone = 0

        mutating func insert(_ e: Entry) {
            heap.append(e)
            var i = heap.count - 1
            while i > 0, heap[(i - 1) / 2].time > e.time { heap[i] = heap[(i - 1) / 2]; i = (i - 1) / 2 }
            heap[i] = e
        }
        mutating func removeFirst() {
            let e = heap.removeLast()
            if heap.isEmpty { return }
            var i = 0
            while 2 * i + 1 < heap.count {
                var child = 2 * i + 1
                if child + 1 < heap.count, heap[child + 1].time < heap[child].time { child += 1 }
                if heap[child].time >= e.time { break }
                heap[i] = heap[child]
                i = child
            }
            heap[i] = e
        }
        mutating func forgetGone() {
            let old = heap
            heap.removeAll(keepingCapacity: true)
            for e in old where e.job != 0 || tasks[e.number] != nil { insert(e) }
            gone = 0
        }
    }
    private static let all = Mutex(All())
    private static let next = Atomic<UInt64>(.max)

    /// When the next one is due, or the largest number.
    static var nextDue: UInt64 { next.load(ordering: .sequentiallyConsistent) }

    static func add(_ job: UInt, after delay: UInt64) {
        let time = time(after: delay)
        all.withLock { $0.insert(Entry(time: time, number: 0, job: job)); next.store($0.heap[0].time, ordering: .sequentiallyConsistent) }
        // Whoever sleeps has to know for how long.
        Scheduler.fast.callForTime()
    }
    /// Lets a task go on whose time has come, or returns a job. 0 if that was all.
    static func take(_ now: UInt64) -> UInt {
        while true {
            let (job, task) = all.withLock { a -> (UInt, CheckedContinuation<Bool, Never>?) in
                guard let first = a.heap.first, first.time <= now else { return (0, nil) }
                a.removeFirst()
                next.store(a.heap.first?.time ?? .max, ordering: .sequentiallyConsistent)
                return (first.job, a.tasks.removeValue(forKey: first.number))
            }
            // What a task does next is a job like all others, and comes back through the queues.
            if let task { task.resume(returning: true) } else if job != 0 || nextDue > now { return job }
        }
    }
    static func sleep(_ delay: UInt64) async -> Bool {
        let time = time(after: delay), number = all.withLock { $0.number += 1; return $0.number }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { task in
                // It is marked as cancelled before anybody is told, so one of the two sees the other.
                let isOver = all.withLock { a in
                    if Task.isCancelled { return true }
                    a.tasks[number] = task
                    a.insert(Entry(time: time, number: number, job: 0))
                    next.store(a.heap[0].time, ordering: .sequentiallyConsistent)
                    return false
                }
                if isOver { task.resume(returning: false) } else { Scheduler.fast.callForTime() }
            }
        } onCancel: {
            // Its entry stays until its time comes, unless most of them are like that.
            all.withLock { a in
                let task = a.tasks.removeValue(forKey: number)
                if task != nil { a.gone += 1; if a.gone > 64, a.gone > a.heap.count / 2 { a.forgetGone(); next.store(a.heap.first?.time ?? .max, ordering: .sequentiallyConsistent) } }
                return task
            }?.resume(returning: false)
        }
    }
    private static func time(after delay: UInt64) -> UInt64 {
        let (t, isOver) = exec_now().addingReportingOverflow(delay)
        return isOver ? .max - 1 : t
    }
}

extension Executors {
    /// Lets the task wait, without a thread. In Embedded Swift the standard library has no `Task.sleep`; elsewhere this is the same.
    /// - Returns: Whether it waited for the whole time. If the task is cancelled, it doesn't.
    // Not inlined into others: they may be compiled in a way in which only this package knows of the other one.
    @export(interface)
    public static func sleep(nanoseconds: UInt64) async -> Bool {
#if hasFeature(Embedded)
        return await Timers.sleep(nanoseconds)
#else
        return (try? await Task.sleep(nanoseconds: nanoseconds)) != nil
#endif
    }
    /// The same in seconds. It doesn't wait if they are less than zero.
    @export(interface)
    public static func sleep(seconds: Double) async -> Bool { await sleep(nanoseconds: UInt64(min(max(seconds, 0), 1e10) * 1e9)) }
}

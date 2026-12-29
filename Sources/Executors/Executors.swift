// Executors/Executors.swift
// What a program sees.

import CExecutors
import Synchronization

/// Runs Swift's tasks and actors on threads of its own, instead of on those of the system.
///
/// Nothing else changes: `async let`, task groups and actors are written as always.
///
///     Executors.install()
///     await withTaskGroup { … }
///
/// The main actor stays on the main thread, where the system wants it. In Embedded Swift there is only one thread otherwise. There, a program that is
/// linked with this package has all cores from the start, and needs no call.
public enum Executors {
    /// Lets all tasks that are made from now on run here. Those that wait already are finished where they are.
    public static func install() { exec_install(true) }
    /// Gives new tasks back to the system.
    public static func uninstall() { exec_install(false) }

    /// How many tasks may run at once. It is the number of cores at first. Fewer save energy, or leave room for others.
    public static var limit: Int {
        get { Scheduler.fast.limit.load(ordering: .relaxed) }
        set { Scheduler.fast.limit.store(min(max(newValue, 1), Scheduler.fast.workers.count), ordering: .relaxed) }
    }
    /// The same for tasks of a priority up to `.utility`. They have threads of their own, which the system mostly puts on slower cores.
    public static var slowLimit: Int {
        get { Scheduler.slow.limit.load(ordering: .relaxed) }
        set { Scheduler.slow.limit.store(min(max(newValue, 1), Scheduler.slow.workers.count), ordering: .relaxed) }
    }
    /// Which worker this is, or `nil` on other threads. It may be another one after each `await`.
    public static var worker: Int? { let me = exec_me(); return me < 0 ? nil : Int(me) }
    /// Monotonic nanoseconds from the executor's clock (available in pure Embedded Swift).
    public static var monotonicNanoseconds: UInt64 { exec_now() }
    /// Number of performance (fast) CPU cores on this machine.
    public static let fastCores: Int = Int(exec_count_cores().fast)
    /// Total logical CPU cores on this machine.
    public static let totalCores: Int = Int(exec_count_cores().all)

    /// What the workers have done so far.
    public struct Counts: Sendable {
        /// How many jobs each worker has done. A task is one job from one `await` to the next that really waits.
        public var done: [Int]
        /// How many of them were taken from another worker, and how often one had to be woken.
        public var stolen: Int, wakes: Int
    }
    public static var counts: Counts {
        let all = Scheduler.fast.workers + Scheduler.slow.workers
        return Counts(
            done: all.map { $0.done.load(ordering: .relaxed) }, stolen: all.reduce(0) { $0 + $1.stolen.load(ordering: .relaxed) },
            wakes: Scheduler.fast.wakes.load(ordering: .relaxed) + Scheduler.slow.wakes.load(ordering: .relaxed))
    }
}

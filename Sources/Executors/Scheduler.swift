// Executors/Scheduler.swift
// Decides which lane a job belongs to, and lets jobs wait for their time.

import CExecutors

/// All workers of this program.
enum Scheduler {
    static let cores = exec_count_cores()
    /// For what somebody waits for, and for what has time. Threads of the second one mostly run on the cores that need less energy.
    static let fast = Lane(first: 0, count: min(Int(cores.all), 32), queue: 1, urgent: 0, qos: 0x19)
    static let slow = Lane(first: 32, count: min(max(Int(cores.all - cores.fast), 2), 31), queue: 2, urgent: nil, qos: 0x11)

    /// A job whose time has come, or 0. Also fires any expired `Executors.sleep` timers.
    static func takeDue() -> UInt {
        let due = exec_next_due()
        if due == .max { return 0 }
        let now = exec_now()
        if due > now { return 0 }
        TimerQueue.fireDue(now: now)
        return exec_take_due(now)
    }
    static func enqueue(_ job: UInt) {
        let me = Int(exec_me())
        // Everything up to `TaskPriority.utility`. 0 is what tasks have that don't say.
        if 1...17 ~= exec_priority(job) { slow.enqueue(job, me - 32) } else { fast.enqueue(job, me) }
    }
    static func enqueue(_ job: UInt, after delay: UInt64) {
        let now = exec_now(), time = now.addingReportingOverflow(delay)
        exec_put_later(job, time.overflow ? .max - 1 : time.partialValue)
        // Whoever sleeps has to know for how long.
        fast.callForTime()
    }
}

// What C calls.
@c(exec_work) public func _work(_ number: Int32) { number < 32 ? Scheduler.fast.work(Int(number)) : Scheduler.slow.work(Int(number) - 32) }
@c(exec_enqueue) public func _enqueue(_ job: UInt) { Scheduler.enqueue(job) }
@c(exec_enqueue_later) public func _enqueue(_ job: UInt, after delay: UInt64) { Scheduler.enqueue(job, after: delay) }

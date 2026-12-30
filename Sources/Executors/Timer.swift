// Executors/Timer.swift
// Zero-polling, cancellation-aware async timers integrated directly into the `Executors` scheduler.
//
// In Embedded Swift, the standard library marks `Task.sleep` unavailable; `Executors.sleep`
// provides exact-deadline suspension backed by `Scheduler.fast`'s kernel-parked `exec_next_due()`
// timer queue (`os_sync_wait_on_address_with_timeout`) with instant wakeup on task cancellation.

import CExecutors
import Sync
import _Concurrency

/// Sorted deadline queue for `Executors.sleep` continuations, drained by `Scheduler.takeDue()`.
enum TimerQueue {
    private struct Waiter: Sendable {
        let id: UInt64
        let deadline: UInt64
        let continuation: CheckedContinuation<Bool, Never>
    }

    private struct State: Sendable {
        var waiters: [Waiter] = []

        mutating func refreshNextDue() {
            exec_set_timer_due(waiters.first?.deadline ?? .max)
        }
    }

    private static let nextID = Atomic<UInt64>(1)
    private static let state = Mutex(State())

    /// Suspends the current task until `nanoseconds` have elapsed or the task is cancelled.
    /// Returns `true` if the full duration elapsed, or `false` if cancelled early.
    static func sleep(nanoseconds: UInt64) async -> Bool {
        if Task.isCancelled { return false }
        if nanoseconds == 0 { return true }
        let now = exec_now()
        let sum = now.addingReportingOverflow(nanoseconds)
        let deadline = sum.overflow ? (UInt64.max &- 1) : sum.partialValue
        let id = nextID.wrappingAdd(1, ordering: .relaxed).oldValue

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // Swift sets the task's cancellation flag before invoking `onCancel`,
                // so checking `Task.isCancelled` under the lock closes the pre-registration race
                // with zero leaked state.
                let cancelNow = state.withLock { s -> Bool in
                    if Task.isCancelled { return true }
                    let entry = Waiter(id: id, deadline: deadline, continuation: continuation)
                    var pos = s.waiters.count
                    for i in s.waiters.indices where deadline < s.waiters[i].deadline {
                        pos = i
                        break
                    }
                    s.waiters.insert(entry, at: pos)
                    s.refreshNextDue()
                    return false
                }
                if cancelNow {
                    continuation.resume(returning: false)
                } else {
                    Scheduler.fast.callForTime()
                }
            }
        } onCancel: {
            let pending = state.withLock { s -> CheckedContinuation<Bool, Never>? in
                guard let idx = s.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                let removed = s.waiters.remove(at: idx)
                s.refreshNextDue()
                return removed.continuation
            }
            pending?.resume(returning: false)
        }
    }

    /// Resumes every waiter whose deadline has passed as of `now` and refreshes `exec_set_timer_due`.
    static func fireDue(now: UInt64) {
        let ready = state.withLock { s -> [CheckedContinuation<Bool, Never>] in
            guard let first = s.waiters.first, first.deadline <= now else { return [] }
            var count = 0
            while count < s.waiters.count && s.waiters[count].deadline <= now {
                count &+= 1
            }
            var out: [CheckedContinuation<Bool, Never>] = []
            out.reserveCapacity(count)
            for i in 0..<count {
                out.append(s.waiters[i].continuation)
            }
            s.waiters.removeFirst(count)
            s.refreshNextDue()
            return out
        }
        for continuation in ready {
            continuation.resume(returning: true)
        }
    }
}

extension Executors {
    /// Suspends the current task for `nanoseconds` without blocking a worker thread.
    ///
    /// Uses `Executors`'s kernel-parked scheduler timer queue in Embedded Swift and `Task.sleep`
    /// on standard Swift. Returns `true` if the full duration elapsed, or `false` if cancelled.
    @export(interface)
    public static func sleep(nanoseconds: UInt64) async -> Bool {
        #if hasFeature(Embedded)
        return await TimerQueue.sleep(nanoseconds: nanoseconds)
        #else
        return (try? await Task.sleep(nanoseconds: nanoseconds)) != nil
        #endif
    }

    /// Suspends the current task for `seconds` without blocking a worker thread.
    ///
    /// Returns `true` if the full duration elapsed, or `false` if cancelled.
    @export(interface)
    public static func sleep(seconds: Double) async -> Bool {
        guard seconds > 0 else { return !Task.isCancelled }
        let clamped = min(seconds, 18_000_000_000.0)
        return await sleep(nanoseconds: UInt64(clamped * 1_000_000_000.0))
    }
}

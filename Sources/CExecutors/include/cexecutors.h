// CExecutors/cexecutors.h
// What a scheduler needs of the system and of Swift's runtime. A job is a number here, so that nobody who uses this needs pointers.

#ifndef CEXECUTORS_H
#define CEXECUTORS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/// A job of Swift's runtime, or 0 for none.
typedef uintptr_t exec_job;
/// Where jobs wait that didn't come from a worker, and how many workers there can be. The first half of those is quick, the other one slow.
enum { exec_queues = 4, exec_workers = 64 };

// MARK: Jobs

/// How urgent a job is, as `TaskPriority` counts it.
uint8_t exec_priority(exec_job job);
void exec_run(exec_job job);
/// Puts a job at the end of a queue. Any thread may do this.
void exec_put(int32_t queue, exec_job job);
/// Takes the job that has waited longest, or 0.
exec_job exec_take(int32_t queue);
/// Lets a job wait until a time.
void exec_put_later(exec_job job, uint64_t time);
/// Takes a job whose time has come, or 0.
exec_job exec_take_due(uint64_t now);
/// When the next one is due, or the largest number.
uint64_t exec_next_due(void);
/// Publishes the earliest deadline of Swift-managed `Executors.sleep` timers (or `UINT64_MAX` if none).
void exec_set_timer_due(uint64_t time);

// MARK: Threads

/// Calls `exec_work(number)` in a thread of its own, with a class of QoS as the system counts them. Returns whether that was possible.
bool exec_start(int32_t number, uint32_t qos);
/// The worker that calls this, or -1 for all other threads.
int32_t exec_me(void);
/// Waits until somebody wakes this worker, but not longer than until `time`. Whoever is woken before it waits doesn't wait.
void exec_park(int32_t number, uint64_t time);
void exec_unpark(int32_t number);
/// Nanoseconds of a clock that goes on while nothing sleeps.
uint64_t exec_now(void);
/// Lets the other half of a core go first for a moment.
static inline void exec_pause(void) {
#if defined(__arm64__)
    __asm__ volatile("isb sy");
#elif defined(__x86_64__)
    __asm__ volatile("pause");
#endif
}
/// How many cores there are, and how many of them are fast.
typedef struct { int32_t all, fast; } exec_cores;
exec_cores exec_count_cores(void);

// MARK: Swift's runtime

/// From now on all tasks that belong to nobody go to `exec_enqueue`. Embedded programs need no call: there it is so from the start.
void exec_install(bool isOurs);

#endif

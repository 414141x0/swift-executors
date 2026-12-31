// CExecutors/runtime.c
// Where Swift's runtime hands over its jobs. Usual programs do that through a hook. Embedded ones look for functions with certain names, which are
// here in place of those of `libswift_ConcurrencyDefaultExecutor.a`: compile this file with `-DEXEC_EMBEDDED` for them, and don't link that library.

#include "cexecutors.h"
#include <ptrauth.h>
#include <ptrcheck.h>

#define SWIFT __attribute__((swiftcall))
typedef struct { void *identity, *witness; } executor;

/// The scheduler, in Swift.
extern void exec_enqueue(exec_job job);
extern void exec_enqueue_later(exec_job job, uint64_t delay);

extern SWIFT void swift_job_run(void *job, executor e);
void exec_run(exec_job j) { swift_job_run(__unsafe_forge_single(void *, j), (executor){0, 0}); }

#ifndef EXEC_EMBEDDED

typedef SWIFT void (*original)(void *job);
typedef SWIFT void (*hook)(void *job, original o);
#if __has_feature(ptrauth_calls)
extern hook __ptrauth(ptrauth_key_function_pointer, 1, 0xC0A1) swift_task_enqueueGlobal_hook;
#else
extern hook swift_task_enqueueGlobal_hook;
#endif

static SWIFT void enqueue(void *job, original o) { (void)o; exec_enqueue((exec_job)job); }
void exec_install(bool isOurs) { swift_task_enqueueGlobal_hook = isOurs ? enqueue : 0; }

#else

#include <stdlib.h>
#include <time.h>

/// The main actor belongs to the main thread, which has a queue and a seat of its own.
static char mainActor;
enum { main_queue = exec_queues - 1, main_seat = exec_workers - 1 };
#define MAIN ((executor){&mainActor, __unsafe_forge_single(void *, 8)})

void exec_install(bool isOurs) { (void)isOurs; }

SWIFT void swift_task_enqueueGlobalImpl(void *job) { exec_enqueue((exec_job)job); }
SWIFT void swift_task_enqueueMainExecutorImpl(void *job) { exec_put(main_queue, (exec_job)job); exec_unpark(main_seat); }
SWIFT void swift_task_enqueueGlobalWithDelayImpl(unsigned long long delay, void *job) { exec_enqueue_later((exec_job)job, delay); }
SWIFT void swift_task_enqueueGlobalWithDeadlineImpl(long long s, long long ns, long long ts, long long tns, int clock, void *job) {
    (void)ts; (void)tns;
    struct timespec now;
    clock_gettime(clock == 1 ? CLOCK_MONOTONIC_RAW : CLOCK_UPTIME_RAW, &now);
    long long d = (s - now.tv_sec) * 1000000000 + ns - now.tv_nsec;
    exec_enqueue_later((exec_job)job, d > 0 ? (uint64_t)d : 0);
}
SWIFT executor swift_task_getMainExecutorImpl(void) { return MAIN; }
SWIFT bool swift_task_isMainExecutorImpl(executor e) { return e.identity == &mainActor; }
SWIFT void swift_task_checkIsolatedImpl(executor e) { (void)e; abort(); }
SWIFT int8_t swift_task_isIsolatingCurrentContextImpl(executor e) { (void)e; return -1; }
SWIFT __attribute__((noreturn)) void swift_task_asyncMainDrainQueueImpl(void) {
    for (;;) {
        exec_job j = exec_take(main_queue);
        if (j) swift_job_run(__unsafe_forge_single(void *, j), MAIN); else exec_park(main_seat, UINT64_MAX);
    }
}
SWIFT void swift_task_donateThreadToGlobalExecutorUntilImpl(bool (*condition)(void *), void *context) {
    while (!condition(context)) { struct timespec t = {0, 100000}; nanosleep(&t, NULL); }
}

#endif

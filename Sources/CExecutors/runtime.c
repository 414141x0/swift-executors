// CExecutors/runtime.c
// Where Swift's runtime hands over its jobs and Embedded Swift's Platform Abstraction Layer (PAL).
// Usual programs hook `swift_task_enqueueGlobal_hook`. Embedded programs compiled with
// `-DEXEC_EMBEDDED` replace BOTH `libswift_ConcurrencyDefaultExecutor.a` AND
// `libswiftEmbeddedPlatformMultiThreadedDarwin.a` with our own multi-core scheduler,
// depth-gated adaptive unfair locks, fast recursive unfair locks, and Darwin TLS hooks.

#include "cexecutors.h"
#include <ptrauth.h>

#define SWIFT __attribute__((swiftcall))
typedef struct { void *identity, *witness; } executor;

/// The scheduler, in Swift.
extern void exec_enqueue(exec_job job);
extern void exec_enqueue_later(exec_job job, uint64_t delay);

extern SWIFT void swift_job_run(void *job, executor e);
void exec_run(exec_job j) { swift_job_run((void *)j, (executor){0, 0}); }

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

#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <time.h>

/// The main actor belongs to the main thread, which has a queue and a seat of its own.
static char mainActor;
enum { main_queue = exec_queues - 1, main_seat = exec_workers - 1 };
#define MAIN ((executor){&mainActor, (void *)8})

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
        if (j) swift_job_run((void *)j, MAIN); else exec_park(main_seat, UINT64_MAX);
    }
}
SWIFT void swift_task_donateThreadToGlobalExecutorUntilImpl(bool (*condition)(void *), void *context) {
    while (!condition(context)) { struct timespec t = {0, 100000}; nanosleep(&t, NULL); }
}

// MARK: Embedded Swift Platform Abstraction Layer (Mutex, Recursive Mutex, TLS, Main Thread)
// Replaces `libswiftEmbeddedPlatformMultiThreadedDarwin.a` completely so every `Synchronization.Mutex`
// and Swift concurrency lock runs on our depth-gated adaptive `os_unfair_lock` with full XNU kernel
// Priority Inheritance and zero 8-core cache-line spinning collapse.

typedef struct {
    os_unfair_lock unfair;
    _Atomic uint32_t waiters;
    uint32_t flags;
} exec_pal_mutex_t;

typedef struct {
    os_unfair_lock unfair;
    _Atomic uint32_t waiters;
    _Atomic uintptr_t owner;
    uint32_t depth;
} exec_pal_recursive_mutex_t;

_Static_assert(sizeof(exec_pal_mutex_t) <= 8 * sizeof(void *), "exec_pal_mutex_t exceeds Embedded PAL storage");
_Static_assert(sizeof(exec_pal_recursive_mutex_t) <= 8 * sizeof(void *), "exec_pal_recursive_mutex_t exceeds Embedded PAL storage");

static inline void exec_pal_lock_gated(os_unfair_lock *lock, _Atomic uint32_t *waiters) {
    if (__builtin_expect(os_unfair_lock_trylock(lock), 1)) return;
    uint32_t w = atomic_fetch_add_explicit(waiters, 1, memory_order_relaxed);
    os_unfair_lock_lock_with_flags(lock, w == 0 ? OS_UNFAIR_LOCK_FLAG_ADAPTIVE_SPIN : OS_UNFAIR_LOCK_FLAG_NONE);
    atomic_fetch_sub_explicit(waiters, 1, memory_order_relaxed);
}

void _swift_mutex_init(void *mutex, unsigned long long flags) {
    exec_pal_mutex_t *m = (exec_pal_mutex_t *)mutex;
    m->unfair = (os_unfair_lock)OS_UNFAIR_LOCK_INIT;
    atomic_init(&m->waiters, 0);
    m->flags = (uint32_t)flags;
}

void _swift_mutex_destroy(void *mutex) { (void)mutex; }

void _swift_mutex_lock(void *mutex) {
    exec_pal_mutex_t *m = (exec_pal_mutex_t *)mutex;
    exec_pal_lock_gated(&m->unfair, &m->waiters);
}

void _swift_mutex_unlock(void *mutex) {
    exec_pal_mutex_t *m = (exec_pal_mutex_t *)mutex;
    if (__builtin_expect((m->flags & 1u) != 0, 0)) {
        os_unfair_lock_assert_owner(&m->unfair);
    }
    os_unfair_lock_unlock(&m->unfair);
}

ptrdiff_t _swift_mutex_tryLock(void *mutex) {
    exec_pal_mutex_t *m = (exec_pal_mutex_t *)mutex;
    return os_unfair_lock_trylock(&m->unfair) ? 1 : 0;
}

void _swift_mutexRecursive_init(void *mutex, unsigned long long flags) {
    (void)flags;
    exec_pal_recursive_mutex_t *m = (exec_pal_recursive_mutex_t *)mutex;
    m->unfair = (os_unfair_lock)OS_UNFAIR_LOCK_INIT;
    atomic_init(&m->waiters, 0);
    atomic_init(&m->owner, 0);
    m->depth = 0;
}

void _swift_mutexRecursive_destroy(void *mutex) { (void)mutex; }

void _swift_mutexRecursive_lock(void *mutex) {
    exec_pal_recursive_mutex_t *m = (exec_pal_recursive_mutex_t *)mutex;
    uintptr_t me = (uintptr_t)pthread_self();
    if (atomic_load_explicit(&m->owner, memory_order_relaxed) == me) {
        m->depth += 1;
        return;
    }
    exec_pal_lock_gated(&m->unfair, &m->waiters);
    atomic_store_explicit(&m->owner, me, memory_order_relaxed);
    m->depth = 1;
}

void _swift_mutexRecursive_unlock(void *mutex) {
    exec_pal_recursive_mutex_t *m = (exec_pal_recursive_mutex_t *)mutex;
    if (--m->depth == 0) {
        atomic_store_explicit(&m->owner, 0, memory_order_relaxed);
        os_unfair_lock_unlock(&m->unfair);
    }
}

extern int pthread_key_init_np(int, void (*)(void *));
enum { exec_swift_tls_base = 100, exec_swift_tls_count = 8 };

static inline pthread_key_t exec_pal_tls_key(ptrdiff_t key) {
    if (__builtin_expect(key < 0 || key >= exec_swift_tls_count, 0)) __builtin_trap();
    return (pthread_key_t)(exec_swift_tls_base + key);
}

void _swift_tls_init(ptrdiff_t key, void (*destructor)(void *)) {
    if (pthread_key_init_np((int)exec_pal_tls_key(key), destructor) != 0) __builtin_trap();
}

void *_swift_tls_get(ptrdiff_t key) {
    return pthread_getspecific(exec_pal_tls_key(key));
}

void _swift_tls_set(ptrdiff_t key, void *value) {
    if (pthread_setspecific(exec_pal_tls_key(key), value) != 0) __builtin_trap();
}

ptrdiff_t _swift_thread_isMain(void) {
    return pthread_main_np() != 0;
}

#endif

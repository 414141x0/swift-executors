// CExecutors/platform.c
// Threads and waiting.

#include "cexecutors.h"
#include <os/lock.h>
#include <os/os_sync_wait_on_address.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <stdatomic.h>
#include <sys/sysctl.h>
#include <time.h>

/// The scheduler, in Swift.
extern void exec_work(int32_t number);

static _Thread_local int32_t me = -1;
static struct { _Alignas(128) _Atomic uint32_t isWoken; } seats[exec_workers];

int32_t exec_me(void) { return me; }

static void *run(void *number) {
    me = (int32_t)(intptr_t)number;
    pthread_setname_np(me < 32 ? "Swift worker" : "Swift worker, slow lane");
    exec_work(me);
    return NULL;
}
bool exec_start(int32_t number, uint32_t qos) {
    pthread_t t;
    pthread_attr_t a;
    pthread_attr_init(&a);
    pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED);
    pthread_attr_setstacksize(&a, 1 << 20);
    pthread_attr_set_qos_class_np(&a, (qos_class_t)qos, 0);
    int r = pthread_create(&t, &a, run, (void *)(intptr_t)number);
    pthread_attr_destroy(&a);
    return r == 0;
}

uint64_t exec_now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

void exec_park(int32_t number, uint64_t time) {
    _Atomic uint32_t *w = &seats[number & (exec_workers - 1)].isWoken;
    while (atomic_exchange_explicit(w, 0, memory_order_acq_rel) == 0) {
        if (time == UINT64_MAX) { os_sync_wait_on_address(w, 0, 4, OS_SYNC_WAIT_ON_ADDRESS_NONE); continue; }
        uint64_t now = exec_now();
        if (now >= time) return;
        os_sync_wait_on_address_with_timeout(w, 0, 4, OS_SYNC_WAIT_ON_ADDRESS_NONE, OS_CLOCK_MACH_ABSOLUTE_TIME, time - now);
    }
}
void exec_unpark(int32_t number) {
    _Atomic uint32_t *w = &seats[number & (exec_workers - 1)].isWoken;
    atomic_store_explicit(w, 1, memory_order_release);
    os_sync_wake_by_address_any(w, 4, OS_SYNC_WAKE_BY_ADDRESS_NONE);
}

exec_cores exec_count_cores(void) {
    int32_t all = 0, fast = 0;
    size_t n = sizeof all;
    if (sysctlbyname("hw.logicalcpu", &all, &n, NULL, 0) != 0 || all < 1) all = 1;
    n = sizeof fast;
    if (sysctlbyname("hw.perflevel0.logicalcpu", &fast, &n, NULL, 0) != 0 || fast < 1) fast = all;
    return (exec_cores){all, fast};
}

// MARK: Jobs

/// The beginning of what the runtime calls a job. The two words are for whoever schedules it.
typedef struct job { void *object[2]; struct job *next; uint64_t time; uint32_t flags; } job;

uint8_t exec_priority(exec_job j) { return ((job *)j)->flags >> 8 & 255; }

static struct { _Alignas(128) os_unfair_lock lock; job *first, *last; } queues[exec_queues];

void exec_put(int32_t queue, exec_job n) {
    job *j = (job *)n;
    j->next = NULL;
    os_unfair_lock_lock(&queues[queue].lock);
    if (queues[queue].last) queues[queue].last->next = j; else queues[queue].first = j;
    queues[queue].last = j;
    os_unfair_lock_unlock(&queues[queue].lock);
}
exec_job exec_take(int32_t queue) {
    os_unfair_lock_lock(&queues[queue].lock);
    job *j = queues[queue].first;
    if (j && !(queues[queue].first = j->next)) queues[queue].last = NULL;
    os_unfair_lock_unlock(&queues[queue].lock);
    return (exec_job)j;
}

static os_unfair_lock laterLock = OS_UNFAIR_LOCK_INIT;
static job *later;
/// Only written with the lock.
static _Atomic uint64_t nextDue = UINT64_MAX;

void exec_put_later(exec_job n, uint64_t time) {
    job *j = (job *)n, **at = &later;
    j->time = time;
    os_unfair_lock_lock(&laterLock);
    while (*at && (*at)->time <= time) at = &(*at)->next;
    j->next = *at;
    *at = j;
    atomic_store(&nextDue, later->time);
    os_unfair_lock_unlock(&laterLock);
}
exec_job exec_take_due(uint64_t now) {
    job *j = NULL;
    os_unfair_lock_lock(&laterLock);
    if (later && later->time <= now) { j = later; later = j->next; }
    atomic_store(&nextDue, later ? later->time : UINT64_MAX);
    os_unfair_lock_unlock(&laterLock);
    return (exec_job)j;
}
uint64_t exec_next_due(void) { return atomic_load(&nextDue); }

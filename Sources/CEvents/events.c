// CEvents/events.c
// A queue of the kernel, and the thread that waits for it.

#include "events.h"
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <signal.h>
#include <stdlib.h>
#include <sys/event.h>
#include <sys/wait.h>
#include <unistd.h>

/// The loop, in Swift.
extern void ev_work(void);

static int queue = -1;
static const int16_t filters[] = {EVFILT_VNODE, EVFILT_SIGNAL, EVFILT_PROC, EVFILT_READ, EVFILT_WRITE};
/// What signals did before.
static struct sigaction before[NSIG];

static void *_Null_unspecified run(void *_Null_unspecified unused) {
    pthread_setname_np("Swift events");
    ev_work();
    return unused;
}
bool ev_start(void) {
    queue = kqueue();
    if (queue < 0) return false;
    fcntl(queue, F_SETFD, FD_CLOEXEC);
    pthread_t __single t;
    pthread_attr_t a;
    pthread_attr_init(&a);
    pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED);
    pthread_attr_set_qos_class_np(&a, QOS_CLASS_USER_INITIATED, 0);
    int r = pthread_create(&t, &a, run, NULL);
    pthread_attr_destroy(&a);
    return r == 0;
}

int32_t ev_open(const uint8_t *__counted_by(n) path, int32_t n) {
    char text[1025];
    if (n <= 0 || n >= (int32_t)sizeof text) return -1;
    for (int32_t i = 0; i < n; i++) {
        if (path[i] == 0) return -1;
        text[i] = (char)path[i];
    }
    text[n] = 0;
    return open(__unsafe_null_terminated_from_indexable(text, &text[n]), O_EVTONLY | O_CLOEXEC);
}

static bool change(int32_t kind, int32_t number, uint16_t flags, uint32_t what) {
    struct kevent64_s e;
    EV_SET64(&e, (uint64_t)number, filters[kind], flags, what, 0, 0, 0, 0);
    return kevent64(queue, &e, 1, NULL, 0, 0, NULL) == 0;
}
bool ev_add(int32_t kind, int32_t number, uint32_t changes) {
    if (kind < 0 || kind > ev_writable || number < 0) return false;
    if (kind == ev_signal) {
        struct sigaction ignored = {.sa_handler = SIG_IGN};
        if (number <= 0 || number >= NSIG || sigaction(number, &ignored, &before[number]) != 0) return false;
        if (change(kind, number, EV_ADD | EV_CLEAR, 0)) return true;
        sigaction(number, &before[number], NULL);
        return false;
    }
    // Only our own processes tell what they ended with.
    if (kind == ev_exit) return change(kind, number, EV_ADD | EV_CLEAR, NOTE_EXIT | NOTE_EXITSTATUS) || change(kind, number, EV_ADD | EV_CLEAR, NOTE_EXIT);
    return change(kind, number, EV_ADD | EV_CLEAR, kind == ev_file ? changes : 0);
}
void ev_remove(int32_t kind, int32_t number) {
    if (kind < 0 || kind > ev_writable || number < 0) return;
    change(kind, number, EV_DELETE, 0);
    if (kind == ev_file) close(number);
    if (kind == ev_signal && number > 0 && number < NSIG) sigaction(number, &before[number], NULL);
}

ev_event ev_next(void) {
    for (;;) {
        struct kevent64_s e;
        int n = kevent64(queue, NULL, 0, &e, 1, 0, NULL);
        if (n < 0 && errno != EINTR) abort();
        if (n != 1) continue;
        for (int32_t kind = 0; kind <= ev_writable; kind++) {
            if (filters[kind] != e.filter) continue;
            int64_t value = (int64_t)e.data;
            if (kind == ev_exit) { int s = (int)value; value = e.fflags & NOTE_EXITSTATUS ? WIFEXITED(s) ? WEXITSTATUS(s) : -WTERMSIG(s) : 0; }
            return (ev_event){kind, (int32_t)e.ident, kind == ev_file ? e.fflags : 0, value};
        }
    }
}

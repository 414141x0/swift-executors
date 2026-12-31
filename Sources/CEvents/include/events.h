// CEvents/events.h
// What the kernel tells about, as numbers.

#ifndef EVENTS_H
#define EVENTS_H

#include <lifetimebound.h>
#include <ptrcheck.h>
#include <stdbool.h>
#include <stdint.h>

/// What there is to watch.
enum { ev_file, ev_signal, ev_exit, ev_readable, ev_writable };

/// Starts the thread that calls `ev_work`. Returns whether that was possible.
bool ev_start(void);
/// Opens a file or folder only to watch it. Returns its number, or -1.
int32_t ev_open(const uint8_t *_Nonnull __counted_by(n) path __noescape, int32_t n);
/// - Parameter changes: For files, which of them are told of, as `ev_event` has them.
/// Returns whether the kernel will tell. Signals don't end the program from then on.
bool ev_add(int32_t kind, int32_t number, uint32_t changes);
/// The kernel tells no more. This closes files that `ev_open` has opened, and gives signals back their effect.
void ev_remove(int32_t kind, int32_t number);

typedef struct {
    int32_t kind, number;
    /// For files, what has happened.
    uint32_t changes;
    /// How many signals, how many bytes, or what a process ended with.
    int64_t value;
} ev_event;
/// Waits for the next thing to happen.
ev_event ev_next(void);

#endif

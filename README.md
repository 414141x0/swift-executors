# swift-executors

Runs Swift's tasks and actors on threads of its own: a scheduler in Swift, with a thin layer of C for threads and waiting. `async let`, task groups and actors are written as always.

```swift
import Executors

Executors.install()             // from now on, all new tasks run here
Executors.limit = 6             // how many may run at once
```

## Embedded Swift with all cores

Embedded Swift comes with a concurrency library that was built without threads. Whatever is written to run in parallel runs one after the other there, and with threads of one's own it crashes, as all of them share one "current task".

`Tools/runtime.sh` builds that library once more, with threads, from the sources of the very version of the compiler. With this package linked in place of `libswift_ConcurrencyDefaultExecutor.a`, tasks run on all cores, `Task.sleep` waits without a thread, and the main actor belongs to the main thread. No call is needed for that. `Mutex`, which the toolchain leaves out of `Synchronization` there, is back as well. `Tools/audit.sh` shows how to compile and link such a program, and runs one.

## How it works

- Each worker has a ring of jobs, and a place for the one that was made last, which it does next. Who has nothing to do takes half of what somebody else has. All of that are atomics, without a lock.
- What is in the place for the next job is only taken by others if it is still there a few microseconds later. So two actors that call each other stay on one core, and a child whose parent goes on working doesn't have to wait for it.
- One worker at most is woken for a new job, and none if somebody is looking already. Who finds something calls the next one. After about 20 µs without a job a worker sleeps, and an idle program uses no time at all. No more than a third of them look at the same time: if all did, the system would find no free core for a thread that has something to do.
- Tasks up to `.utility` have threads of their own, which the system mostly puts on slower cores. What is more urgent than `.high` goes first.

## How fast it is

On an M4 Pro with 12 cores, against the system's own executor. `swift run -c release ExecutorBench` measures it.

| | Here | The system's |
|---|---|---|
| Fork and join with `async let`, 1.6 million tasks | 68 ms | 591 ms |
| 100,000 tasks of 1 µs in a group | 62 ms | 68 ms |
| Two streams, there and back 100,000 times | 128 ms | 162 ms |
| Two actors, a million calls | 28 ms | 30 ms |
| 1,000 tasks of 100 µs in a group | 17 ms | 17 ms |
| A million empty tasks in one group | 560 ms | 446 ms |

In the last one, workers mostly wait for the lock of the group, which is a part of Swift's runtime. With `Executors.limit = 2` it takes 364 ms.

Loops over many numbers are faster still with [swift-parallel](https://github.com/414141x0/swift-parallel), which makes no task for each.

## What it doesn't do

- `install()` leaves the main actor and `Task.sleep` to the system in usual programs.
- There are no executors for single actors: in Swift 6.4 those need `unsafe`.
- It is for Apple's systems. Others need another `platform.c`.
- `Tools/runtime.sh` works for released versions of Swift from 6.4 on, for macOS on ARM.

There is no unsafe Swift in it. What pointers there are, to Swift's own jobs, stay in 250 lines of C.

MIT licence.

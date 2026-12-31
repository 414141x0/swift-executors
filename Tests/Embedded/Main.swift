// What only a program in Embedded Swift can show: that its tasks run on all cores, wait for their time, and that the main actor is one at a time.
import _Concurrency
import Darwin
import Events
import Executors
import Sync

@concurrent func tree(_ n: Int) async -> Int {
    if n < 2 { return n }
    async let a = tree(n - 1)
    let b = await tree(n - 2)
    return await a + b
}
func work(_ n: Int) -> UInt64 { var x: UInt64 = 88_172_645_463_325_252; for _ in 0..<n { x ^= x << 13; x ^= x >> 7; x ^= x << 17 }; return x }
actor Sum { var n = 0; func add() { let m = n; n = m + 1 } }
#if STOCK
// The library that comes with Swift 6.5 has threads, but no main actor.
let sum = Sum()
func up() async { await sum.add() }
func count() async -> Int { await sum.n }
#else
@MainActor var ups = 0
@MainActor func up() { let m = ups; ups = m + 1 }
@MainActor func count() async -> Int { ups }
#endif
let locked = Mutex(0), order = Mutex<[Int]>([])

let isDone = Atomic(false)

@main struct Main {
#if STOCK
    static func main() { Task { await run(); isDone.store(true, ordering: .releasing) }; while !isDone.load(ordering: .acquiring) {} }
#else
    static func main() async { await run() }
#endif
    static func run() async {
        let t = await tree(25)
        precondition(t == 75025)
        let s = Sum()
        await withDiscardingTaskGroup { g in for _ in 0..<100 { g.addTask { for _ in 0..<500 { await s.add(); await up(); locked.withLock { let m = $0; $0 = m + 1 } } } } }
        let n = await s.n, m = await count()
        precondition(n == 50_000 && m == 50_000 && locked.withLock { $0 } == 50_000)
        let x = await withTaskGroup(of: UInt64.self) { g in for i in 0..<64 { g.addTask { work(3_000_000 + i) } }; var x: UInt64 = 0; for await y in g { x ^= y }; return x }
        precondition(x != 0)
        // Who waits for a time doesn't need a thread for it.
        await withDiscardingTaskGroup { g in for i in 0..<200 { g.addTask { let whole = await Executors.sleep(nanoseconds: 1_000_000 * UInt64(i * 7 % 20)); precondition(whole); await up() } } }
        let all = await count()
        precondition(all == 50_200)
        // They go on in the order of their times, and who is cancelled goes on at once.
        let begin = Executors.monotonicNanoseconds
        await withTaskGroup(of: Void.self) { g in
            for i in [3, 1, 4, 0, 2] { g.addTask { _ = await Executors.sleep(nanoseconds: 20_000_000 + 20_000_000 * UInt64(i)); order.withLock { $0.append(i) } } }
        }
        precondition(order.withLock { $0 } == [0, 1, 2, 3, 4] && Executors.monotonicNanoseconds - begin >= 100_000_000)
        await withTaskGroup(of: Bool.self) { g in
            for i in 0..<10_000 { g.addTask { await Executors.sleep(seconds: 1000 + Double(i * 7919 % 10_000)) } }
            g.addTask { await Executors.sleep(nanoseconds: 30_000_000) }
            let first = await g.next()
            precondition(first == true)
            g.cancelAll()
            for await whole in g { precondition(!whole) }
        }
        precondition(Executors.monotonicNanoseconds - begin < 2_000_000_000)
        // What the kernel tells about gets here, too.
        let events = SystemEvents()
        precondition(events.add(.signal(SIGUSR1)) && events.add(.file("/")) && !events.add(.file("/not there")))
        kill(getpid(), SIGUSR1)
        let event = await events.next()
        precondition(event?.source == .signal(SIGUSR1) && event?.value == 1)
        let used = Executors.counts.done.count { $0 > 0 }
        precondition(used > 1, "Only one worker did everything")
        print("Embedded: right, with \(used) workers")
    }
}

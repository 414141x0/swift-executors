@testable import Executors
import Sync
import Testing

@Suite(.serialized) struct ExecutorsTests {
    init() { Executors.install() }

    @concurrent func tree(_ n: Int) async -> Int {
        if n < 2 { return n }
        async let a = tree(n - 1)
        let b = await tree(n - 2)
        return await a + b
    }
    @Test(arguments: [1, 3, 12]) func `nothing is lost, with one worker or with many`(_ limit: Int) async {
        Executors.limit = limit
        defer { Executors.limit = 64 }
        #expect(await tree(22) == 17711)
        for n in [1, 2, 7, 300, 5_000] {
            #expect(await withTaskGroup(of: Int.self) { g in for i in 0..<n { g.addTask { i } }; return await g.reduce(0, +) } == n * (n - 1) / 2)
        }
    }
    /// Whoever waits for a slow task makes it a fast one, and children are as urgent as their group. So this one is on its own.
    @Test func `tasks run on workers, slow ones on others`() async throws {
        actor Note { var who: Int?; func set(_ w: Int?) { who = w } }
        let slow = Note(), fast = await Task(priority: .userInitiated) { Executors.worker }.value
        Task(priority: .background) { let w = Executors.worker; await slow.set(w) }
        try await Task.sleep(for: .milliseconds(100))
        let who = await slow.who
        #expect(fast.map { $0 < 32 } == true && who.map { $0 >= 32 } == true)
    }
    /// A task that is made while its maker goes on working is done by somebody else.
    @Test func `nobody waits for who is busy`() async {
        let isDone = Atomic(false)
        await withDiscardingTaskGroup { g in
            g.addTask {
                async let other: Void = isDone.store(true, ordering: .releasing)
                let end = ContinuousClock.now + .seconds(5)
                while !isDone.load(ordering: .acquiring), ContinuousClock.now < end {}
                let was = isDone.load(ordering: .acquiring)
                #expect(was)
                await other
            }
        }
    }
    /// Two actors that call each other for ever may not keep the only worker for themselves.
    @Test func `everybody has a turn`() async {
        actor Side { var n = 0; func up() -> Int { n += 1; return n } }
        Executors.limit = 1
        defer { Executors.limit = 64 }
        let stop = Atomic(false), a = Side(), b = Side()
        await withDiscardingTaskGroup { g in
            for _ in 0..<4 { g.addTask { while !stop.load(ordering: .relaxed) { _ = await a.up(); _ = await b.up(); await Task.yield() } } }
            g.addTask { stop.store(true, ordering: .relaxed) }
        }
        let was = stop.load(ordering: .relaxed)
        #expect(was)
    }
    @Test func `an actor does one thing after the other`() async {
        actor Sum { var n = 0; func add() { let m = n; n = m + 1 } }
        let s = Sum()
        await withDiscardingTaskGroup { g in for _ in 0..<100 { g.addTask { for _ in 0..<500 { await s.add() } } } }
        #expect(await s.n == 50_000)
    }
    /// Who has nothing to do doesn't use any time.
    @Test func `workers sleep`() async throws {
        _ = await tree(15)
        try await Task.sleep(for: .milliseconds(50))
        let before = Executors.counts.wakes
        try await Task.sleep(for: .milliseconds(300))
        #expect(Executors.counts.wakes - before < 20)
    }
    @Test func `sleep completes and respects cancellation`() async {
        let t0 = Executors.monotonicNanoseconds
        let finished = await Executors.sleep(nanoseconds: 25_000_000)
        let elapsed = Executors.monotonicNanoseconds &- t0
        #expect(finished && elapsed >= 20_000_000)

        let task = Task { await Executors.sleep(seconds: 5.0) }
        _ = await Executors.sleep(nanoseconds: 10_000_000)
        task.cancel()
        let wasCompleted = await task.value
        #expect(!wasCompleted)
    }
    @Test func `timer queue fires deadlines in order and cancels cleanly`() async {
        let order = Mutex<[Int]>([])
        await withDiscardingTaskGroup { g in
            g.addTask {
                let ok = await TimerQueue.sleep(nanoseconds: 45_000_000)
                if ok { order.withLock { $0.append(2) } }
            }
            g.addTask {
                let ok = await TimerQueue.sleep(nanoseconds: 15_000_000)
                if ok { order.withLock { $0.append(1) } }
            }
        }
        #expect(order.withLock { $0 } == [1, 2])

        let cancelled = Task { await TimerQueue.sleep(nanoseconds: 5_000_000_000) }
        _ = await TimerQueue.sleep(nanoseconds: 10_000_000)
        cancelled.cancel()
        #expect(await cancelled.value == false)
    }
    @Test func `worker checkout isolates workers lazily, handles reentrancy, and aggregates`() async {
        struct UniqueCounter: ~Copyable {
            var count: Int = 0
        }
        let created = Atomic(0)
        let desk = WorkerCheckout {
            created.wrappingAdd(1, ordering: .relaxed)
            return UniqueCounter()
        }
        // Lazy: zero instances created before first checkout.
        #expect(created.load(ordering: .relaxed) == 0)

        await withDiscardingTaskGroup { g in
            for _ in 0..<16 {
                g.addTask {
                    for _ in 0..<500 {
                        desk.withResource { $0.count &+= 1 }
                    }
                }
            }
        }

        // Only workers that actually ran were initialized (strictly <= worker count, not 64 on <=16 core machines).
        let usedSlots = created.load(ordering: .relaxed)
        #expect(usedSlots >= 1 && usedSlots <= Executors.totalCores + 16)

        // Aggregate across all initialized slots.
        var total = 0
        desk.forEach { total &+= $0.count }
        #expect(total == 16 * 500)

        // Re-entrant checkout on the same worker never deadlocks (uses transparent fallback).
        let nested = await Task {
            desk.withResource { outer -> Int in
                outer.count &+= 1
                return desk.withResource { inner -> Int in
                    inner.count &+= 7
                    return inner.count
                }
            }
        }.value
        #expect(nested == 7)
    }
}

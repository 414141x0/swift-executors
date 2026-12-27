import Executors
import Synchronization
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
}

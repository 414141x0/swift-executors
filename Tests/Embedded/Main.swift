// What only a program in Embedded Swift can show: that its tasks run on all cores, wait for their time, and that the main actor is one at a time.
import _Concurrency
import Executors

@concurrent func tree(_ n: Int) async -> Int {
    if n < 2 { return n }
    async let a = tree(n - 1)
    let b = await tree(n - 2)
    return await a + b
}
func work(_ n: Int) -> UInt64 { var x: UInt64 = 88_172_645_463_325_252; for _ in 0..<n { x ^= x << 13; x ^= x >> 7; x ^= x << 17 }; return x }
actor Sum { var n = 0; func add() { let m = n; n = m + 1 } }
@MainActor var count = 0
@MainActor func up() { let m = count; count = m + 1 }

@main struct Main {
    static func main() async {
        let t = await tree(25)
        precondition(t == 75025)
        let s = Sum()
        await withDiscardingTaskGroup { g in for _ in 0..<100 { g.addTask { for _ in 0..<500 { await s.add(); await up() } } } }
        let n = await s.n, m = count
        precondition(n == 50_000 && m == 50_000)
        let x = await withTaskGroup(of: UInt64.self) { g in for i in 0..<64 { g.addTask { work(3_000_000 + i) } }; var x: UInt64 = 0; for await y in g { x ^= y }; return x }
        precondition(x != 0)
        // Who waits for a time doesn't need a thread for it.
        await withDiscardingTaskGroup { g in for i in 0..<200 { g.addTask { try? await Task.sleep(nanoseconds: 1_000_000 * UInt64(i % 20)); await up() } } }
        precondition(count == 50_200)
        let used = Executors.counts.done.count { $0 > 0 }
        precondition(used > 1, "Only one worker did everything")
        print("Embedded: right, with \(used) workers")
    }
}

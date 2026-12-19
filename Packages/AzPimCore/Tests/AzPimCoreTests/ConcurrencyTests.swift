@testable import AzPimCore
import Foundation
import Testing

@MainActor
struct ConcurrencyTests {
    actor Meter {
        private(set) var running = 0, peak = 0
        func enter() { running += 1; peak = max(peak, running) }
        func leave() { running -= 1 }
    }

    @Test func neverMoreThanTheLimitAndEveryResult() async {
        let meter = Meter()
        var seen: [Int] = []
        await BoundedTasks.run(Array(0..<20), limit: 4) { item in
            await meter.enter()
            try? await Task.sleep(for: .milliseconds(2))
            await meter.leave()
            return item * 2
        } receive: { item, output in
            #expect(output == item * 2)
            seen.append(item)
            return true
        }
        #expect(seen.sorted() == Array(0..<20))
        #expect(await meter.peak == 4)
        await BoundedTasks.run([Int](), limit: 0) { $0 } receive: { _, _ in Issue.record("no item"); return true }
    }

    @Test func stopsStartingWhenAsked() async {
        var count = 0
        await BoundedTasks.run(Array(0..<20), limit: 3) { $0 } receive: { _, _ in count += 1; return false }
        #expect(count == 3)
    }

    @Test func theGateRunsOneAtATimeInOrder() async {
        let gate = SerialGate()
        var log: [String] = []
        let tasks = (0..<3).map { index in
            Task { @MainActor in
                try? await gate.run {
                    log.append("in\(index)")
                    try await Task.sleep(for: .milliseconds(5))
                    log.append("out\(index)")
                    if index == 0 { throw CancellationError() }   // a failure hands over too
                }
            }
        }
        for task in tasks { await task.value }
        #expect(log == ["in0", "out0", "in1", "out1", "in2", "out2"])
    }
}

struct PolicyCacheTests {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    @Test func keptForADay() {
        let cache = PolicyCache()
        #expect(cache.needsRead("r", fetchedAt: nil, now: now))
        #expect(!cache.needsRead("r", fetchedAt: now.addingTimeInterval(-86_399), now: now))
        #expect(cache.needsRead("r", fetchedAt: now.addingTimeInterval(-86_400), now: now))
    }

    @Test func aFailureWaitsAnHourAThrottleItsDelay() {
        var cache = PolicyCache()
        cache.failed("r", error: PIMError.http(status: 404, code: nil, message: ""), now: now)
        #expect(!cache.needsRead("r", fetchedAt: nil, now: now.addingTimeInterval(3599)))
        #expect(cache.needsRead("r", fetchedAt: nil, now: now.addingTimeInterval(3600)))
        cache.failed("r", error: PIMError.throttled(retryAfter: 120), now: now)
        #expect(!cache.needsRead("r", fetchedAt: nil, now: now.addingTimeInterval(119)))
        #expect(cache.needsRead("r", fetchedAt: nil, now: now.addingTimeInterval(120)))
        cache.succeeded("r")
        #expect(cache.needsRead("r", fetchedAt: nil, now: now))
    }
}

private actor SleepLog {
    private(set) var waits: [Duration] = []
    func add(_ duration: Duration) { waits.append(duration) }
}

struct ThrottleTests {
    /// The pause Microsoft asks one request for holds the next ones of the same client too.
    @Test func aThrottledRequestHoldsTheNextOnes() async throws {
        let transport = FakeTransport([.init(status: 429, json: nil, headers: ["Retry-After": "20"]),
                                       .init(status: 200, json: [:]), .init(status: 200, json: [:])])
        let slept = SleepLog()
        let client = AuthorizedClient(transport: transport, sleep: { await slept.add($0) },
                                      token: { _ in AccessToken(value: "tok", expiresOn: .distantFuture) })
        _ = try await client.json("GET", URL(string: "https://x.test/1")!)
        _ = try await client.json("GET", URL(string: "https://x.test/2")!)
        let waits = await slept.waits
        #expect(waits.count > 1)   // its own, then the next request's (these waits last no time, so it asks again)
        #expect(waits.allSatisfy { $0 > .seconds(18) && $0 <= .seconds(20) })
    }
}

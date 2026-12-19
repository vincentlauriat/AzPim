import Foundation

/// Runs an operation over a list, a few at a time.
@MainActor
public enum BoundedTasks {
    /// At most `limit` operations at once; `receive` gets each result on the main actor as it arrives, and returns
    /// false to start no other one (those already running still report).
    public static func run<Item: Sendable, Output: Sendable>(
        _ items: [Item], limit: Int, operation: @escaping @Sendable (Item) async -> Output,
        receive: (Item, Output) -> Bool
    ) async {
        await withTaskGroup(of: (Int, Output).self) { group in
            var next = 0, goesOn = true
            func startOne() {
                guard goesOn, next < items.count else { return }
                let index = next, item = items[index]
                next += 1
                group.addTask { (index, await operation(item)) }
            }
            for _ in 0..<max(1, limit) { startOne() }
            while let (index, output) = await group.next() {
                if !receive(items[index], output) { goesOn = false }
                startOne()
            }
        }
    }
}

/// Runs operations one after the other, in the order asked: a sign-in window never opens over another one.
@MainActor
public final class SerialGate {
    private var isBusy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public func run<T>(_ operation: @MainActor () async throws -> T) async rethrows -> T {
        if isBusy {
            await withCheckedContinuation { waiting.append($0) }   // handed over busy
        } else {
            isBusy = true
        }
        defer {
            if waiting.isEmpty { isBusy = false } else { waiting.removeFirst().resume() }
        }
        return try await operation()
    }
}

/// The pause a service asked for (HTTP 429, `Retry-After`), shared by the requests of one client: the others wait too
/// instead of being refused in turn.
actor ThrottleGate {
    private var until = Date.distantPast

    func hold(_ seconds: TimeInterval) { until = max(until, Date.now.addingTimeInterval(seconds)) }
    func remaining() -> TimeInterval { max(0, until.timeIntervalSinceNow) }
}

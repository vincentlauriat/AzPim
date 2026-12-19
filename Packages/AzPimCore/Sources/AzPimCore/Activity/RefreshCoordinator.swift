import Foundation
import Observation

/// One refresh at a time. A refresh asked while one runs is not dropped (an action's result must show): however many are
/// asked, one more pass runs right after, as the user's when the user asked for one of them.
@MainActor
@Observable
public final class RefreshCoordinator {
    public private(set) var isRunning = false
    @ObservationIgnored private var isRequested = false
    @ObservationIgnored private var isRequestedByUser = false

    public init() {}

    /// Runs `pass` now, or leaves it to the refresh in progress and returns at once. `background` false: the user asked,
    /// so a sign-in window may open. Everything that ends a refresh belongs in `pass`: a request made during it counts.
    public func run(background: Bool, pass: (_ background: Bool) async -> Void) async {
        guard !isRunning else {
            isRequested = true
            if !background { isRequestedByUser = true }
            return
        }
        isRunning = true
        defer { isRunning = false }
        var background = background
        repeat {
            isRequested = false
            isRequestedByUser = false
            await pass(background)
            background = !isRequestedByUser
        } while isRequested
    }
}

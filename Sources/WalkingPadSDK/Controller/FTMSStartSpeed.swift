import Foundation
import os

/// A start request can receive its first running notification after another
/// command has superseded it. Cancel both the pending and scheduled speed.
final class FTMSStartSpeed: Sendable {
    private struct State {
        var pending: UInt16?
        var scheduled: Task<Void, Never>?
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    func replace(with speed: UInt16? = nil) {
        state.withLockUnchecked {
            $0.scheduled?.cancel()
            $0.scheduled = nil
            $0.pending = speed
        }
    }

    func scheduleIfPending(write: @escaping @MainActor @Sendable (UInt16) async -> Void) {
        state.withLockUnchecked {
            guard let speed = $0.pending else { return }
            $0.pending = nil
            $0.scheduled = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                await write(speed)
            }
        }
    }
}

import Foundation
import os

/// A start request can receive its first running notification after another
/// command has superseded it. Cancel both the pending and scheduled speed.
final class FTMSStartSpeed: Sendable {
    private struct State {
        var pending: UInt16?
        var scheduled: DispatchWorkItem?
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    func replace(with speed: UInt16? = nil) {
        state.withLockUnchecked {
            $0.scheduled?.cancel()
            $0.scheduled = nil
            $0.pending = speed
        }
    }

    func scheduleIfPending(requestControl: () -> Void, write: @escaping @Sendable (UInt16) -> Void) {
        state.withLockUnchecked {
            guard let speed = $0.pending else { return }
            $0.pending = nil
            requestControl()
            let item = DispatchWorkItem { write(speed) }
            $0.scheduled = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
        }
    }
}

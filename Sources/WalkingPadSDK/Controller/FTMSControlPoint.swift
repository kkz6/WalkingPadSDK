import Foundation
import os

/// One FTMS procedure may be in flight per connection. A GATT write
/// completion only acknowledges transport; the procedure result arrives on 2AD9.
@MainActor
final class FTMSControlPoint {
    private struct Request {
        let id: UUID
        let isCancelled: OSAllocatedUnfairLock<Bool>
        let command: [UInt8]
        let canRequestControl: Bool
        let write: @MainActor ([UInt8]) -> Void
        let result: CheckedContinuation<Bool, Never>
    }

    private var requests: [Request] = []
    private var opcode: UInt8?
    private var granted = false
    private var cancelled = false
    private var timeout: Task<Void, Never>?
    private var closed = false

    nonisolated init() {}

    func perform(_ command: [UInt8], canRequestControl: Bool, write: @escaping @MainActor ([UInt8]) -> Void) async -> Bool {
        guard !closed, !Task.isCancelled, !command.isEmpty, requests.count < 8 else { return false }
        let id = UUID()
        let cancellation = OSAllocatedUnfairLock(initialState: false)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { result in
                requests.append(Request(id: id, isCancelled: cancellation, command: command, canRequestControl: canRequestControl, write: write, result: result))
                if requests.count == 1 { begin() }
            }
        } onCancel: {
            cancellation.withLock { $0 = true }
            Task { @MainActor in self.cancel(id) }
        }
    }

    private func begin() {
        guard let request = requests.first else { return }
        guard !request.isCancelled.withLock({ $0 }), granted || request.canRequestControl else {
            finish(false)
            return
        }
        let bytes = granted ? request.command : FTMSCommand.requestControl()
        opcode = bytes[0]
        timeout?.cancel()
        timeout = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            finish(false)
        }
        request.write(bytes)
    }

    func receive(_ data: [UInt8]) {
        guard data.count >= 3, data[0] == 0x80, data[1] == opcode else { return }
        if data[2] == 0x05 { granted = false }
        if data[1] == 0, data[2] == 1 {
            granted = true
            if cancelled { finish(false) } else { begin() }
        } else {
            finish(data[2] == 1)
        }
    }

    // Some WalkingPads publish machine motion without a control-point
    // indication for Start/Stop. Use measured motion only for those commands.
    func observeMotion(running: Bool) {
        if (opcode == 0x07 && running) || (opcode == 0x08 && !running) {
            finish(true)
        }
    }

    func revoke(confirming command: [UInt8]? = nil) {
        let confirmed = command != nil && requests.first?.command == command && opcode == command?.first && !cancelled
        let confirmedID = confirmed ? requests.first?.id : nil
        granted = false
        let pending = requests
        requests.removeAll()
        timeout?.cancel()
        opcode = nil
        cancelled = false
        for request in pending { request.result.resume(returning: request.id == confirmedID) }
    }

    func close() {
        closed = true
        revoke()
    }

    private func cancel(_ id: UUID) {
        guard let index = requests.firstIndex(where: { $0.id == id }) else { return }
        if index == 0 {
            // Drain the outstanding indication before issuing the next opcode.
            cancelled = true
        } else {
            requests.remove(at: index).result.resume(returning: false)
        }
    }

    private func finish(_ success: Bool) {
        guard !requests.isEmpty else { return }
        timeout?.cancel()
        timeout = nil
        opcode = nil
        requests.removeFirst().result.resume(returning: success && !cancelled)
        cancelled = false
        begin()
    }
}

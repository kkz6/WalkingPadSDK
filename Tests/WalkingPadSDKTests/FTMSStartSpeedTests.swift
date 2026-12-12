import Foundation
import os
import Testing
@testable import WalkingPadSDK

struct FTMSStartSpeedTests {
    @Test func replacingScheduledSpeedDropsTheSupersededWrite() async throws {
        let startSpeed = FTMSStartSpeed()
        let writes = OSAllocatedUnfairLock(initialState: [UInt16]())
        let record: @Sendable (UInt16) -> Void = { value in
            writes.withLock { $0.append(value) }
        }
        var requests = 0
        startSpeed.replace(with: 200)
        startSpeed.scheduleIfPending { requests += 1 } write: { record($0) }
        startSpeed.replace(with: 300)
        startSpeed.scheduleIfPending { requests += 1 } write: { record($0) }
        startSpeed.scheduleIfPending { requests += 1 } write: { record($0) }
        try await Task.sleep(for: .milliseconds(600))
        #expect(requests == 2)
        #expect(writes.withLock { $0 } == [300])
    }
}

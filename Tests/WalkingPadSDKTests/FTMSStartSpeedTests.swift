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
        startSpeed.replace(with: 200)
        startSpeed.scheduleIfPending { record($0) }
        startSpeed.replace(with: 300)
        startSpeed.scheduleIfPending { record($0) }
        startSpeed.scheduleIfPending { record($0) }
        try await Task.sleep(for: .milliseconds(600))
        #expect(writes.withLock { $0 } == [300])
    }
}

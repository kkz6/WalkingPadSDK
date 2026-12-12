import Testing
@testable import WalkingPadSDK

@MainActor
struct FTMSControlPointTests {
    @Test func permissionAndProcedureHaveSeparateResults() async throws {
        let point = FTMSControlPoint()
        var writes: [[UInt8]] = []
        let start = Task { await point.perform([7], canRequestControl: true) { writes.append($0) } }
        try await Task.sleep(for: .milliseconds(20))
        #expect(writes == [[0]])
        point.receive([0x80, 0, 1])
        #expect(writes == [[0], [7]])
        let stop = Task { await point.perform([8, 1], canRequestControl: true) { writes.append($0) } }
        try await Task.sleep(for: .milliseconds(20))
        #expect(writes.count == 2)
        point.receive([0x80, 7, 1])
        #expect(await start.value)
        #expect(writes.last == [8, 1])
        point.receive([0x80, 8, 4])
        #expect(await stop.value == false)
    }

    @Test func explicitSpeedOnAMovingBeltRequestsPermissionWithoutStartingIt() async throws {
        let point = FTMSControlPoint()
        let command = FTMSCommand.setTargetSpeed(250)
        var writes: [[UInt8]] = []
        let speed = Task { await point.perform(command, canRequestControl: true) { writes.append($0) } }
        try await Task.sleep(for: .milliseconds(20))
        point.receive([0x80, 0, 1])
        #expect(writes == [FTMSCommand.requestControl(), command])
        point.receive([0x80, 2, 1])
        #expect(await speed.value)
    }

    @Test func deniedRequestNeverSendsMotionAndCloseDrainsWaitingRequests() async throws {
        let point = FTMSControlPoint()
        var writes: [[UInt8]] = []
        let start = Task { await point.perform([7], canRequestControl: true) { writes.append($0) } }
        try await Task.sleep(for: .milliseconds(20))
        point.receive([0x80, 0, 5])
        #expect(await start.value == false)
        #expect(writes == [[0]])
        let speed = await point.perform([2, 44, 1], canRequestControl: false) { writes.append($0) }
        #expect(!speed)
        let retry = Task { await point.perform([7], canRequestControl: true) { writes.append($0) } }
        try await Task.sleep(for: .milliseconds(20))
        point.close()
        #expect(await retry.value == false)
        point.receive([0x80, 0, 1])
        #expect(writes == [[0], [0]])
    }
}

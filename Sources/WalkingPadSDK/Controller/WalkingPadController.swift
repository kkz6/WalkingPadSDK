@preconcurrency import CoreBluetooth
import Foundation
import Observation
import os

private let logger = SDKLogger.make(category: "Controller")

@Observable
public final class WalkingPadController: @unchecked Sendable {
    public var connectionState: ConnectionState = .disconnected
    public var discoveredDevices: [WalkingPadDevice] = []
    public var currentStatus: TreadmillStatus?
    public var lastRecord: TreadmillLastRecord?
    public var deviceName: String?
    public var activeProtocol: DeviceProtocol?
    public var vendorSteps: Int = 0

    public var connectedDeviceID: UUID? { connection.connectedDeviceID }
    public var onMachineEvent: ((FTMSMachineEvent) -> Void)?
    public var onStatusUpdate: ((TreadmillStatus) -> Void)?
    public var onConnectionStateChange: ((ConnectionState) -> Void)?

    /// Optional calorie calculator — set a UserProfile to enable ACSM-based calorie tracking
    public var calorieCalculator: CalorieCalculator?

    /// Accumulated ACSM-calculated calories for the current session
    public private(set) var calculatedCalories: Double = 0.0

    private let scanner: WalkingPadScanner
    private let connection: WalkingPadConnection
    private var sleepTask: Task<Void, Never>?
    private var handshakeTask: Task<Void, Never>?
    private var pollingTask: Task<Void, Never>?
    private var lastCommandTime: ContinuousClock.Instant?
    private var controlPoint = FTMSControlPoint()
    private var treadmillRecord = FTMSTreadmillRecord()
    private let startSpeed = FTMSStartSpeed()
    private var lastCalorieTimestamp: Date?

    public init() {
        scanner = WalkingPadScanner()
        connection = WalkingPadConnection(scanner: scanner)
        scanner.delegate = self
        connection.delegate = self
        logger.info("WalkingPadController initialized")
    }

    // MARK: - Scanning

    public func startScanning() {
        logger.info("Controller: startScanning")
        discoveredDevices = []
        connectionState = .scanning
        scanner.startScanning()
    }

    public func stopScanning() {
        logger.info("Controller: stopScanning")
        scanner.stopScanning()
        discoveredDevices = []
        if connectionState == .scanning {
            connectionState = .disconnected
        }
    }

    // MARK: - Connection

    public func connect(to device: WalkingPadDevice) {
        logger.info("Controller: connecting to \(device.name)")
        deviceName = device.name
        startSpeed.replace()
        calculatedCalories = 0
        lastCalorieTimestamp = nil
        connection.connect(to: device)
    }

    public func disconnect() {
        logger.info("Controller: disconnecting")
        stopPolling()
        connection.unsubscribeAll()
        connection.disconnect()
        deviceName = nil
        currentStatus = nil
        activeProtocol = nil
        startSpeed.replace()
        vendorSteps = 0
        lastCalorieTimestamp = nil
    }

    /// Reset accumulated calculated calories for a new session
    public func resetCalculatedCalories() {
        calculatedCalories = 0
        lastCalorieTimestamp = nil
    }

    // MARK: - Controls

    public func startBelt() async {
        _ = await startBelt(atSpeed: 10)
    }

    /// Start at the speed selected for this request, in tenths of km/h.
    @MainActor public func startBelt(atSpeed kmhTenths: Int) async -> Bool {
        guard !Task.isCancelled, connectionState == .ready else { return false }
        let speed = max(1, min(60, kmhTenths))
        let session = controlPoint
        switch activeProtocol {
        case .ftms:
            let accepted = await performFTMS(FTMSCommand.startOrResume(), canRequestControl: true)
            guard accepted, !Task.isCancelled, session === controlPoint else { return false }
            startSpeed.replace(with: UInt16(speed * 10))
            if currentStatus?.beltState == .running { applyStartSpeedWhenMoving() }
        case .legacy:
            await sendCommand(WalkingPadCommand.startBelt())
            guard !Task.isCancelled, session === controlPoint else { return false }
            await sendCommand(WalkingPadCommand.changeSpeed(speed))
        case nil:
            return false
        }
        return !Task.isCancelled && session === controlPoint
    }

    public func stopBelt() async {
        _ = await stopBeltConfirmed()
    }

    @MainActor public func stopBeltConfirmed() async -> Bool {
        guard !Task.isCancelled, connectionState == .ready else { return false }
        startSpeed.replace()
        switch activeProtocol {
        case .ftms:
            return await performFTMS(FTMSCommand.stop(), canRequestControl: true)
        case .legacy:
            await sendCommand(WalkingPadCommand.stopBelt())
            // Legacy writes have no procedure acknowledgement.
            return false
        case nil:
            return false
        }
    }

    @MainActor public func pauseBelt() async {
        guard !Task.isCancelled, connectionState == .ready else { return }
        startSpeed.replace()
        switch activeProtocol {
        case .ftms:
            _ = await performFTMS(FTMSCommand.pause(), canRequestControl: true)
        case .legacy:
            await sendCommand(WalkingPadCommand.changeSpeed(0))
        case nil:
            break
        }
    }

    /// Speed in tenths of km/h (e.g. 30 = 3.0 km/h). A speed adjustment
    /// never sends Start. A client joining a moving belt may request control.
    @MainActor public func setSpeed(_ kmhTenths: Int) async {
        guard !Task.isCancelled, connectionState == .ready else { return }
        let speed = max(0, min(60, kmhTenths))
        startSpeed.replace()
        switch activeProtocol {
        case .ftms:
            guard currentStatus?.beltState == .running else { return }
            _ = await performFTMS(FTMSCommand.setTargetSpeed(UInt16(speed * 10)), canRequestControl: true)
        case .legacy:
            await sendCommand(WalkingPadCommand.changeSpeed(speed))
        case nil:
            break
        }
    }

    // All production CoreBluetooth delegates run on the main queue. Preserve
    // their order relative to main-actor control writes and telemetry consumers.
    private func updateControlPoint(_ update: @escaping @MainActor @Sendable (FTMSControlPoint) -> Void) {
        let point = controlPoint
        if Thread.isMainThread {
            MainActor.assumeIsolated { update(point) }
        } else {
            DispatchQueue.main.async { update(point) }
        }
    }

    @MainActor private func performFTMS(_ command: [UInt8], canRequestControl: Bool) async -> Bool {
        let point = controlPoint
        return await point.perform(command, canRequestControl: canRequestControl) { [weak self, weak point] bytes in
            guard let self, self.controlPoint === point, self.connectionState == .ready else { return }
            self.connection.write(bytes)
        }
    }

    private func applyStartSpeedWhenMoving() {
        let point = controlPoint
        startSpeed.scheduleIfPending { [weak self] speed in
            guard let self, point === self.controlPoint, self.currentStatus?.beltState == .running else { return }
            _ = await self.performFTMS(FTMSCommand.setTargetSpeed(speed), canRequestControl: false)
        }
    }

    public func sleepDevice() {
        logger.info("Controller: sleepDevice")
        guard connection.hasKingSmithService else {
            logger.warning("Controller: No KS service — cannot sleep")
            return
        }
        sleepTask?.cancel()
        connection.writeKS(KSCommand.initDevice())
        let point = controlPoint
        sleepTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, point === controlPoint else { return }
            connection.writeKS(KSCommand.sleep())
        }
    }

    public func wakeDevice() {
        logger.info("Controller: wakeDevice")
        sleepTask?.cancel()
        connection.writeKS(KSCommand.wake())
    }

    public func switchMode(_ mode: TreadmillMode) async {
        logger.info("Controller: switchMode \(String(describing: mode))")
        if activeProtocol == .legacy {
            await sendCommand(WalkingPadCommand.switchMode(mode))
        }
    }

    // MARK: - Status Polling

    public func startPolling(interval: TimeInterval = 1.0) {
        stopPolling()
        if activeProtocol == .ftms {
            logger.info("Controller: FTMS — data via notifications, polling vendor steps only")
            // For FTMS, only poll vendor characteristics for step count
            if connection.hasVendorWriteChars {
                pollingTask = Task { [weak self] in
                    while !Task.isCancelled {
                        guard let self else { return }
                        self.queryVendorSteps()
                        try? await Task.sleep(for: .seconds(interval))
                    }
                }
            }
            return
        }
        logger.info("Controller: starting polling every \(interval)s")
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.askStats()
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    public func stopPolling() {
        pollingTask?.cancel()
        pollingTask = nil
    }

    public func askStats() async {
        guard activeProtocol == .legacy else { return }
        await sendCommand(WalkingPadCommand.askStats())
    }

    public func askHistory() async {
        guard activeProtocol == .legacy else { return }
        await sendCommand(WalkingPadCommand.askHistory())
    }

    // MARK: - Preferences (legacy only)

    public func setMaxSpeed(_ kmhTenths: Int) async {
        guard activeProtocol == .legacy else { return }
        await sendCommand(WalkingPadCommand.setMaxSpeed(kmhTenths))
    }

    public func setStartSpeed(_ kmhTenths: Int) async {
        guard activeProtocol == .legacy else { return }
        await sendCommand(WalkingPadCommand.setStartSpeed(kmhTenths))
    }

    public func setSensitivity(_ level: SensitivityLevel) async {
        guard activeProtocol == .legacy else { return }
        await sendCommand(WalkingPadCommand.setSensitivity(level))
    }

    public func setChildLock(_ enabled: Bool) async {
        guard activeProtocol == .legacy else { return }
        await sendCommand(WalkingPadCommand.setChildLock(enabled))
    }

    public func setUnitsToMiles(_ enabled: Bool) async {
        guard activeProtocol == .legacy else { return }
        await sendCommand(WalkingPadCommand.setUnitsMiles(enabled))
    }

    // MARK: - Private: KS Handshake

    private func sendKSHandshake() {
        guard connection.hasKingSmithService else {
            logger.info("Controller: No KingSmith service found, skipping handshake")
            return
        }
        // FTMS mode: skip legacy handshake — KS service is only needed for sleep/wake
        if activeProtocol == .ftms {
            logger.info("Controller: FTMS mode — skipping KS handshake (sleep/wake still available)")
            return
        }
        logger.info("Controller: Sending KS init handshake")
        handshakeTask?.cancel()
        let point = controlPoint
        handshakeTask = Task { @MainActor in
            let commands = [KSCommand.initDevice(), KSCommand.initTimestamp(), KSCommand.queryStatus(), KSCommand.queryConfig()]
            for command in commands {
                guard !Task.isCancelled, point === controlPoint else { return }
                connection.writeKS(command)
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    // MARK: - Private: Vendor Step Queries

    private func queryVendorSteps() {
        connection.writeVendor(FTMSCommand.vendorStepQuery())
    }

    // MARK: - Private: Calorie Accumulation

    private func accumulateCalories(speedKmh: Double) {
        guard let calculator = calorieCalculator, speedKmh > 0.5 else {
            lastCalorieTimestamp = nil
            return
        }

        let now = Date()
        if let lastTs = lastCalorieTimestamp {
            let dt = now.timeIntervalSince(lastTs)
            if dt > 0 && dt < 5 {
                calculatedCalories += calculator.calories(atSpeedKmh: speedKmh, forSeconds: dt)
            }
        }
        lastCalorieTimestamp = now
    }

    // MARK: - Private: Command Dispatch

    @MainActor private func sendCommand(_ cmd: [UInt8]) async {
        let session = controlPoint
        while let lastTime = lastCommandTime {
            let deadline = lastTime + .seconds(WalkingPadConstants.minCommandSpacing)
            guard deadline > .now else { break }
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
        }
        guard !Task.isCancelled, activeProtocol == .legacy, connectionState == .ready,
              session === controlPoint else { return }
        connection.write(cmd)
        lastCommandTime = .now
    }
}

// MARK: - WalkingPadScannerDelegate

extension WalkingPadController: WalkingPadScannerDelegate {
    public func scannerDidDiscover(_ device: WalkingPadDevice) {
        logger.info("Controller: discovered device '\(device.name)' (\(device.id))")
        if !discoveredDevices.contains(where: { $0.id == device.id }) {
            discoveredDevices.append(device)
        }
    }

    public func scannerBluetoothStateChanged(_ state: CBManagerState) {
        logger.info("Controller: bluetooth state = \(state.rawValue)")
        if state == .poweredOn && connectionState == .scanning {
            scanner.startScanning()
        }
    }
}

// MARK: - WalkingPadConnectionDelegate

extension WalkingPadController: WalkingPadConnectionDelegate {
    public func connectionStateChanged(_ state: ConnectionState) {
        logger.info("Controller: connection state -> \(String(describing: state))")
        if state == .disconnected || state == .connecting {
            sleepTask?.cancel()
            handshakeTask?.cancel()
            let oldPoint = controlPoint
            controlPoint = FTMSControlPoint()
            Task { @MainActor in oldPoint.close() }
            startSpeed.replace()
            stopPolling()
            treadmillRecord = FTMSTreadmillRecord()
            vendorSteps = 0
            currentStatus = nil
            activeProtocol = nil
        }
        connectionState = state
        onConnectionStateChange?(state)
    }

    public func connectionDidBecomeReady(protocol deviceProtocol: DeviceProtocol) {
        scanner.stopScanning()
        activeProtocol = deviceProtocol
        logger.info("Controller: device protocol = \(String(describing: deviceProtocol))")
        sendKSHandshake()
        startPolling()
    }

    public func connectionDidReceiveData(_ data: [UInt8]) {
        if activeProtocol == .ftms {
            if let status = treadmillRecord.receive(data) {
                logger.debug("Controller: FTMS — speed=\(status.speed), belt=\(String(describing: status.beltState))")

                updateControlPoint { $0.observeMotion(running: status.beltState == .running) }
                if status.beltState == .running { applyStartSpeedWhenMoving() }

                // Merge vendor steps into status if available
                var enrichedStatus = status
                if vendorSteps > 0 {
                    enrichedStatus = TreadmillStatus(
                        raw: status.raw,
                        beltState: status.beltState,
                        speed: status.speed,
                        mode: status.mode,
                        time: status.time,
                        distance: status.distance,
                        calories: status.calories,
                        appSpeed: status.appSpeed,
                        controllerButton: status.controllerButton,
                        timestamp: status.timestamp,
                        steps: vendorSteps,
                        avgSpeed: status.avgSpeed,
                        hasElapsedTime: status.hasElapsedTime,
                        hasDistance: status.hasDistance,
                        hasCalories: status.hasCalories
                    )
                }

                // Accumulate ACSM calories
                accumulateCalories(speedKmh: enrichedStatus.speedKmh)

                currentStatus = enrichedStatus
                onStatusUpdate?(enrichedStatus)
            }
            return
        }

        // Legacy F7 parser
        if let status = WalkingPadParser.parseStatus(data) {
            logger.debug("Controller: F7 — speed=\(status.speed), belt=\(String(describing: status.beltState))")
            accumulateCalories(speedKmh: status.speedKmh)
            currentStatus = status
            onStatusUpdate?(status)
        } else if let record = WalkingPadParser.parseLastRecord(data) {
            logger.debug("Controller: parsed last record")
            lastRecord = record
        }
    }

    public func connectionDidReceiveControlResponse(_ data: [UInt8]) {
        updateControlPoint { $0.receive(data) }
    }

    public func connectionDidReceiveFTMSStatus(_ data: [UInt8]) {
        if let event = FTMSParser.parseMachineStatus(data) {
            logger.info("Controller: FTMS event = \(String(describing: event))")
            switch event {
            case .stoppedByUser:
                startSpeed.replace()
                updateControlPoint { $0.revoke(confirming: FTMSCommand.stop()) }
            case .pausedByUser:
                startSpeed.replace()
                updateControlPoint { $0.revoke(confirming: FTMSCommand.pause()) }
            case .controlPermissionLost:
                startSpeed.replace()
                updateControlPoint { $0.revoke() }
            default:
                break
            }
            onMachineEvent?(event)
        }
    }

    public func connectionDidReceiveVendorData(_ data: [UInt8]) {
        if let steps = FTMSParser.parseVendorStepCount(data) {
            logger.debug("Controller: vendor steps = \(steps)")
            vendorSteps = steps
        }
    }

    public func connectionDidFailWithError(_ error: Error) {
        logger.error("Controller: connection error — \(error.localizedDescription)")
    }
}

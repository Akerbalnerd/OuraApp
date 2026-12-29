import CoreBluetooth
import Observation

/// The connection to Brilliant Labs Frame. Shows one page at a time and reports taps.
///
/// The Rust core makes the programs that draw a page. This sends them one by one, always waiting
/// for the answer to the last.
@MainActor @Observable
final class FrameGlasses: NSObject {
    enum State {
        case off, searching, preparing, connected
        /// Out of reach. iOS connects again as soon as they are back.
        case lost
    }

    private(set) var state = State.off
    /// What the glasses show, or would show when they are connected.
    private(set) var page = blank
    private(set) var problem: String?

    /// Pretends that glasses are there.
    @ObservationIgnored var isSimulated = false
    @ObservationIgnored var onTap: (() -> Void)?

    static let blank = FramePage(texts: [], blocks: [])
    private static let service = CBUUID(string: "7A230001-5475-A6A4-654C-8431F6AD49C4")
    private static let writeCharacteristic = CBUUID(string: "7A230002-5475-A6A4-654C-8431F6AD49C4")
    private static let notifyCharacteristic = CBUUID(string: "7A230003-5475-A6A4-654C-8431F6AD49C4")
    /// Ends the program that runs on the glasses, so they listen to this app.
    private static let interrupt = Data([0x03])
    /// Starts the glasses' own program again.
    private static let restart = Data([0x04])

    // Calls back on the main queue.
    @ObservationIgnored private lazy var central = CBCentralManager(delegate: self, queue: nil)
    @ObservationIgnored private var peripheral: CBPeripheral?
    @ObservationIgnored private var writer: CBCharacteristic?
    @ObservationIgnored private var programs: [String] = []
    /// The page whose programs were sent last.
    @ObservationIgnored private var sentPage: FramePage?
    @ObservationIgnored private var isWaiting = false
    @ObservationIgnored private var isInterrupting = false
    @ObservationIgnored private var programCount = 0
    @ObservationIgnored private var search: Task<Void, Never>?
    @ObservationIgnored private var retries = 0

    func connect() {
        guard state == .off else { return }
        problem = nil
        if isSimulated {
            state = .connected
            return
        }
        state = .searching
        search = Task {
            try? await Task.sleep(for: .seconds(60))
            guard !Task.isCancelled, state == .searching || state == .preparing else { return }
            fail("No Frame found. Take the glasses off their charger, keep them close, and close other apps that use them. If they were paired with another phone, unpair them there first.")
        }
        begin()
    }

    func disconnect() {
        guard state != .off else { return }
        search?.cancel()
        let wasReady = state == .connected
        state = .off
        guard let peripheral else {
            if !isSimulated, central.state == .poweredOn { central.stopScan() }
            return
        }
        self.peripheral = nil
        if wasReady { write(Self.restart, to: peripheral) }
        writer = nil
        Task {
            // Time for the last write to leave.
            try? await Task.sleep(for: .milliseconds(300))
            central.cancelPeripheralConnection(peripheral)
        }
    }

    /// Replaces what is on the display. A page that was not sent yet is skipped.
    func show(_ page: FramePage) {
        self.page = page
        sendNext()
    }

    private func fail(_ message: String) {
        disconnect()
        problem = message
    }

    private func begin() {
        guard state == .searching, peripheral == nil else { return }
        switch central.state {
        case .poweredOn:
            if let connected = central.retrieveConnectedPeripherals(withServices: [Self.service]).first {
                open(connected)
            } else {
                central.scanForPeripherals(withServices: [Self.service])
            }
        case .poweredOff: fail("Bluetooth is off. Turn it on to reach your glasses.")
        case .unauthorized, .unsupported: fail("This app may not use Bluetooth. You can allow it in Settings.")
        default: break
        }
    }

    private func open(_ peripheral: CBPeripheral) {
        central.stopScan()
        self.peripheral = peripheral
        peripheral.delegate = self
        retries = 0
        central.connect(peripheral)
    }

    private func prepare() {
        guard let peripheral else { return }
        state = .preparing
        sentPage = nil
        programs = []
        isWaiting = true
        isInterrupting = true
        programCount += 1
        write(Self.interrupt, to: peripheral)
        Task {
            // The program that was running still says that it was interrupted.
            try? await Task.sleep(for: .milliseconds(500))
            isInterrupting = false
            guard state == .preparing else { return }
            programs = frameSetup(maxLength: packetLength)
            isWaiting = false
            sendNext()
        }
    }

    private var packetLength: UInt32 {
        // The other kind of write reports a length that only works in several parts.
        UInt32(min(244, max(80, peripheral?.maximumWriteValueLength(for: .withoutResponse) ?? 0)))
    }

    private func sendNext() {
        guard state == .connected || state == .preparing, !isWaiting, let peripheral else { return }
        if programs.isEmpty {
            if state == .preparing {
                state = .connected
                search?.cancel()
            }
            guard page != sentPage else { return }
            sentPage = page
            programs = framePrograms(page: page, maxLength: packetLength)
        }
        isWaiting = true
        programCount += 1
        let number = programCount
        write(Data(programs.removeFirst().utf8), to: peripheral)
        Task {
            try? await Task.sleep(for: .seconds(3))
            // No answer. Go on, so that one lost packet does not stop everything.
            if isWaiting, number == programCount { answered() }
        }
    }

    private func answered() {
        isWaiting = false
        sendNext()
    }

    private func write(_ data: Data, to peripheral: CBPeripheral) {
        guard let writer, peripheral.state == .connected else { return }
        peripheral.writeValue(
            data, for: writer, type: writer.properties.contains(.write) ? .withResponse : .withoutResponse)
    }

    private func received(_ data: Data) {
        if isFrameTap(notification: data) {
            onTap?()
            return
        }
        guard isWaiting, !isInterrupting else { return }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        // Anything else is an error message, after which the program has ended too.
        if text != frameDone() { problem = "The glasses reported an error: \(text)" }
        answered()
    }
}

extension FrameGlasses: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            if central.state != .poweredOn, state == .connected || state == .preparing || state == .lost {
                peripheral = nil
                writer = nil
                state = .searching
            }
            begin()
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any], rssi RSSI: NSNumber
    ) {
        MainActor.assumeIsolated {
            if state == .searching, self.peripheral == nil { open(peripheral) }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated {
            guard peripheral == self.peripheral else { return }
            peripheral.discoverServices([Self.service])
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?
    ) {
        MainActor.assumeIsolated {
            guard peripheral == self.peripheral else { return }
            fail("The glasses did not connect. \(error?.localizedDescription ?? "")")
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?
    ) {
        MainActor.assumeIsolated {
            guard peripheral == self.peripheral else { return }
            if (error as? CBError)?.code == .peerRemovedPairingInformation {
                fail("The glasses were paired with something else since. Forget them in Settings › Bluetooth and try again.")
                return
            }
            writer = nil
            programs = []
            isWaiting = false
            if state == .connected { state = .lost }
            central.connect(peripheral)
        }
    }
}

extension FrameGlasses: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated {
            guard let service = peripheral.services?.first(where: { $0.uuid == Self.service }) else {
                return fail("The glasses did not answer as expected.")
            }
            peripheral.discoverCharacteristics([Self.writeCharacteristic, Self.notifyCharacteristic], for: service)
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?
    ) {
        MainActor.assumeIsolated {
            let all = service.characteristics ?? []
            writer = all.first { $0.uuid == Self.writeCharacteristic }
            guard writer != nil, let reader = all.first(where: { $0.uuid == Self.notifyCharacteristic }) else {
                return fail("The glasses did not answer as expected.")
            }
            peripheral.setNotifyValue(true, for: reader)
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?
    ) {
        MainActor.assumeIsolated {
            guard peripheral == self.peripheral else { return }
            guard let error else { return prepare() }
            // iOS reports this until the person has agreed to pair.
            let code = (error as? CBATTError)?.code
            retries += 1
            guard code == .insufficientEncryption || code == .insufficientAuthentication, retries <= 40 else {
                return fail("iOS could not pair with the glasses. Unpair them from other phones and try again.")
            }
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                if peripheral == self.peripheral, peripheral.state == .connected {
                    peripheral.setNotifyValue(true, for: characteristic)
                }
            }
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?
    ) {
        MainActor.assumeIsolated {
            if peripheral == self.peripheral, let value = characteristic.value { received(value) }
        }
    }
}

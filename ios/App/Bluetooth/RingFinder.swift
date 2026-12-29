import CoreBluetooth
import Foundation

enum RingError: LocalizedError {
    case bluetoothOff
    case bluetoothDenied
    case notFound
    case notReady(String)
    case pairingRefused
    case busy

    var errorDescription: String? {
        switch self {
        case .bluetoothOff:
            "Bluetooth is off. Turn it on to reach your ring."
        case .bluetoothDenied:
            "This app may not use Bluetooth. You can allow it in Settings."
        case .notFound:
            "No ring found. Put it on its charger next to your iPhone, and close the Oura app: a ring talks to one app at a time."
        case .notReady(let reason):
            "The ring did not finish connecting. \(reason)"
        case .pairingRefused:
            "iOS could not pair with the ring. If it was paired before, open Settings › Bluetooth, forget the ring there, and try again."
        case .busy:
            "The app is already connecting to a ring."
        }
    }
}

/// Finds a ring and connects to it.
///
/// All state is touched on `queue` only, which is also where CoreBluetooth calls back.
final class RingFinder: NSObject, @unchecked Sendable {
    static let service = CBUUID(string: "98ED0001-A541-11E4-B6A0-0002A5D5C51B")
    static let writeCharacteristic = CBUUID(string: "98ED0002-A541-11E4-B6A0-0002A5D5C51B")

    private let queue = DispatchQueue(label: "ring.bluetooth")
    private lazy var central = CBCentralManager(delegate: self, queue: queue)

    /// A connection being made. It ends in exactly one call of `finish`.
    private struct Attempt {
        let id = UUID()
        let known: UUID?
        let start: Date
        let done: (Result<RingConnection, Error>) -> Void
        var peripheral: CBPeripheral?
        var connection: RingConnection?
    }

    private var attempt: Attempt?
    private var current: RingConnection?

    /// Connect to the ring iOS knows as `known`, or to the first ring that shows up.
    ///
    /// With a `start` in the future, iOS holds the connection back until then and wakes the app
    /// for it. The timeout counts from there.
    func connect(known: UUID?, start: Date = .now, timeout: TimeInterval) async throws -> RingConnection {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard attempt == nil else {
                    continuation.resume(throwing: RingError.busy)
                    return
                }
                let new = Attempt(known: known, start: start) { continuation.resume(with: $0) }
                attempt = new
                // By the clock on the wall: the other kind stands still while the iPhone sleeps.
                let wait = max(0, start.timeIntervalSinceNow) + timeout
                queue.asyncAfter(wallDeadline: .now() + wait) { [weak self] in
                    guard let self, let attempt = self.attempt, attempt.id == new.id else { return }
                    let found = attempt.peripheral?.state == .connected
                    self.finish(.failure(
                        found ? RingError.notReady("Keep it on its charger and try again.") : RingError.notFound
                    ))
                }
                begin()
            }
        }
    }

    /// Give up a connection that iOS is still holding back, so the ring is free for others.
    func stopWaiting() {
        queue.async { [self] in
            if let attempt, attempt.start > .now, attempt.connection == nil {
                finish(.failure(CancellationError()))
            }
        }
    }

    func disconnect() {
        queue.async { [self] in
            if let peripheral = current?.peripheral { central.cancelPeripheralConnection(peripheral) }
        }
    }

    private func begin() {
        guard let attempt, attempt.peripheral == nil else { return }
        guard central.state == .poweredOn else { return stateProblem() }
        if let known = attempt.known,
           let peripheral = central.retrievePeripherals(withIdentifiers: [known]).first {
            open(peripheral)
        } else {
            search()
        }
    }

    private func search() {
        // A ring that is still connected to iOS does not advertise.
        if let peripheral = central.retrieveConnectedPeripherals(withServices: [Self.service]).first {
            open(peripheral)
        } else {
            central.scanForPeripherals(withServices: [Self.service])
        }
    }

    /// `.unknown` and `.resetting` pass by themselves; the state callback then begins again.
    private func stateProblem() {
        switch central.state {
        case .poweredOff: finish(.failure(RingError.bluetoothOff))
        case .unauthorized, .unsupported: finish(.failure(RingError.bluetoothDenied))
        default: break
        }
    }

    private func open(_ peripheral: CBPeripheral) {
        central.stopScan()
        attempt?.peripheral = peripheral
        let delay = attempt?.start.timeIntervalSinceNow ?? 0
        central.connect(
            peripheral, options: delay > 1 ? [CBConnectPeripheralOptionStartDelayKey: Int(delay) as NSNumber] : nil)
    }

    private func finish(_ result: Result<RingConnection, Error>) {
        guard let attempt else { return }
        self.attempt = nil
        if central.state == .poweredOn { central.stopScan() }
        switch result {
        case .success(let connection):
            current = connection
        case .failure:
            if let peripheral = attempt.peripheral, central.state == .poweredOn {
                central.cancelPeripheralConnection(peripheral)
            }
        }
        attempt.done(result)
    }
}

extension RingFinder: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state != .poweredOn {
            current?.closed()
            current = nil
        }
        begin()
    }

    func centralManager(
        _ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any], rssi RSSI: NSNumber
    ) {
        guard attempt?.peripheral == nil else { return }
        open(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard attempt?.peripheral == peripheral else { return }
        let connection = RingConnection(peripheral: peripheral, queue: queue) { [weak self] result in
            guard let self, self.attempt?.connection?.peripheral == peripheral else { return }
            self.finish(result)
        }
        attempt?.connection = connection
        connection.prepare()
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard attempt?.peripheral == peripheral else { return }
        finish(.failure(RingError.notReady(error?.localizedDescription ?? "")))
    }

    func centralManager(
        _ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?
    ) {
        if attempt?.peripheral == peripheral {
            let removed = (error as? CBError)?.code == .peerRemovedPairingInformation
            finish(.failure(
                removed ? RingError.pairingRefused : RingError.notReady(error?.localizedDescription ?? "")
            ))
        }
        if current?.peripheral == peripheral {
            current?.closed()
            current = nil
        }
    }
}

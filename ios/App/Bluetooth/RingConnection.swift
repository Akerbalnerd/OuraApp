import CoreBluetooth
import Foundation

/// An open connection. Carries bytes between the ring and the Rust core, which knows what
/// they mean.
final class RingConnection: NSObject, @unchecked Sendable {
    let peripheral: CBPeripheral
    /// Set before `ready` reports success.
    private(set) var session: RingSession!

    private let queue: DispatchQueue
    private var ready: ((Result<RingConnection, Error>) -> Void)?
    private var writer: CBCharacteristic?
    private var waitingFor: Set<CBUUID> = []
    private var retries = 0
    private var onClose: (() -> Void)?
    private var isClosed = false

    init(
        peripheral: CBPeripheral, queue: DispatchQueue,
        ready: @escaping (Result<RingConnection, Error>) -> Void
    ) {
        self.peripheral = peripheral
        self.queue = queue
        self.ready = ready
        super.init()
        session = RingSession(link: Outbox(connection: self))
        peripheral.delegate = self
    }

    var identifier: UUID { peripheral.identifier }

    func prepare() {
        peripheral.discoverServices([RingFinder.service])
    }

    /// Called once when the connection ends, at once if it already has.
    func whenClosed(_ action: @escaping () -> Void) {
        queue.async { [self] in
            if isClosed { action() } else { onClose = action }
        }
    }

    /// The Bluetooth connection is gone. Called on `queue`.
    func closed() {
        guard !isClosed else { return }
        isClosed = true
        session.disconnected()
        onClose?()
        onClose = nil
    }

    private func write(_ data: Data) {
        queue.async { [self] in
            guard let writer, peripheral.state == .connected else { return }
            peripheral.writeValue(data, for: writer, type: .withResponse)
        }
    }

    private func report(_ result: Result<RingConnection, Error>) {
        ready?(result)
        ready = nil
    }

    private func fail(_ error: Error?) {
        report(.failure(RingError.notReady(error?.localizedDescription ?? "")))
    }

    /// Keeps the core from holding the connection alive in a circle.
    private final class Outbox: RingLink, @unchecked Sendable {
        private weak var connection: RingConnection?

        init(connection: RingConnection) {
            self.connection = connection
        }

        func write(data: Data) {
            connection?.write(data)
        }
    }
}

extension RingConnection: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == RingFinder.service }) else {
            return fail(error)
        }
        peripheral.discoverCharacteristics(nil, for: service)
    }

    func peripheral(
        _ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?
    ) {
        let all = service.characteristics ?? []
        writer = all.first { $0.uuid == RingFinder.writeCharacteristic }
        // Newer rings answer on more than one characteristic.
        let notifying = all.filter { !$0.properties.isDisjoint(with: [.notify, .indicate]) }
        guard writer != nil, !notifying.isEmpty else { return fail(error) }
        waitingFor = Set(notifying.map(\.uuid))
        notifying.forEach { peripheral.setNotifyValue(true, for: $0) }
    }

    func peripheral(
        _ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        if let error {
            // The first contact with a reset ring needs an encrypted link. iOS asks the person
            // to pair and reports this error until they have answered.
            let code = (error as? CBATTError)?.code
            guard code == .insufficientEncryption || code == .insufficientAuthentication else {
                return fail(error)
            }
            retries += 1
            guard retries <= 40 else { return report(.failure(RingError.pairingRefused)) }
            queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, self.ready != nil, peripheral.state == .connected else { return }
                peripheral.setNotifyValue(true, for: characteristic)
            }
            return
        }
        waitingFor.remove(characteristic.uuid)
        if waitingFor.isEmpty { report(.success(self)) }
    }

    func peripheral(
        _ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?
    ) {
        if let value = characteristic.value { session.receive(data: value) }
    }
}

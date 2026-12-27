import Foundation
import Observation

/// What the screens show, and the only place that starts work.
@MainActor @Observable
final class AppModel {
    enum Setup {
        case loading
        case needed
        case ring
        /// A simulated ring with invented data, for a look around without a ring.
        case sample
    }

    enum Activity: Equatable {
        case none
        case connecting
        case downloading(events: Int)
        case analyzing
    }

    private(set) var setup = Setup.loading
    private(set) var activity = Activity.none
    private(set) var ring: SavedRing?
    private(set) var features: [FeatureState] = []
    private(set) var lastSync: Date?
    /// Counts up when there is new data to show.
    private(set) var dataVersion = 0
    private(set) var beatsPerMinute: Int?
    private(set) var beatCount = 0
    var problem: String?

    let health = AppleHealth()
    private(set) var store: HealthStore?

    @ObservationIgnored private let finder = RingFinder()
    @ObservationIgnored private var simulated: RingSession?
    @ObservationIgnored private var liveSession: RingSession?
    @ObservationIgnored private var lastOperation: Task<Void, Never>?

    private static let sampleKey = Data(repeating: 7, count: 16)
    private let defaults = UserDefaults.standard

    // MARK: Start and setup

    func start() async {
        guard setup == .loading else { return }
        if ProcessInfo.processInfo.arguments.contains("-sampleData") {
            await showSampleData()
        } else if RingKey.load() != nil, let saved = SavedRing.load() {
            ring = saved
            lastSync = defaults.object(forKey: "lastSync") as? Date
            openStore(in: Self.dataDirectory)
            setup = .ring
            await syncIfStale()
        } else {
            setup = .needed
        }
    }

    /// Take over a factory-reset ring.
    func pairNewRing() async throws {
        // Saved first, and reused after a failed attempt: a key that is on the ring but nowhere
        // else would lock the ring.
        let key = try RingKey.load() ?? generateKey()
        try RingKey.save(key)
        do {
            try await addRing { session, directory in
                try session.pair(key: key, directory: directory)
            }
        } catch {
            if case CoreError.NotFactoryReset = error { RingKey.delete() }
            throw error
        }
    }

    /// Use a ring that already has a key.
    func addRing(key: Data) async throws {
        try await addRing { session, _ in try session.connect(key: key) }
        try RingKey.save(key)
    }

    private func addRing(
        _ identify: @escaping (RingSession, String) throws -> RingInfo
    ) async throws {
        let directory = Self.dataDirectory
        let connection = try await finder.connect(known: nil, timeout: 90)
        defer { finder.disconnect() }
        let session = connection.session!
        let info = try await inBackground { try identify(session, directory.path) }
        let saved = SavedRing(info: info, peripheral: connection.identifier)
        saved.save()
        ring = saved
        openStore(in: directory)
        setup = .ring
    }

    func showSampleData() async {
        // Made anew each time, so the data always ends today.
        let directory = FileManager.default.temporaryDirectory.appending(path: "sample-ring")
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            let session = RingSession.simulated()
            let info = try await inBackground {
                try session.pair(key: Self.sampleKey, directory: directory.path)
            }
            simulated = session
            ring = SavedRing(info: info, peripheral: UUID())
            openStore(in: directory)
            setup = .sample
            await sync()
        } catch {
            show(error)
        }
    }

    /// Forget the ring and delete what was downloaded from it. Apple Health keeps its data.
    func removeRing() {
        if setup == .ring {
            RingKey.delete()
            SavedRing.delete()
            defaults.removeObject(forKey: "lastSync")
            health.forgetProgress()
            store = nil
            try? FileManager.default.removeItem(at: Self.dataDirectory)
        }
        store = nil
        simulated = nil
        ring = nil
        features = []
        lastSync = nil
        problem = nil
        setup = .needed
    }

    // MARK: Sync

    var isBusy: Bool { activity != .none }

    func syncIfStale() async {
        guard setup == .ring, !isBusy else { return }
        if let lastSync, lastSync.timeIntervalSinceNow > -30 * 60 { return }
        await sync()
    }

    func syncInBackground() async {
        await start()
        if setup == .ring, !isBusy { await sync(quietly: true) }
    }

    func sync(quietly: Bool = false) async {
        guard !isBusy, let directory = currentDirectory else { return }
        activity = .connecting
        defer { activity = .none }
        problem = nil
        do {
            try await withRing { [weak self] session in
                let progress = SyncProgress { events, _ in
                    Task { @MainActor in self?.downloaded(Int(events)) }
                }
                let report = try await inBackground {
                    try session.sync(directory: directory.path, observer: progress)
                }
                if !report.clockSet {
                    self?.problem = "The ring did not accept the time, so its newest data may be missing until the next sync."
                }
                let features = try await inBackground { try session.features() }
                self?.features = features
            }
            lastSync = .now
            if setup == .ring { defaults.set(lastSync, forKey: "lastSync") }
        } catch {
            if !quietly { show(error) }
        }
        // Also after a broken download: whatever did arrive is worth showing.
        await analyze()
    }

    private func downloaded(_ events: Int) {
        // A late report must not bring the sync back to life.
        guard isBusy, activity != .analyzing else { return }
        activity = .downloading(events: events)
    }

    private func analyze() async {
        guard let store else { return }
        activity = .analyzing
        do {
            let profile = await health.profile()
            _ = try await inBackground { try store.analyze(profile: profile) }
            dataVersion += 1
            if exportsToHealth { try await health.export(from: store) }
        } catch {
            show(error)
        }
    }

    /// Invented data must never reach someone's health record. The simulator is the exception,
    /// so the export can be tested there.
    private var exportsToHealth: Bool {
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-exportSampleData") { return true }
        #endif
        return setup == .ring
    }

    var canUseHealth: Bool { exportsToHealth }

    func connectHealth() async {
        do {
            try await health.requestAccess()
            guard !isBusy else { return }
            defer { activity = .none }
            await analyze()
        } catch {
            show(error)
        }
    }

    // MARK: Other things to do with a ring

    func setFeature(_ feature: FeatureState, enabled: Bool) async {
        do {
            try await withRing { [weak self] session in
                let features = try await inBackground {
                    try session.setFeature(id: feature.id, enabled: enabled)
                }
                self?.features = features
            }
        } catch {
            show(error)
        }
    }

    /// Shows heartbeats until the surrounding task is cancelled.
    func watchHeartRate() async {
        do {
            try await withRing { [weak self] session in
                self?.liveSession = session
                let listener = HeartbeatListener { bpm in
                    Task { @MainActor in
                        guard let self, self.liveSession != nil else { return }
                        self.beatsPerMinute = bpm
                        self.beatCount += 1
                    }
                }
                try await withTaskCancellationHandler {
                    // Checked after the handler is in place, so a cancellation is never missed.
                    while !Task.isCancelled {
                        try await inBackground {
                            try session.liveHeartRate(seconds: 600, observer: listener)
                        }
                    }
                } onCancel: {
                    session.stopLiveHeartRate()
                }
            }
        } catch {
            if !Task.isCancelled { show(error) }
        }
        liveSession = nil
        beatsPerMinute = nil
    }

    /// Runs `work` on an unlocked connection, after everything that was asked for earlier.
    private func withRing(_ work: @escaping @MainActor (RingSession) async throws -> Void) async throws {
        let earlier = lastOperation
        let operation = Task { @MainActor in
            await earlier?.value
            try Task.checkCancellation()
            if let simulated {
                return try await work(simulated)
            }
            guard let key = RingKey.load(), let ring else { return }
            let connection = try await finder.connect(known: ring.peripheral, timeout: 30)
            defer { finder.disconnect() }
            let session = connection.session!
            let info = try await inBackground { try session.connect(key: key) }
            let updated = SavedRing(info: info, peripheral: connection.identifier)
            updated.save()
            self.ring = updated
            try await work(session)
        }
        lastOperation = Task { _ = await operation.result }
        try await withTaskCancellationHandler {
            try await operation.value
        } onCancel: {
            operation.cancel()
        }
    }

    private func show(_ error: Error) {
        problem = error.localizedDescription
    }

    // MARK: Files

    private var currentDirectory: URL? {
        switch setup {
        case .ring: Self.dataDirectory
        case .sample: FileManager.default.temporaryDirectory.appending(path: "sample-ring")
        case .loading, .needed: nil
        }
    }

    private static var dataDirectory: URL {
        let directory = URL.applicationSupportDirectory.appending(path: "ring")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func openStore(in directory: URL) {
        do {
            store = try HealthStore.open(directory: directory.path)
            dataVersion += 1
        } catch {
            show(error)
        }
    }
}

/// What the app remembers about the ring between launches. The key is in the Keychain.
struct SavedRing: Codable, Equatable {
    var serial: String
    var model: String
    var color: String?
    var size: Int?
    var firmware: String
    var battery: Int
    var charging: Bool
    var peripheral: UUID

    init(info: RingInfo, peripheral: UUID) {
        serial = info.serial
        model = info.model
        color = info.color
        size = info.size.map(Int.init)
        firmware = info.firmware
        battery = Int(info.batteryPercent)
        charging = info.charging
        self.peripheral = peripheral
    }

    private static let key = "ring"

    static func load() -> SavedRing? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }

    func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }

    static func delete() {
        UserDefaults.standard.removeObject(forKey: key)
    }
}

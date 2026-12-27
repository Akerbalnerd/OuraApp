import Foundation
import HealthKit
import Observation

/// Copies the ring's data to Apple Health and reads the wearer's profile from it.
///
/// Only what a Health type actually means is written. Skin temperature stays in the app: Health
/// has no type for it that other apps may write.
@MainActor @Observable
final class AppleHealth {
    private(set) var lastExport: Date?
    private(set) var hasAsked = UserDefaults.standard.bool(forKey: "healthAsked")

    @ObservationIgnored private let store = HKHealthStore()
    @ObservationIgnored private let defaults = UserDefaults.standard
    private static let nightKey = "OuraAppNight"
    private static let chunk = 1000

    private struct Quantity {
        let kind: SampleKind
        let type: HKQuantityType
        let unit: HKUnit
        var scale = 1.0
    }

    private static let perMinute = HKUnit.count().unitDivided(by: .minute())

    private static let quantities: [Quantity] = {
        let ms = HKUnit.secondUnit(with: .milli)
        var all = [
            Quantity(kind: .heartRate, type: HKQuantityType(.heartRate), unit: perMinute),
            Quantity(kind: .hrvSdnn, type: HKQuantityType(.heartRateVariabilitySDNN), unit: ms),
            Quantity(kind: .respiratoryRate, type: HKQuantityType(.respiratoryRate), unit: perMinute),
            Quantity(kind: .oxygenSaturation, type: HKQuantityType(.oxygenSaturation), unit: .percent(), scale: 0.01),
            Quantity(kind: .activeEnergy, type: HKQuantityType(.activeEnergyBurned), unit: .kilocalorie()),
        ]
        // New in iOS 27. Written out so the app also builds with older versions of Xcode.
        let rmssd = HKQuantityTypeIdentifier(rawValue: "HKQuantityTypeIdentifierHeartRateVariabilityRMSSD")
        if #available(iOS 27, *), let type = HKObjectType.quantityType(forIdentifier: rmssd) {
            all.append(Quantity(kind: .hrvRmssd, type: type, unit: ms))
        }
        return all
    }()

    private static let sleep = HKCategoryType(.sleepAnalysis)
    private static let mindful = HKCategoryType(.mindfulSession)
    private static let restingHeartRate = HKQuantityType(.restingHeartRate)

    // MARK: Access

    func requestAccess() async throws {
        guard HKHealthStore.isHealthDataAvailable() else { return }
        let write: Set<HKSampleType> = Set(Self.quantities.map(\.type)).union([Self.sleep, Self.restingHeartRate, Self.mindful])
        let read: Set<HKObjectType> = [
            HKQuantityType(.bodyMass), HKQuantityType(.height),
            HKCharacteristicType(.dateOfBirth), HKCharacteristicType(.biologicalSex),
        ]
        try await store.requestAuthorization(toShare: write, read: read)
        hasAsked = true
        defaults.set(true, forKey: "healthAsked")
    }

    private func mayWrite(_ type: HKObjectType) -> Bool {
        store.authorizationStatus(for: type) == .sharingAuthorized
    }

    /// Whether at least one kind of data may be written.
    var isConnected: Bool {
        hasAsked && (Self.quantities.map(\.type) as [HKObjectType] + [Self.sleep, Self.restingHeartRate])
            .contains(where: mayWrite)
    }

    // MARK: Profile

    /// Missing or refused values are left out.
    func profile() async -> Profile {
        guard hasAsked else {
            return Profile(ageYears: nil, heightM: nil, weightKg: nil, sex: .unspecified)
        }
        let birth = (try? store.dateOfBirthComponents()).flatMap { Calendar.current.date(from: $0) }
        // Whole years, because a change makes the app recalculate all history.
        let age = birth.flatMap { Calendar.current.dateComponents([.year], from: $0, to: .now).year }
        let sex: Sex = switch (try? store.biologicalSex())?.biologicalSex {
        case .female: .female
        case .male: .male
        default: .unspecified
        }
        return Profile(
            ageYears: age.map(Double.init),
            heightM: await latest(.height, in: .meter()),
            weightKg: await latest(.bodyMass, in: .gramUnit(with: .kilo)).map { $0.rounded() },
            sex: sex
        )
    }

    private func latest(_ identifier: HKQuantityTypeIdentifier, in unit: HKUnit) async -> Double? {
        let query = HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: HKQuantityType(identifier))],
            sortDescriptors: [SortDescriptor(\.endDate, order: .reverse)],
            limit: 1
        )
        return (try? await query.result(for: store))?.first?.quantity.doubleValue(for: unit)
    }

    // MARK: Export

    /// Write everything that is new or changed since the last export.
    ///
    /// Each kind has its own bookmark, moved only after its data is saved. Samples carry an
    /// identifier and version, so Health replaces an older version instead of adding to it.
    func export(from data: HealthStore) async throws {
        guard isConnected else { return }
        for quantity in Self.quantities where mayWrite(quantity.type) {
            let done = bookmark(quantity.type)
            let samples = try await inBackground {
                try data.samplesSince(kind: quantity.kind, revision: done)
            }
            for start in stride(from: 0, to: samples.count, by: Self.chunk) {
                let part = samples[start..<min(start + Self.chunk, samples.count)]
                try await store.save(part.map { sample in
                    HKQuantitySample(
                        type: quantity.type,
                        quantity: HKQuantity(unit: quantity.unit, doubleValue: sample.value * quantity.scale),
                        start: sample.start, end: sample.end,
                        metadata: Self.sync("\(quantity.type.identifier)-\(sample.startMs)", sample.revision)
                    )
                })
            }
            setBookmark(samples.last?.revision, quantity.type)
        }
        try await exportNights(from: data)
        lastExport = .now
    }

    private func exportNights(from data: HealthStore) async throws {
        for type in [Self.sleep, Self.restingHeartRate] as [HKSampleType] where mayWrite(type) {
            let done = bookmark(type)
            let nights = try await inBackground { try data.nightsSince(revision: done) }
            for night in nights {
                let samples = type == Self.sleep ? sleepSamples(night) : restingSamples(night)
                guard !samples.isEmpty else { continue }
                // A refined night can have fewer or other phases, so the old ones have to go.
                let sameNight = HKQuery.predicateForObjects(
                    withMetadataKey: Self.nightKey, operatorType: .equalTo, value: night.id)
                let sameTime = HKQuery.predicateForSamples(withStart: night.start, end: night.end)
                let ours = HKQuery.predicateForObjects(from: .default())
                let outdated = NSCompoundPredicate(andPredicateWithSubpredicates: [
                    ours, NSCompoundPredicate(orPredicateWithSubpredicates: [sameNight, sameTime]),
                ])
                _ = try await store.deleteObjects(of: type, predicate: outdated)
                try await store.save(samples)
            }
            setBookmark(nights.last?.revision, type)
        }
    }

    private func sleepSamples(_ night: Night) -> [HKSample] {
        func sample(_ value: HKCategoryValueSleepAnalysis, _ start: Date, _ end: Date) -> HKSample {
            HKCategorySample(
                type: Self.sleep, value: value.rawValue, start: start, end: end,
                metadata: [Self.nightKey: night.id]
            )
        }
        return [sample(.inBed, night.start, night.end)] + night.segments.map { segment in
            let value: HKCategoryValueSleepAnalysis = switch segment.stage {
            case .deep: .asleepDeep
            case .light: .asleepCore
            case .rem: .asleepREM
            case .awake: .awake
            }
            return sample(value, Date(ms: segment.startMs), Date(ms: segment.endMs))
        }
    }

    private func restingSamples(_ night: Night) -> [HKSample] {
        guard let bpm = night.restingHeartRate else { return [] }
        return [HKQuantitySample(
            type: Self.restingHeartRate,
            quantity: HKQuantity(unit: Self.perMinute, doubleValue: bpm),
            start: night.start, end: night.end,
            metadata: [Self.nightKey: night.id]
        )]
    }

    private static func sync(_ identifier: String, _ version: Int64) -> [String: Any] {
        [HKMetadataKeySyncIdentifier: identifier, HKMetadataKeySyncVersion: version]
    }

    // MARK: Bookmarks

    private func bookmark(_ type: HKObjectType) -> Int64 {
        Int64((defaults.dictionary(forKey: "healthBookmarks")?[type.identifier] as? Int) ?? 0)
    }

    private func setBookmark(_ revision: Int64?, _ type: HKObjectType) {
        guard let revision else { return }
        var all = defaults.dictionary(forKey: "healthBookmarks") ?? [:]
        all[type.identifier] = Int(revision)
        defaults.set(all, forKey: "healthBookmarks")
    }

    func saveMindfulMinutes(from start: Date, to end: Date) async throws {
        guard hasAsked, mayWrite(Self.mindful) else { return }
        let value = HKCategoryValue.notApplicable.rawValue
        try await store.save(HKCategorySample(type: Self.mindful, value: value, start: start, end: end))
    }

    /// For when the ring's data is deleted: its revisions start over.
    func forgetProgress() {
        defaults.removeObject(forKey: "healthBookmarks")
        lastExport = nil
    }
}

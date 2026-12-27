import AppIntents
import Foundation

/// The numbers of a night that can be charted, compared and used in rules and Shortcuts.
enum NightMeasure: String, CaseIterable, Codable, Identifiable, AppEnum {
    case asleep, restingHeartRate, hrv, breathing, oxygen, temperature

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Measure")
    static let caseDisplayRepresentations: [NightMeasure: DisplayRepresentation] = [
        .asleep: "Time asleep (hours)",
        .restingHeartRate: "Resting heart rate",
        .hrv: "HRV",
        .breathing: "Breathing",
        .oxygen: "Blood oxygen",
        .temperature: "Skin temperature",
    ]

    var id: String { rawValue }

    var name: String {
        switch self {
        case .asleep: "Time asleep"
        case .restingHeartRate: "Resting heart rate"
        case .hrv: "HRV"
        case .breathing: "Breathing"
        case .oxygen: "Blood oxygen"
        case .temperature: "Skin temperature"
        }
    }

    var unit: String {
        switch self {
        case .asleep: "h"
        case .restingHeartRate: "bpm"
        case .hrv: "ms"
        case .breathing: "/min"
        case .oxygen: "%"
        case .temperature: "°C"
        }
    }

    var digits: Int {
        switch self {
        case .restingHeartRate, .hrv: 0
        case .asleep, .breathing, .oxygen, .temperature: 1
        }
    }

    /// The step for choosing a limit in a rule.
    var step: Double {
        switch self {
        case .asleep: 0.5
        case .restingHeartRate, .breathing, .oxygen: 1
        case .hrv: 5
        case .temperature: 0.1
        }
    }

    func value(_ night: Night) -> Double? {
        switch self {
        case .asleep: night.segments.isEmpty ? nil : Double(night.asleepS) / 3600
        case .restingHeartRate: night.restingHeartRate
        case .hrv: night.hrvMs
        case .breathing: night.respiratoryRate
        case .oxygen: night.oxygenPercent
        case .temperature: night.temperatureC
        }
    }

    func text(_ value: Double) -> String {
        "\(Format.number(value, digits: digits) ?? "–") \(unit)"
    }

    /// A difference, always with its sign.
    func signedText(_ value: Double) -> String {
        let number = value.formatted(
            .number.precision(.fractionLength(digits)).sign(strategy: .always(includingZero: false)))
        return "\(number) \(unit)"
    }
}

extension HealthStore {
    /// One night per day, oldest first: a nap must not stand next to the night.
    func mainNights(from: Date = Date(timeIntervalSince1970: 0)) throws -> [Night] {
        let all = try nights(fromMs: from.ms, toMs: .max)
        let byDay = Dictionary(grouping: all) { Calendar.current.startOfDay(for: $0.end) }
        return byDay.values
            .compactMap { $0.max { $0.endMs - $0.startMs < $1.endMs - $1.startMs } }
            .sorted { $0.startMs < $1.startMs }
    }
}

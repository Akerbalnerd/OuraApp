import Foundation
import Observation

/// What the wearer tells the app: evenings, rules and breathing sessions.
@MainActor @Observable
final class Notebook {
    struct Contents: Codable {
        var tags = ["Coffee after 2 pm", "Alcohol", "Late meal", "Late training"]
        /// Tags by evening. An evening that is not in here was not logged, which is not the same
        /// as one without tags.
        var evenings: [String: Set<String>] = [:]
        var rules: [Rule] = []
        var breathing: [BreathingRecord] = []
        var scripts: [Script] = []
    }

    var contents: Contents { didSet { save() } }
    /// `nil` for sample data, which is not kept.
    private let file: URL?

    init(file: URL?, contents: Contents = Contents()) {
        self.file = file
        let saved = file.flatMap { try? Data(contentsOf: $0) }
        self.contents = saved.flatMap { try? JSONDecoder().decode(Contents.self, from: $0) } ?? contents
    }

    private func save() {
        guard let file, let data = try? JSONEncoder().encode(contents) else { return }
        try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Invented evenings that fit the simulated ring: every other night follows a late drink.
    static func sample() -> Notebook {
        var contents = Contents()
        for daysAgo in 1...7 {
            let evening = Evening(daysAgo: daysAgo)
            contents.evenings[evening.key] = daysAgo.isMultiple(of: 2) ? ["Alcohol"] : []
        }
        contents.scripts = [Script(title: "Welcome talk", text: """
            Good evening, and thank you all for coming.

            Tonight I want to show you what a ring and a pair of glasses can do together. I tap the ring twice, and the next page appears in front of my eyes.

            You keep looking at me, and I keep looking at you.
            """)]
        return Notebook(file: nil, contents: contents)
    }
}

/// The evening before a night, named after the day it is on.
struct Evening: Hashable {
    let day: Date

    init(daysAgo: Int) {
        let today = Calendar.current.startOfDay(for: .now)
        day = Calendar.current.date(byAdding: .day, value: -daysAgo, to: today) ?? today
    }

    /// A night belongs to the day it ends on, so its evening is the day before.
    init(before night: Night) {
        let morning = Calendar.current.startOfDay(for: night.end)
        day = Calendar.current.date(byAdding: .day, value: -1, to: morning) ?? morning
    }

    var key: String {
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: day)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

struct BreathingRecord: Codable, Identifiable {
    var id = UUID()
    let date: Date
    let minutes: Double
    let averageRate: Double?
    let swing: Double?
}

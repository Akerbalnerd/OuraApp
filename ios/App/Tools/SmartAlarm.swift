import ActivityKit
import AlarmKit
import SwiftUI

/// One alarm for the next morning. The latest time is handed to iOS straight away, so it rings
/// even if the ring or this app does not play along.
@MainActor @Observable
final class SmartAlarm {
    private struct Saved: Codable {
        let date: Date
        let window: TimeInterval
        let id: UUID
    }

    /// The latest time.
    private(set) var date: Date?
    private(set) var window: TimeInterval = 1800
    private(set) var isSetting = false
    @ObservationIgnored private var id: UUID?
    private let defaults = UserDefaults.standard

    init() {
        guard let data = defaults.data(forKey: "smartAlarm"),
              let saved = try? JSONDecoder().decode(Saved.self, from: data), saved.date > .now else { return }
        (date, window, id) = (saved.date, saved.window, saved.id)
    }

    var isSet: Bool { date.map { $0 > .now } ?? false }
    /// From here on, stirring ends the night.
    var windowStart: Date? { isSet ? date?.addingTimeInterval(-window) : nil }

    /// The next time the clock shows `time`.
    func set(time: Date, window: TimeInterval) async throws {
        guard #available(iOS 26.0, *), !isSetting else { return }
        isSetting = true
        defer { isSetting = false }
        let parts = Calendar.current.dateComponents([.hour, .minute], from: time)
        guard let next = Calendar.current.nextDate(after: .now, matching: parts, matchingPolicy: .nextTime) else { return }
        let new = try await SystemAlarm.schedule(at: next)
        clear()
        (date, self.window, id) = (next, window, new)
        defaults.set(try? JSONEncoder().encode(Saved(date: next, window: window, id: new)), forKey: "smartAlarm")
    }

    func clear() {
        if #available(iOS 26.0, *), let id { try? AlarmManager.shared.cancel(id: id) }
        (date, id) = (nil, nil)
        defaults.removeObject(forKey: "smartAlarm")
    }

    /// The new alarm is in place before the old one goes, so nothing can leave none.
    func ringNow() async {
        guard #available(iOS 26.0, *), isSet else { return }
        guard (try? await SystemAlarm.schedule(at: Date(timeIntervalSinceNow: 3))) != nil else { return }
        clear()
    }
}

enum AlarmProblem: LocalizedError {
    case notAllowed

    var errorDescription: String? {
        "This app may not set alarms. You can allow it in Settings, under Apps › OuraApp."
    }
}

@available(iOS 26.0, *)
private enum SystemAlarm {
    nonisolated struct Info: AlarmMetadata {}

    static func schedule(at date: Date) async throws -> UUID {
        let manager = AlarmManager.shared
        guard try await manager.requestAuthorization() == .authorized else { throw AlarmProblem.notAllowed }
        let alert: AlarmPresentation.Alert
        if #available(iOS 26.1, *) {
            alert = AlarmPresentation.Alert(title: "Good morning")
        } else {
            alert = AlarmPresentation.Alert(
                title: "Good morning",
                stopButton: AlarmButton(text: "Stop", textColor: .white, systemImageName: "stop.fill")
            )
        }
        let attributes = AlarmAttributes<Info>(
            presentation: AlarmPresentation(alert: alert), metadata: Info(), tintColor: .indigo)
        let id = UUID()
        _ = try await manager.schedule(id: id, configuration: .alarm(schedule: .fixed(date), attributes: attributes))
        return id
    }
}

struct SmartAlarmView: View {
    @Environment(AppModel.self) private var model
    @State private var time = Calendar.current.date(bySettingHour: 7, minute: 0, second: 0, of: .now) ?? .now
    @State private var window = 30

    var body: some View {
        List {
            if #available(iOS 26.0, *) {
                if let date = model.alarm.date, let start = model.alarm.windowStart {
                    Section {
                        LabeledContent("Rings at the latest", value: date.formatted(date: .abbreviated, time: .shortened))
                        LabeledContent("Watches for stirring from", value: start.formatted(date: .omitted, time: .shortened))
                        Button("Turn off", role: .destructive) { model.clearAlarm() }
                    }
                } else {
                    Section {
                        DatePicker("Wake up by", selection: $time, displayedComponents: .hourAndMinute)
                        Picker("Up to", selection: $window) {
                            ForEach([15, 30, 45], id: \.self) { Text("\($0) minutes earlier").tag($0) }
                        }
                        Button("Set alarm") {
                            Task { await model.setAlarm(time: time, window: Double(window * 60)) }
                        }
                        .disabled(model.setup != .ring || model.alarm.isSetting)
                    } footer: {
                        if model.setup != .ring { Text("Needs a real ring.") }
                    }
                }
            } else {
                Section { Text("The smart alarm needs iOS 26 or later.") }
            }
            Section("How it works") {
                Text("In the time before your alarm, the app watches the ring’s movement. People stir in light sleep and hardly in deep sleep, so it rings when you start to move. If you don’t, it rings at the time you set.")
                Text("Leave the app open in the background: closing it in the app switcher stops the early wake-up.")
                Text("Keep your usual alarm as a backup. This one is experimental, and iOS sometimes rings app alarms late.")
            }
            .font(.subheadline)
        }
        .navigationTitle("Smart alarm")
        .navigationBarTitleDisplayMode(.inline)
    }
}

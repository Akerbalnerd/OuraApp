import SwiftUI
import UserNotifications

/// Which gestures send a notification. On iOS 27 a notification can start a Shortcut.
@MainActor @Observable
final class GestureSettings {
    /// Listening ends by itself after this long, to spare the ring's battery.
    static let longest: TimeInterval = 3600

    var sensitivity: Sensitivity { didSet { defaults.set(sensitivity.rawValue, forKey: "gestureSensitivity") } }
    var notifies: Set<Gesture> {
        didSet { defaults.set(notifies.map(\.rawValue), forKey: "gestureNotifications") }
    }
    private let defaults = UserDefaults.standard

    init() {
        let saved = UserDefaults.standard
        sensitivity = saved.string(forKey: "gestureSensitivity").flatMap { Sensitivity(rawValue: $0) } ?? .medium
        notifies = Set((saved.stringArray(forKey: "gestureNotifications") ?? []).compactMap { Gesture(rawValue: $0) })
    }
}

struct SeenGesture: Identifiable {
    let id = UUID()
    let gesture: Gesture
    let date = Date.now
}

extension Gesture {
    static let all: [Gesture] = [.doubleTap, .tripleTap, .shake]

    var name: String {
        switch self {
        case .doubleTap: "Double tap"
        case .tripleTap: "Triple tap"
        case .shake: "Shake"
        }
    }

    var rawValue: String { name }

    init?(rawValue: String) {
        guard let gesture = Self.all.first(where: { $0.name == rawValue }) else { return nil }
        self = gesture
    }
}

extension Sensitivity {
    static let all: [Sensitivity] = [.low, .medium, .high]

    var rawValue: String {
        switch self {
        case .low: "Low"
        case .medium: "Medium"
        case .high: "High"
        }
    }

    init?(rawValue: String) {
        guard let match = Self.all.first(where: { $0.rawValue == rawValue }) else { return nil }
        self = match
    }
}

final class MotionListener: MotionObserver, @unchecked Sendable {
    private let onGesture: @Sendable (Gesture) -> Void
    private let onMovement: @Sendable (Double) -> Void

    init(
        onGesture: @escaping @Sendable (Gesture) -> Void = { _ in },
        onMovement: @escaping @Sendable (Double) -> Void = { _ in }
    ) {
        self.onGesture = onGesture
        self.onMovement = onMovement
    }

    func gesture(gesture: Gesture) { onGesture(gesture) }
    func movement(level: Double) { onMovement(level) }
}

struct GesturesView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.gestures
        List {
            Section {
                Toggle("Listen for gestures", isOn: Binding(
                    get: { model.isListening }, set: { model.setListening($0) }
                ))
                .disabled(model.alarm.isSet)
                Picker("Sensitivity", selection: $settings.sensitivity) {
                    ForEach(Sensitivity.all, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .disabled(model.isListening)
            } footer: {
                if model.alarm.isSet {
                    Text("The ring cannot do both, so gestures are off while a smart alarm is set.")
                } else {
                    Text("Works with the app in the background too. Stops after an hour, because the ring sends its movement all the time while listening, which drains it faster.")
                }
            }
            Section("Send a notification for") {
                ForEach(Gesture.all, id: \.self) { gesture in
                    Toggle(gesture.name, isOn: Binding(
                        get: { settings.notifies.contains(gesture) },
                        set: { on in
                            if on { settings.notifies.insert(gesture) } else { settings.notifies.remove(gesture) }
                            if on { Task { await Notifier.requestAccess() } }
                        }
                    ))
                }
            }
            Section {
                if model.seenGestures.isEmpty {
                    Text(model.isListening ? "Tap the ring twice, quickly." : "Nothing yet.").foregroundStyle(.secondary)
                }
                ForEach(model.seenGestures.reversed().prefix(10)) { seen in
                    LabeledContent(seen.gesture.name, value: seen.date.formatted(date: .omitted, time: .standard))
                }
            } header: {
                Text("Recognized")
            } footer: {
                Text("To make a gesture do something, open Shortcuts on iOS 27, add an automation for a notification from OuraApp, and filter for the gesture’s name.")
            }
        }
        .navigationTitle("Gestures")
        .navigationBarTitleDisplayMode(.inline)
        .sensoryFeedback(.success, trigger: model.seenGestures.count)
    }
}

enum Notifier {
    @discardableResult
    static func requestAccess() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }

    /// Does nothing if notifications are not allowed.
    static func send(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

/// Shows notifications while the app is open as well, so that they can start a Shortcut.
final class ForegroundNotifications: NSObject, UNUserNotificationCenterDelegate {
    static let shared = ForegroundNotifications()

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}

import SwiftUI

/// Sends a notification when a night is unlike the others.
struct Rule: Codable, Identifiable, Hashable {
    enum Direction: String, Codable, CaseIterable { case above, below }

    var id = UUID()
    /// Also the notification's title, which a Shortcut can filter for.
    var name = "Rough night"
    var measure = NightMeasure.restingHeartRate
    var direction = Direction.above
    /// Compare with the average of the nights before, rather than with a fixed number.
    var comparesWithUsual = true
    var limit = 5.0
    /// The last night it was checked for, so that each night counts once.
    var checkedNight: Int64?

    var summary: String {
        comparesWithUsual
            ? "\(measure.name) \(measure.text(limit)) or more \(direction.rawValue) your usual"
            : "\(measure.name) \(direction.rawValue) \(measure.text(limit))"
    }

    /// The notification's text if the last of `nights` meets the rule.
    func message(for nights: [Night]) -> String? {
        guard let last = nights.last, let value = measure.value(last) else { return nil }
        guard comparesWithUsual else {
            let met = direction == .above ? value > limit : value < limit
            return met ? "\(measure.name) was \(measure.text(value))." : nil
        }
        guard let difference = differenceFromUsual(values: nights.compactMap(measure.value)) else { return nil }
        let met = direction == .above ? difference >= limit : difference <= -limit
        return met ? "\(measure.name) was \(measure.text(value)), \(measure.signedText(difference)) against your usual." : nil
    }
}

struct AutomationsView: View {
    @Environment(AppModel.self) private var model
    @State private var edited: Rule?

    var body: some View {
        List {
            Section {
                ForEach(model.notebook.contents.rules) { rule in
                    Button { edited = rule } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rule.name).foregroundStyle(.primary)
                            Text(rule.summary).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { model.notebook.contents.rules.remove(atOffsets: $0) }
                Button("Add a rule", systemImage: "plus") { edited = Rule() }
            } header: {
                Text("Notify me when")
            } footer: {
                Text("Checked once for each night, after the sync that brings it in.")
            }
            Section("Start a Shortcut from a rule") {
                Text("On iOS 27, open Shortcuts and add an automation for a notification from OuraApp. Filter for the rule’s name.")
            }
            Section("Use your nights in a Shortcut") {
                Text("Shortcuts has two actions from this app: “Sync Ring” and “Get Last Night”. Start them with any trigger, such as your alarm, and decide with “If”.")
            }
        }
        .navigationTitle("Automations")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $edited) { rule in
            RuleEditor(rule: rule) { changed in
                var rules = model.notebook.contents.rules
                if let index = rules.firstIndex(where: { $0.id == changed.id }) {
                    rules[index] = changed
                } else {
                    rules.append(changed)
                }
                model.notebook.contents.rules = rules
                Task { await Notifier.requestAccess() }
            }
        }
    }
}

private struct RuleEditor: View {
    @State var rule: Rule
    let save: (Rule) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $rule.name)
                Picker("Measure", selection: $rule.measure) {
                    ForEach(NightMeasure.allCases) { Text($0.name).tag($0) }
                }
                Picker("Compare with", selection: $rule.comparesWithUsual) {
                    Text("My usual").tag(true)
                    Text("A fixed value").tag(false)
                }
                Picker("Is", selection: $rule.direction) {
                    ForEach(Rule.Direction.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Stepper(
                    "\(rule.comparesWithUsual ? "By" : "Limit"): \(rule.measure.text(rule.limit))",
                    value: $rule.limit, in: 0...200, step: rule.measure.step
                )
                Section { Text(rule.summary).foregroundStyle(.secondary) }
            }
            .navigationTitle("Rule")
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: rule.measure) { suggestLimit() }
            .onChange(of: rule.comparesWithUsual) { suggestLimit() }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        rule.checkedNight = nil
                        save(rule)
                        dismiss()
                    }
                    .disabled(rule.name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    private func suggestLimit() {
        rule.limit = switch rule.measure {
        case .asleep: rule.comparesWithUsual ? 1 : 6
        case .restingHeartRate: rule.comparesWithUsual ? 5 : 60
        case .hrv: rule.comparesWithUsual ? 15 : 40
        case .breathing: rule.comparesWithUsual ? 2 : 18
        case .oxygen: rule.comparesWithUsual ? 2 : 94
        case .temperature: rule.comparesWithUsual ? 0.5 : 36
        }
    }
}

import SwiftUI

struct ToolsView: View {
    var body: some View {
        NavigationStack {
            List {
                link("Experiments", "See how coffee, alcohol or training change your nights", "flask") { ExperimentsView() }
                link("Breathing", "Slow breathing with your live heart rate", "wind") { BreathingView() }
                link("Smart alarm", "Wakes you when you start to stir", "alarm") { SmartAlarmView() }
                link("Gestures", "Tap or shake the ring to start something", "hand.tap") { GesturesView() }
                link("Automations", "Notifications and Shortcuts from your nights", "bolt") { AutomationsView() }
                link("Teleprompter", "Your script on Frame glasses", "text.alignleft") { TeleprompterView() }
                link("Directions", "Walk or cycle with Frame glasses", "arrow.triangle.turn.up.right.diamond") { DirectionsView() }
            }
            .navigationTitle("Tools")
        }
    }

    private func link<Destination: View>(
        _ name: String, _ note: String, _ symbol: String,
        @ViewBuilder _ destination: @escaping () -> Destination
    ) -> some View {
        NavigationLink(destination: destination) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                    Text(note).font(.subheadline).foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: symbol)
            }
            .padding(.vertical, 4)
        }
        .accessibilityIdentifier("tool-\(name)")
    }
}

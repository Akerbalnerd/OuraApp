import SwiftUI

/// The heart beats in time with the wearer's own.
struct LiveHeartView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Image(systemName: "heart.fill")
                    .font(.system(size: 120))
                    .foregroundStyle(.red)
                    .phaseAnimator([1.0, 1.12], trigger: model.beatCount) { heart, scale in
                        heart.scaleEffect(reduceMotion ? 1 : scale)
                    } animation: { _ in .easeOut(duration: 0.15) }
                if let bpm = model.beatsPerMinute {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("\(bpm)").font(.system(size: 64, weight: .semibold)).monospacedDigit()
                        Text("bpm").font(.title3).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("live-bpm")
                } else {
                    ProgressView()
                    Text("Wear the ring and keep your hand still. The first beat can take half a minute.")
                        .multilineTextAlignment(.center).foregroundStyle(.secondary)
                }
            }
            .padding(32)
            .navigationTitle("Live heart rate")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .task { await model.watchHeartRate() }
        }
    }
}

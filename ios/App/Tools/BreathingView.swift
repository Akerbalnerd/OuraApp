import Charts
import SwiftUI

struct BreathingPace: Hashable, Identifiable {
    let name: String
    let inhale: Double
    let exhale: Double

    var id: String { name }
    var length: Double { inhale + exhale }

    static let all = [
        BreathingPace(name: "Even", inhale: 5, exhale: 5),
        BreathingPace(name: "Long exhale", inhale: 4, exhale: 6),
        BreathingPace(name: "Easier", inhale: 3, exhale: 5),
    ]
}

struct BreathingView: View {
    @Environment(AppModel.self) private var model
    @State private var pace = BreathingPace.all[0]
    @State private var minutes = 5
    @State private var isRunning = false

    var body: some View {
        List {
            Section {
                Picker("Pace", selection: $pace) {
                    ForEach(BreathingPace.all) { pace in
                        Text("\(pace.name): \(Int(pace.inhale)) s in, \(Int(pace.exhale)) s out").tag(pace)
                    }
                }
                Picker("Length", selection: $minutes) {
                    ForEach([2, 5, 10], id: \.self) { Text("\($0) minutes").tag($0) }
                }
                Button("Start") { isRunning = true }.frame(maxWidth: .infinity)
            } footer: {
                Text("When you breathe slowly, your heart speeds up as you breathe in and slows down as you breathe out. The app shows how far it swings. A larger swing usually means the pace suits you.")
            }
            if !model.notebook.contents.breathing.isEmpty {
                Section("Earlier sessions") {
                    ForEach(model.notebook.contents.breathing.reversed().prefix(20)) { record in
                        LabeledContent(record.date.formatted(date: .abbreviated, time: .shortened)) {
                            Text(record.swing.map { "swing \(Int($0.rounded())) bpm" } ?? "\(Int(record.minutes.rounded())) min")
                        }
                    }
                }
            }
        }
        .navigationTitle("Breathing")
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(isPresented: $isRunning) { BreathingSession(pace: pace, minutes: minutes) }
    }
}

private struct BreathingSession: View {
    let pace: BreathingPace
    let minutes: Int
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var start = Date.now
    @State private var isOver = false
    @State private var swings: [Double] = []

    private struct Step {
        let inhales: Bool
        /// 0 when the lungs are empty, 1 when they are full.
        let fullness: Double
        let secondsLeft: Int
    }

    private func step(at time: Date) -> Step {
        let at = max(0, time.timeIntervalSince(start)).truncatingRemainder(dividingBy: pace.length)
        let inhales = at < pace.inhale
        let part = inhales ? at / pace.inhale : (at - pace.inhale) / pace.exhale
        let smooth = (1 - cos(part * .pi)) / 2
        let left = inhales ? pace.inhale - at : pace.length - at
        return Step(inhales: inhales, fullness: inhales ? smooth : 1 - smooth, secondsLeft: Int(left.rounded(.up)))
    }

    var body: some View {
        NavigationStack {
            Group {
                if isOver { summary } else { exercise }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .toolbar {
                Button(isOver ? "Close" : "End") {
                    if isOver { dismiss() } else { finish() }
                }
            }
        }
        .interactiveDismissDisabled()
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .task(id: isOver) {
            if !isOver { await model.watchHeartRate() }
        }
        .task(id: isOver) {
            while !isOver, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
                if let swing { swings.append(swing) }
                if Date.now.timeIntervalSince(start) >= Double(minutes * 60) { finish() }
            }
        }
    }

    /// Over the last minute.
    private var swing: Double? {
        let from = Date(timeIntervalSinceNow: -60).ms
        return breathingSwing(beats: model.beats.filter { $0.atMs >= from }, breathMs: Int64(pace.length * 1000))
    }

    private var exercise: some View {
        VStack(spacing: 24) {
            TimelineView(.animation) { context in
                let step = step(at: context.date)
                ZStack {
                    Circle().fill(Color.accentColor.opacity(0.15))
                    Circle().fill(Color.accentColor.opacity(0.45)).scaleEffect(0.35 + 0.65 * step.fullness)
                    VStack(spacing: 4) {
                        Text(step.inhales ? "Breathe in" : "Breathe out").font(.title2.weight(.semibold))
                        Text("\(step.secondsLeft)").font(.title3).monospacedDigit()
                    }
                }
                .sensoryFeedback(.impact(weight: .light), trigger: step.inhales)
            }
            .frame(maxWidth: 300, maxHeight: 300)
            HStack(spacing: 40) {
                Metric(name: "Heart rate", value: model.beatsPerMinute.map(String.init), unit: "bpm")
                Metric(name: "Swing", value: Format.number(swing), unit: "bpm")
            }
            if model.beats.count > 5 {
                chart
            } else {
                Text("Waiting for your heartbeat. Keep the hand with the ring still.")
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
    }

    private var chart: some View {
        let now = Date.now
        let recent = model.beats.filter { $0.atMs >= now.ms - 60_000 }
        let rates = recent.map { 60_000 / $0.intervalMs }
        return Chart(recent, id: \.atMs) { beat in
            LineMark(x: .value("Time", Date(ms: beat.atMs)), y: .value("bpm", 60_000 / beat.intervalMs))
                .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                .interpolationMethod(.monotone)
        }
        .chartXScale(domain: now.addingTimeInterval(-60)...now)
        .chartYScale(domain: ((rates.min() ?? 50) - 3)...((rates.max() ?? 80) + 3))
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(values: .automatic(desiredCount: 3)) { _ in
                AxisGridLine().foregroundStyle(Color.gridline)
                AxisValueLabel()
            }
        }
        .frame(height: 120)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Heart rate over the last minute")
    }

    private var summary: some View {
        VStack(spacing: 24) {
            Text("Well done").font(.title.weight(.semibold))
            if let record = model.notebook.contents.breathing.last {
                HStack(spacing: 40) {
                    Metric(name: "Average heart rate", value: Format.number(record.averageRate), unit: "bpm")
                    Metric(name: "Average swing", value: Format.number(record.swing), unit: "bpm")
                }
            }
        }
    }

    private func finish() {
        guard !isOver else { return }
        let rates = model.beats.filter { $0.atMs >= start.ms }.map { 60_000 / $0.intervalMs }
        let average = { (all: [Double]) in all.isEmpty ? nil : all.reduce(0, +) / Double(all.count) }
        let record = BreathingRecord(
            date: start, minutes: Date.now.timeIntervalSince(start) / 60,
            averageRate: average(rates), swing: average(swings)
        )
        isOver = true
        guard record.minutes >= 0.5 else { return dismiss() }
        model.notebook.contents.breathing.append(record)
        Task { await model.saveMindfulMinutes(from: start, to: .now) }
    }
}

import Charts
import SwiftUI

struct TodayView: View {
    @Environment(AppModel.self) private var model
    @State private var night: Night?
    @State private var heartRate: [Sample] = []
    @State private var energy: Double?
    @State private var showsHeart = false

    private let columns = [GridItem(.flexible(), alignment: .top), GridItem(.flexible(), alignment: .top)]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    SyncStatus()
                    if let night {
                        Card(title: "Last night") {
                            LazyVGrid(columns: columns, spacing: 16) {
                                Metric(
                                    name: "Asleep",
                                    value: night.segments.isEmpty ? nil : Format.duration(night.asleepS),
                                    note: night.efficiency.map { "\(Int($0 * 100)) % of time in bed" }
                                )
                                Metric(name: "Resting heart rate", value: Format.number(night.restingHeartRate), unit: "bpm")
                                Metric(name: "HRV", value: Format.number(night.hrvMs), unit: "ms", note: "RMSSD")
                                Metric(name: "Breathing", value: Format.number(night.respiratoryRate, digits: 1), unit: "/min")
                                Metric(name: "Blood oxygen", value: Format.number(night.oxygenPercent), unit: "%")
                                Metric(
                                    name: "Skin temperature", value: Format.signed(night.temperatureDeviationC), unit: "°C",
                                    note: night.temperatureDeviationC == nil ? "Needs four nights" : "Compared with your usual"
                                )
                            }
                        }
                    } else if !model.isBusy {
                        ContentUnavailableView(
                            "No night yet", systemImage: "moon.zzz",
                            description: Text("Wear the ring to bed and sync in the morning.")
                        )
                    }
                    Card(title: "Heart rate, last 24 hours") {
                        if heartRate.isEmpty {
                            Text("Nothing measured yet.").foregroundStyle(.secondary)
                        } else {
                            HeartRateChart(samples: heartRate, range: Date(timeIntervalSinceNow: -86_400)...Date.now)
                        }
                    }
                    Card {
                        Metric(
                            name: "Active energy today", value: Format.number(energy), unit: "kcal",
                            note: energy == nil ? "Needs your weight and date of birth from Apple Health" : nil
                        )
                    }
                }
                .padding(16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Today")
            .toolbar {
                Button("Live heart rate", systemImage: "waveform.path.ecg") { showsHeart = true }
            }
            .refreshable { await model.sync() }
            .sheet(isPresented: $showsHeart) { LiveHeartView() }
            .task(id: model.dataVersion) { load() }
        }
    }

    private func load() {
        guard let store = model.store else { return }
        let now = Date.now
        let dayAgo = now.addingTimeInterval(-86_400)
        night = try? store.nights(fromMs: dayAgo.ms, toMs: now.ms).max { $0.asleepS < $1.asleepS }
        heartRate = (try? store.samples(kind: .heartRate, fromMs: dayAgo.ms, toMs: now.ms)) ?? []
        let midnight = Calendar.current.startOfDay(for: now)
        let today = (try? store.samples(kind: .activeEnergy, fromMs: midnight.ms, toMs: now.ms)) ?? []
        energy = today.isEmpty ? nil : today.map(\.value).reduce(0, +)
    }
}

struct SyncStatus: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 8) {
            if model.isBusy { ProgressView().controlSize(.small) }
            Text(text).font(.subheadline).foregroundStyle(.secondary)
            Spacer()
            if model.setup == .sample {
                Text("Sample data").font(.caption.weight(.semibold))
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(.quaternary, in: .capsule)
            }
            if !model.isBusy {
                Button("Sync") { Task { await model.sync() } }.font(.subheadline.weight(.semibold))
            }
        }
    }

    private var text: String {
        switch model.activity {
        case .connecting: "Connecting to your ring…"
        case .downloading(let events): "Downloading, \(events.formatted()) readings so far"
        case .analyzing: "Working out your nights…"
        case .none:
            if let last = model.lastSync {
                "Synced \(last.formatted(.relative(presentation: .named)))"
            } else {
                "Not synced yet"
            }
        }
    }
}

/// A line that breaks where the ring did not measure.
struct HeartRateChart: View {
    let samples: [Sample]
    let range: ClosedRange<Date>
    @State private var selected: Date?

    private func hasRoomForLabel(at time: Date) -> Bool {
        let length = range.upperBound.timeIntervalSince(range.lowerBound)
        return range.upperBound.timeIntervalSince(time) > length * 0.1
    }

    private struct Point: Identifiable {
        let id: Int64
        let time: Date
        let bpm: Double
        let run: Int
    }

    private var points: [Point] {
        var run = 0
        var previous: Int64?
        return samples.map { sample in
            if let previous, sample.startMs - previous > 15 * 60_000 { run += 1 }
            previous = sample.startMs
            return Point(id: sample.startMs, time: sample.start, bpm: sample.value, run: run)
        }
    }

    private var pick: Sample? {
        guard let selected else { return nil }
        return samples.min {
            abs($0.start.timeIntervalSince(selected)) < abs($1.start.timeIntervalSince(selected))
        }
    }

    var body: some View {
        let low = samples.map(\.value).min() ?? 40, high = samples.map(\.value).max() ?? 100
        VStack(alignment: .leading, spacing: 8) {
            Group {
                if let pick {
                    Text("\(Int(pick.value.rounded())) bpm at \(pick.start.formatted(date: .omitted, time: .shortened))")
                } else {
                    Text("\(Int(low.rounded())) to \(Int(high.rounded())) bpm")
                }
            }
            .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
            Chart {
                ForEach(points) { point in
                    LineMark(
                        x: .value("Time", point.time), y: .value("bpm", point.bpm),
                        series: .value("Run", point.run)
                    )
                    .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                    // The chart is described as a whole. Reading out every minute helps nobody and
                    // takes the system seconds to prepare.
                    .accessibilityHidden(true)
                }
                if let pick {
                    RuleMark(x: .value("Time", pick.start)).foregroundStyle(.secondary).lineStyle(.init(lineWidth: 1))
                    PointMark(x: .value("Time", pick.start), y: .value("bpm", pick.value)).symbolSize(70)
                }
            }
            .chartXScale(domain: range)
            .chartYScale(domain: (low - 5)...(high + 5))
            .chartXSelection(value: $selected)
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { value in
                    AxisGridLine().foregroundStyle(Color.gridline)
                    // A label starts at its line, so one close to the end would be cut off.
                    if let time = value.as(Date.self), hasRoomForLabel(at: time) {
                        AxisValueLabel(format: .dateTime.hour())
                    }
                }
            }
            .chartYAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                    AxisGridLine().foregroundStyle(Color.gridline)
                    AxisValueLabel()
                }
            }
            .frame(height: 180)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Heart rate chart, \(Int(low.rounded())) to \(Int(high.rounded())) bpm")
        }
    }
}

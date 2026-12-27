import Charts
import SwiftUI

struct SleepView: View {
    @Environment(AppModel.self) private var model
    @State private var nights: [Night] = []
    @State private var shown: Int64?
    @State private var heartRate: [Sample] = []

    private var index: Int? { nights.firstIndex { $0.id == shown } }

    var body: some View {
        NavigationStack {
            ScrollView {
                if let index {
                    let night = nights[index]
                    VStack(spacing: 16) {
                        header(index)
                        Card {
                            if night.segments.isEmpty {
                                Text("The ring did not record enough to tell the sleep stages apart.")
                                    .foregroundStyle(.secondary)
                            } else {
                                Metric(name: "Asleep", value: Format.duration(night.asleepS))
                                Hypnogram(night: night)
                                StageTable(night: night)
                            }
                        }
                        if !heartRate.isEmpty {
                            Card(title: "Heart rate") {
                                HeartRateChart(samples: heartRate, range: night.start...night.end)
                            }
                        }
                        Card(title: "Averages") { averages(night) }
                    }
                    .padding(16)
                } else {
                    ContentUnavailableView(
                        "No nights yet", systemImage: "moon.zzz",
                        description: Text("Wear the ring to bed and sync in the morning.")
                    )
                    .padding(.top, 80)
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Sleep")
            .task(id: model.dataVersion) { loadNights() }
            .task(id: "\(model.dataVersion)-\(shown ?? 0)") { loadHeartRate() }
        }
    }

    private func header(_ index: Int) -> some View {
        HStack {
            Button("Earlier night", systemImage: "chevron.left") { shown = nights[index - 1].id }
                .disabled(index == 0)
            Spacer()
            VStack(spacing: 2) {
                Text(nights[index].end.formatted(.dateTime.weekday(.wide).day().month())).font(.headline)
                Text("\(nights[index].start.formatted(date: .omitted, time: .shortened)) to \(nights[index].end.formatted(date: .omitted, time: .shortened))")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Later night", systemImage: "chevron.right") { shown = nights[index + 1].id }
                .disabled(index == nights.count - 1)
        }
        .labelStyle(.iconOnly)
        .font(.title3)
    }

    private func averages(_ night: Night) -> some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 16) {
            Metric(name: "Heart rate", value: Format.number(night.averageHeartRate), unit: "bpm")
            Metric(name: "HRV", value: Format.number(night.hrvMs), unit: "ms")
            Metric(name: "Breathing", value: Format.number(night.respiratoryRate, digits: 1), unit: "/min")
            Metric(name: "Blood oxygen", value: Format.number(night.oxygenPercent), unit: "%")
            Metric(name: "Skin temperature", value: Format.number(night.temperatureC, digits: 1), unit: "°C")
            Metric(name: "Efficiency", value: night.efficiency.map { "\(Int($0 * 100))" }, unit: "%")
        }
    }

    private func loadNights() {
        let wasLast = shown == nil || shown == nights.last?.id
        nights = (try? model.store?.nights(fromMs: 0, toMs: .max)) ?? []
        if wasLast || index == nil { shown = nights.last?.id }
    }

    private func loadHeartRate() {
        guard let index, let store = model.store else { return heartRate = [] }
        let night = nights[index]
        heartRate = (try? store.samples(kind: .heartRate, fromMs: night.startMs, toMs: night.endMs)) ?? []
    }
}

struct Hypnogram: View {
    let night: Night

    var body: some View {
        Chart(night.segments, id: \.startMs) { segment in
            RectangleMark(
                xStart: .value("From", Date(ms: segment.startMs)),
                xEnd: .value("To", Date(ms: segment.endMs)),
                y: .value("Stage", segment.stage.name),
                height: .ratio(0.62)
            )
            .foregroundStyle(segment.stage.color)
            .cornerRadius(2)
        }
        .chartYScale(domain: SleepStage.allCases.map(\.name))
        .chartXScale(domain: night.start...night.end)
        .chartXAxis {
            AxisMarks(values: .stride(by: .hour, count: 2)) { _ in
                AxisGridLine().foregroundStyle(Color.gridline)
                AxisValueLabel(format: .dateTime.hour())
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading) { _ in AxisValueLabel() }
        }
        .frame(height: 170)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Sleep stages through the night")
    }
}

struct StageTable: View {
    let night: Night

    var body: some View {
        VStack(spacing: 8) {
            row(.awake, night.awakeS)
            row(.rem, night.remS)
            row(.light, night.lightS)
            row(.deep, night.deepS)
        }
        .font(.subheadline)
    }

    private func row(_ stage: SleepStage, _ seconds: Int64) -> some View {
        HStack {
            RoundedRectangle(cornerRadius: 3).fill(stage.color).frame(width: 12, height: 12)
            Text(stage.name)
            Spacer()
            Text(Format.duration(seconds)).foregroundStyle(.secondary).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }
}

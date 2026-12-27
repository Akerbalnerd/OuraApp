import Charts
import SwiftUI

struct TrendsView: View {
    @Environment(AppModel.self) private var model
    @State private var days = 14
    @State private var nights: [Night] = []

    private struct Trend: Identifiable {
        let name: String
        let unit: String
        var digits = 0
        let value: (Night) -> Double?
        var id: String { name }
    }

    private static let trends = [
        Trend(name: "Time asleep", unit: "h", digits: 1) { $0.segments.isEmpty ? nil : Double($0.asleepS) / 3600 },
        Trend(name: "Resting heart rate", unit: "bpm") { $0.restingHeartRate },
        Trend(name: "HRV", unit: "ms") { $0.hrvMs },
        Trend(name: "Breathing", unit: "/min", digits: 1) { $0.respiratoryRate },
        Trend(name: "Blood oxygen", unit: "%", digits: 1) { $0.oxygenPercent },
        Trend(name: "Skin temperature", unit: "°C", digits: 1) { $0.temperatureC },
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    Picker("Period", selection: $days) {
                        Text("2 weeks").tag(14)
                        Text("1 month").tag(30)
                        Text("3 months").tag(90)
                    }
                    .pickerStyle(.segmented)
                    ForEach(Self.trends) { trend in
                        TrendCard(
                            name: trend.name, unit: trend.unit, digits: trend.digits, days: days,
                            points: nights.compactMap { night in
                                trend.value(night).map { (Calendar.current.startOfDay(for: night.end), $0) }
                            }
                        )
                    }
                }
                .padding(16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Trends")
            .task(id: "\(days)-\(model.dataVersion)") { load() }
        }
    }

    private func load() {
        let from = Calendar.current.date(byAdding: .day, value: -days, to: .now) ?? .now
        let all = (try? model.store?.nights(fromMs: from.ms, toMs: .max)) ?? []
        // One value per day: a nap must not stand next to the night.
        let byDay = Dictionary(grouping: all) { Calendar.current.startOfDay(for: $0.end) }
        nights = byDay.values
            .compactMap { $0.max { $0.endMs - $0.startMs < $1.endMs - $1.startMs } }
            .sorted { $0.startMs < $1.startMs }
    }
}

private struct TrendCard: View {
    let name: String
    let unit: String
    let digits: Int
    let days: Int
    let points: [(day: Date, value: Double)]
    @State private var selected: Date?

    private var pick: (day: Date, value: Double)? {
        guard let selected else { return nil }
        return points.min {
            abs($0.day.timeIntervalSince(selected)) < abs($1.day.timeIntervalSince(selected))
        }
    }

    var body: some View {
        Card {
            if points.isEmpty {
                Metric(name: name, value: nil)
            } else {
                let average = points.map(\.value).reduce(0, +) / Double(points.count)
                Metric(
                    name: name, value: Format.number(pick?.value ?? average, digits: digits), unit: unit,
                    note: pick.map { $0.day.formatted(.dateTime.weekday().day().month()) } ?? "Average"
                )
                chart
            }
        }
    }

    private var chart: some View {
        let low = points.map(\.value).min() ?? 0, high = points.map(\.value).max() ?? 1
        let margin = max((high - low) * 0.2, 0.5)
        let today = Calendar.current.startOfDay(for: .now)
        let first = Calendar.current.date(byAdding: .day, value: -days, to: today) ?? today
        return Chart {
            ForEach(points, id: \.day) { point in
                LineMark(x: .value("Day", point.day), y: .value(name, point.value))
                    .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                if days <= 30 {
                    PointMark(x: .value("Day", point.day), y: .value(name, point.value)).symbolSize(50)
                }
            }
            if let pick {
                RuleMark(x: .value("Day", pick.day)).foregroundStyle(.secondary).lineStyle(.init(lineWidth: 1))
            }
        }
        .chartXScale(domain: first...today, range: .plotDimension(padding: 6))
        .chartYScale(domain: (low - margin)...(high + margin))
        .chartXSelection(value: $selected)
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                AxisGridLine().foregroundStyle(Color.gridline)
                AxisValueLabel(format: .dateTime.day().month(.abbreviated))
            }
        }
        .chartYAxis {
            AxisMarks(values: .automatic(desiredCount: 3)) { _ in
                AxisGridLine().foregroundStyle(Color.gridline)
                AxisValueLabel()
            }
        }
        .frame(height: 120)
    }
}

import Charts
import SwiftUI

struct TrendsView: View {
    @Environment(AppModel.self) private var model
    @State private var days = 14
    @State private var nights: [Night] = []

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
                    ForEach(NightMeasure.allCases) { measure in
                        TrendCard(
                            name: measure.name, unit: measure.unit, digits: measure.digits, days: days,
                            points: nights.compactMap { night in
                                measure.value(night).map { (Calendar.current.startOfDay(for: night.end), $0) }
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
        nights = (try? model.store?.mainNights(from: from)) ?? []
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

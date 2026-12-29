import Charts
import SwiftUI

struct ExperimentsView: View {
    @Environment(AppModel.self) private var model
    @State private var daysAgo = 1
    @State private var nights: [Night] = []
    @State private var addsTag = false
    @State private var newTag = ""

    private var notebook: Notebook { model.notebook }
    private var evening: Evening { Evening(daysAgo: daysAgo) }

    var body: some View {
        List {
            Section {
                eveningPicker
                ForEach(notebook.contents.tags, id: \.self) { tag in
                    Toggle(tag, isOn: Binding(
                        get: { notebook.contents.evenings[evening.key]?.contains(tag) == true },
                        set: { set(tag, to: $0) }
                    ))
                }
                if let logged = notebook.contents.evenings[evening.key] {
                    if logged.isEmpty {
                        Label("Logged: none of these", systemImage: "checkmark").foregroundStyle(.secondary)
                    }
                    Button("Clear this evening", role: .destructive) {
                        notebook.contents.evenings[evening.key] = nil
                    }
                } else {
                    Button("None of these") { notebook.contents.evenings[evening.key] = [] }
                }
            } header: {
                Text("What happened that evening?")
            } footer: {
                Text("Log the ordinary evenings too. Nights are only compared when you logged the evening before.")
            }
            Section {
                ForEach(notebook.contents.tags, id: \.self) { tag in
                    let groups = NightGroups(tag: tag, nights: nights, evenings: notebook.contents.evenings)
                    NavigationLink {
                        ExperimentView(tag: tag, groups: groups)
                    } label: {
                        LabeledContent(tag, value: "\(groups.with.count) with, \(groups.without.count) without")
                    }
                }
                .onDelete { notebook.contents.tags.remove(atOffsets: $0) }
                Button("Add something to track", systemImage: "plus") { addsTag = true }
            } header: {
                Text("Results")
            }
        }
        .navigationTitle("Experiments")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: model.dataVersion) { nights = (try? model.store?.mainNights()) ?? [] }
        .alert("What do you want to track?", isPresented: $addsTag) {
            TextField("For example: Magnesium", text: $newTag)
            Button("Add") {
                let tag = newTag.trimmingCharacters(in: .whitespacesAndNewlines)
                if !tag.isEmpty, !notebook.contents.tags.contains(tag) { notebook.contents.tags.append(tag) }
                newTag = ""
            }
            Button("Cancel", role: .cancel) { newTag = "" }
        }
    }

    private var eveningPicker: some View {
        HStack {
            Button("Day before", systemImage: "chevron.left") { daysAgo += 1 }
            Spacer()
            Text(daysAgo == 0 ? "Today" : evening.day.formatted(.dateTime.weekday(.wide).day().month()))
                .font(.headline)
            Spacer()
            Button("Day after", systemImage: "chevron.right") { daysAgo -= 1 }.disabled(daysAgo == 0)
        }
        .labelStyle(.iconOnly)
        // Otherwise a tap anywhere in the row presses both.
        .buttonStyle(.borderless)
    }

    private func set(_ tag: String, to on: Bool) {
        var tags = notebook.contents.evenings[evening.key] ?? []
        if on { tags.insert(tag) } else { tags.remove(tag) }
        notebook.contents.evenings[evening.key] = tags
    }
}

struct NightGroups {
    var with: [Night] = []
    var without: [Night] = []

    init(tag: String, nights: [Night], evenings: [String: Set<String>]) {
        for night in nights {
            guard let tags = evenings[Evening(before: night).key] else { continue }
            if tags.contains(tag) { with.append(night) } else { without.append(night) }
        }
    }
}

private struct ExperimentView: View {
    let tag: String
    let groups: NightGroups

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                if groups.with.count < 3 || groups.without.count < 3 {
                    ContentUnavailableView(
                        "Not enough nights yet", systemImage: "flask",
                        description: Text("This needs at least three nights with “\(tag)” and three without. Ten of each give a much better answer.")
                    )
                } else {
                    ForEach(NightMeasure.allCases) { MeasureResult(measure: $0, groups: groups) }
                    Text("“Clear” means that chance alone would give such a difference in fewer than 1 of 20 comparisons. With six measures one can still look clear by luck, and a difference does not prove the cause.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(tag)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct MeasureResult: View {
    let measure: NightMeasure
    let groups: NightGroups

    private struct Dot: Identifiable {
        let id: Int64
        let group: String
        let value: Double
    }

    var body: some View {
        let with = groups.with.compactMap(measure.value), without = groups.without.compactMap(measure.value)
        if let result = compareNights(with: with, without: without) {
            let isClear = result.low > 0 || result.high < 0
            Card {
                Metric(
                    name: measure.name,
                    value: measure.signedText(result.meanWith - result.meanWithout),
                    note: isClear ? "Clear difference" : "No clear difference"
                )
                Chart(dots) { dot in
                    PointMark(x: .value(measure.name, dot.value), y: .value("Nights", dot.group))
                        .foregroundStyle(Color.accentColor.opacity(0.6))
                        .symbolSize(60)
                }
                .chartYScale(domain: ["With", "Without"])
                .chartXScale(domain: .automatic(includesZero: false))
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                        AxisGridLine().foregroundStyle(Color.gridline)
                        AxisValueLabel()
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading) { _ in AxisValueLabel() }
                }
                .frame(height: 80)
                .accessibilityHidden(true)
                Text("On average \(measure.text(result.meanWith)) with and \(measure.text(result.meanWithout)) without. The real difference is probably between \(measure.signedText(result.low)) and \(measure.signedText(result.high)).")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var dots: [Dot] {
        [("With", groups.with), ("Without", groups.without)].flatMap { group, nights in
            nights.compactMap { night in
                measure.value(night).map { Dot(id: night.id, group: group, value: $0) }
            }
        }
    }
}

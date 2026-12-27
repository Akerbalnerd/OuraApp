import AppIntents

struct SyncRingIntent: AppIntent {
    static let title: LocalizedStringResource = "Sync Ring"
    static let description = IntentDescription("Downloads what your ring recorded and works out your nights.")

    @MainActor
    func perform() async throws -> some IntentResult {
        let model = AppModel.shared
        model.openSaved()
        guard model.setup == .ring else { throw ShortcutProblem.noRing }
        guard await model.sync(quietly: true) else { throw ShortcutProblem.notReached }
        return .result()
    }
}

struct LastNightIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Last Night"
    static let description = IntentDescription("Gives one number from last night, for use in an If action. Run Sync Ring first to have the newest.")

    @Parameter(title: "Measure", default: .restingHeartRate)
    var measure: NightMeasure

    @Parameter(title: "Difference from my usual", default: false)
    var comparesWithUsual: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Get \(\.$measure) of last night") { \.$comparesWithUsual }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Double> {
        let model = AppModel.shared
        model.openSaved()
        guard model.setup == .ring, let store = model.store else { throw ShortcutProblem.noRing }
        let nights = try store.mainNights()
        guard let last = nights.last, last.end.timeIntervalSinceNow > -86_400, let value = measure.value(last) else {
            throw ShortcutProblem.noNight
        }
        guard comparesWithUsual else { return .result(value: value) }
        guard let difference = differenceFromUsual(values: nights.compactMap(measure.value)) else {
            throw ShortcutProblem.tooFewNights
        }
        return .result(value: difference)
    }
}

enum ShortcutProblem: Error, CustomLocalizedStringResourceConvertible {
    case noRing, notReached, noNight, tooFewNights

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .noRing: "No ring is set up in OuraApp."
        case .notReached: "The ring could not be synced. Is it nearby?"
        case .noNight: "There is no night from the last 24 hours yet. Sync the ring first."
        case .tooFewNights: "Your usual needs at least three earlier nights."
        }
    }
}

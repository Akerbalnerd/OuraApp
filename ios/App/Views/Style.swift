import SwiftUI

extension Color {
    init(light: UInt32, dark: UInt32) {
        self.init(uiColor: UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat(hex >> 16 & 0xff) / 255, green: CGFloat(hex >> 8 & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255, alpha: 1
            )
        })
    }

    static let gridline = Color(light: 0xE7E7E7, dark: 0x303030)
}

extension SleepStage: CaseIterable {
    /// From the top of the chart down.
    public static var allCases: [SleepStage] { [.awake, .rem, .light, .deep] }

    var name: String {
        switch self {
        case .awake: "Awake"
        case .rem: "REM"
        case .light: "Light"
        case .deep: "Deep"
        }
    }

    /// Checked for colour-blind separation between neighbours, in both appearances.
    var color: Color {
        switch self {
        case .awake: Color(light: 0xF47230, dark: 0xE76624)
        case .rem: Color(light: 0x00B894, dark: 0x00A888)
        case .light: Color(light: 0x519CED, dark: 0x5C9FE6)
        case .deep: Color(light: 0x4A34B8, dark: 0x7A5CF0)
        }
    }
}

struct Card<Content: View>: View {
    var title: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title { Text(title).font(.headline) }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 16))
    }
}

/// One number with its name and, if there is something to compare with, a note.
struct Metric: View {
    let name: String
    let value: String?
    var unit = ""
    var note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).font(.subheadline).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value ?? "–").font(.title2.weight(.semibold)).monospacedDigit()
                if value != nil, !unit.isEmpty {
                    Text(unit).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

enum Format {
    static func duration(_ seconds: Int64) -> String {
        let minutes = (seconds + 30) / 60
        return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min"
    }

    static func number(_ value: Double?, digits: Int = 0) -> String? {
        value.map { $0.formatted(.number.precision(.fractionLength(digits))) }
    }

    static func signed(_ value: Double?) -> String? {
        value.map {
            $0.formatted(.number.precision(.fractionLength(1)).sign(strategy: .always(includingZero: false)))
        }
    }
}

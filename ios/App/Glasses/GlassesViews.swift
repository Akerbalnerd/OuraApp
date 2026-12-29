import SwiftUI

/// What the glasses show, with every line as wide as Frame draws it. Its own font looks different.
struct GlassesPreview: View {
    let page: FramePage

    var body: some View {
        Canvas { context, size in
            let scale = size.width / 640
            context.scaleBy(x: scale, y: scale)
            for block in page.blocks {
                context.fill(
                    Path(CGRect(
                        x: Double(block.x) - 1, y: Double(block.y) - 1,
                        width: Double(block.width), height: Double(block.height))),
                    with: .color(.white))
            }
            for line in page.texts {
                let text = context.resolve(Text(line.text).font(.system(size: 42)).foregroundStyle(line.color.color))
                var place = context
                place.translateBy(x: Double(line.x) - 1, y: Double(line.y) - 1)
                place.scaleBy(x: Double(line.width) / max(1, text.measure(in: CGSize(width: 5000, height: 100)).width), y: 1)
                place.draw(text, at: .zero, anchor: .topLeading)
            }
        }
        .aspectRatio(640 / 400, contentMode: .fit)
        .padding(12)
        .background(.black, in: .rect(cornerRadius: 16))
        .accessibilityElement()
        .accessibilityLabel(page.texts.map(\.text).joined(separator: " "))
        .accessibilityIdentifier("glasses-preview")
    }
}

private extension FrameColor {
    var color: Color {
        switch self {
        case .white: .white
        case .yellow: Color(red: 0.97, green: 0.89, blue: 0.42)
        case .skyBlue: Color(red: 0.19, green: 0.64, blue: 0.95)
        }
    }
}

/// Connects the glasses, and says how they and the ring are used.
struct GlassesSection: View {
    let controls: String
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Section {
            LabeledContent("Frame", value: status)
            switch model.glasses.state {
            case .off: Button("Connect to Frame") { model.glasses.connect() }
            default: Button("Disconnect", role: .destructive) { model.glasses.disconnect() }
            }
            if let problem = model.glasses.problem {
                Text(problem).font(.subheadline).foregroundStyle(.secondary)
            }
            if model.hasRingForGlasses {
                Toggle("Control with the ring", isOn: $model.controlsGlassesWithRing)
                    .disabled(model.alarm.isSet)
            }
        } header: {
            Text("Glasses")
        } footer: {
            if !model.hasRingForGlasses {
                Text("Tap the glasses to control them. With your own ring connected, you can use the ring as well.")
            } else {
                Text(model.alarm.isSet ? "The ring is busy with the smart alarm. Tap the glasses instead." : controls)
            }
        }
    }

    private var status: String {
        switch model.glasses.state {
        case .off: "Not connected"
        case .searching: "Searching…"
        case .preparing: "Connecting…"
        case .connected: "Connected"
        case .lost: "Out of reach"
        }
    }
}

import SwiftUI

struct RingView: View {
    @Environment(AppModel.self) private var model
    @State private var confirmsRemoval = false
    @State private var changing: UInt8?

    var body: some View {
        NavigationStack {
            List {
                if let ring = model.ring {
                    Section {
                        LabeledContent("Battery", value: "\(ring.battery) %\(ring.charging ? ", charging" : "")")
                        if let color = ring.color { LabeledContent("Color", value: color) }
                        if let size = ring.size { LabeledContent("Size", value: "\(size)") }
                        LabeledContent("Firmware", value: ring.firmware)
                        LabeledContent("Serial number", value: ring.serial)
                    } header: {
                        Text(ring.model)
                    }
                }
                Section {
                    if !model.canUseHealth {
                        Text("Sample data is never added to Apple Health.").foregroundStyle(.secondary)
                    } else if model.health.isConnected {
                        LabeledContent("Connected") {
                            Text(model.health.lastExport.map { "Updated \($0.formatted(.relative(presentation: .named)))" } ?? "")
                        }
                    } else {
                        Button("Connect Apple Health") { Task { await model.connectHealth() } }
                    }
                } header: {
                    Text("Apple Health")
                } footer: {
                    if model.canUseHealth {
                        Text("You choose what is shared in the Health app, under your picture › Apps.")
                    }
                }
                if !model.features.isEmpty {
                    Section {
                        ForEach(model.features, id: \.id) { feature in
                            if let enabled = feature.enabled {
                                Toggle(feature.name, isOn: Binding(get: { enabled }, set: { change(feature, to: $0) }))
                                    .disabled(changing != nil || model.isBusy)
                            }
                        }
                    } header: {
                        Text("Measurements")
                    } footer: {
                        Text("What the ring measures by itself. Fewer measurements make the battery last longer.")
                    }
                }
                Section {
                    if model.setup == .ring {
                        NavigationLink("Ring key") { KeyView() }
                    }
                    Button(model.setup == .sample ? "Leave sample data" : "Remove ring", role: .destructive) {
                        if model.setup == .sample { model.removeRing() } else { confirmsRemoval = true }
                    }
                    .disabled(model.isBusy)
                }
            }
            .navigationTitle("Ring")
            .confirmationDialog("Remove this ring?", isPresented: $confirmsRemoval, titleVisibility: .visible) {
                Button("Remove ring", role: .destructive) { model.removeRing() }
            } message: {
                Text("Deletes the ring's key and data from this app. Without a copy of the key you have to factory-reset the ring to use it again. Apple Health keeps what was added.")
            }
        }
    }

    private func change(_ feature: FeatureState, to enabled: Bool) {
        changing = feature.id
        Task {
            await model.setFeature(feature, enabled: enabled)
            changing = nil
        }
    }
}

private struct KeyView: View {
    var body: some View {
        List {
            Section {
                if let key = RingKey.load() {
                    Text(key.hex).font(.body.monospaced()).textSelection(.enabled)
                }
            } footer: {
                Text("This key opens your ring. Keep a copy in a password manager: if this iPhone is lost and you have no copy, the ring needs a factory reset. The open_oura tools accept it as a key file.")
            }
        }
        .navigationTitle("Ring key")
        .navigationBarTitleDisplayMode(.inline)
    }
}

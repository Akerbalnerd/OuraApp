import SwiftUI

struct WelcomeView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Your ring, your data").font(.largeTitle.bold())
                        Text("Reads your Oura ring over Bluetooth and keeps everything on this iPhone and in Apple Health. No account, no cloud.")
                            .foregroundStyle(.secondary)
                    }
                    VStack(spacing: 12) {
                        NavigationLink { PairView() } label: {
                            Choice(
                                icon: "circle.circle", title: "Pair a ring",
                                detail: "For a new ring, or one you have factory-reset."
                            )
                        }
                        NavigationLink { ExistingKeyView() } label: {
                            Choice(
                                icon: "key", title: "Use a ring key",
                                detail: "For a ring you already paired with this app or with open_oura."
                            )
                        }
                        Button { Task { await model.showSampleData() } } label: {
                            Choice(
                                icon: "sparkles", title: "Look around with sample data",
                                detail: "A simulated ring with a week of invented data."
                            )
                        }
                    }
                    .buttonStyle(.plain)
                    Text("Not made or endorsed by Oura. Not a medical device.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .padding(20)
            }
            .background(Color(.systemGroupedBackground))
        }
    }

    private struct Choice: View {
        let icon: String
        let title: String
        let detail: String

        var body: some View {
            HStack(spacing: 16) {
                Image(systemName: icon).font(.title2).foregroundStyle(.tint).frame(width: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            }
            .padding(16)
            .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 16))
            .contentShape(.rect)
        }
    }
}

struct PairView: View {
    @Environment(AppModel.self) private var model
    @State private var isWorking = false
    @State private var confirmed = false

    var body: some View {
        Form {
            Section {
                Label("The ring stops working with the Oura app. To go back, factory-reset it and set it up there again.", systemImage: "exclamationmark.triangle")
                Label("A reset erases what is still on the ring. Open the Oura app and let it sync before you reset.", systemImage: "arrow.triangle.2.circlepath")
            } header: {
                Text("Before you start")
            }
            Section {
                Text("1. In the Oura app, open the ring's settings and choose the factory reset.")
                Text("2. Close the Oura app. In Settings › Bluetooth, forget the ring if it is listed.")
                Text("3. Put the ring on its charger next to this iPhone.")
                Text("4. Tap Pair, and accept when iOS asks to pair.")
            } header: {
                Text("Steps")
            }
            Section {
                Toggle("The ring is reset and I understand it leaves the Oura app", isOn: $confirmed)
                Button {
                    Task {
                        isWorking = true
                        defer { isWorking = false }
                        do {
                            try await model.pairNewRing()
                            await model.sync()
                        } catch {
                            model.problem = error.localizedDescription
                        }
                    }
                } label: {
                    if isWorking {
                        HStack(spacing: 8) { ProgressView(); Text("Looking for your ring…") }
                    } else {
                        Text("Pair")
                    }
                }
                .disabled(!confirmed || isWorking)
            }
        }
        .navigationTitle("Pair a ring")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(isWorking)
    }
}

struct ExistingKeyView: View {
    @Environment(AppModel.self) private var model
    @State private var text = ""
    @State private var isWorking = false

    var body: some View {
        Form {
            Section {
                TextField("32 letters and digits", text: $text, axis: .vertical)
                    .font(.body.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("Ring key")
            } footer: {
                Text("The open_oura command line tool saves it in a file when it pairs. This app shows it under Ring › Ring key.")
            }
            Button {
                guard let key = RingKey.parse(text) else { return }
                Task {
                    isWorking = true
                    defer { isWorking = false }
                    do {
                        try await model.addRing(key: key)
                        await model.sync()
                    } catch {
                        model.problem = error.localizedDescription
                    }
                }
            } label: {
                if isWorking {
                    HStack(spacing: 8) { ProgressView(); Text("Looking for your ring…") }
                } else {
                    Text("Connect")
                }
            }
            .disabled(RingKey.parse(text) == nil || isWorking)
        }
        .navigationTitle("Use a ring key")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(isWorking)
    }
}

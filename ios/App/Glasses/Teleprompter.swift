import Observation
import SwiftUI
import UniformTypeIdentifiers

struct Script: Codable, Identifiable {
    var id = UUID()
    var title = ""
    var text = ""

    var name: String { title.isEmpty ? "Untitled" : title }
}

/// Shows a script page by page on the glasses.
@MainActor @Observable
final class Teleprompter {
    private(set) var pages: [PrompterPage] = []
    private(set) var index = 0
    private(set) var isRunning = false
    private(set) var isHidden = false
    /// Turns the pages by itself at this speed. 0 waits for a tap.
    private(set) var wordsPerMinute = 0

    @ObservationIgnored private let glasses: FrameGlasses
    @ObservationIgnored private var turning: Task<Void, Never>?

    init(glasses: FrameGlasses) {
        self.glasses = glasses
    }

    func start(_ script: Script, wordsPerMinute: Int) {
        pages = prompterPages(script: script.text)
        guard !pages.isEmpty else { return }
        self.wordsPerMinute = wordsPerMinute
        index = 0
        isHidden = false
        isRunning = true
        update()
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        turning?.cancel()
        glasses.show(FrameGlasses.blank)
    }

    func turn(by pages: Int) {
        guard isRunning else { return }
        // The first tap after hiding only brings the text back.
        if isHidden { isHidden = false } else { index = min(max(index + pages, 0), self.pages.count - 1) }
        update()
    }

    /// Also pauses the pages that turn by themselves.
    func toggleHidden() {
        guard isRunning else { return }
        isHidden.toggle()
        update()
    }

    func handle(_ gesture: Gesture) {
        switch gesture {
        case .doubleTap: turn(by: 1)
        case .tripleTap: turn(by: -1)
        case .shake: toggleHidden()
        }
    }

    private func update() {
        turning?.cancel()
        glasses.show(isHidden ? FrameGlasses.blank : pages[index].page)
        guard wordsPerMinute > 0, !isHidden, index < pages.count - 1 else { return }
        let seconds = max(2, Double(pages[index].words) * 60 / Double(wordsPerMinute))
        turning = Task {
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { turn(by: 1) }
        }
    }
}

struct TeleprompterView: View {
    @Environment(AppModel.self) private var model
    @State private var opened: UUID?

    var body: some View {
        List {
            Section {
                ForEach(model.notebook.contents.scripts) { script in
                    NavigationLink(script.name) { ScriptView(id: script.id) }
                }
                .onDelete { model.notebook.contents.scripts.remove(atOffsets: $0) }
                Button("New script", systemImage: "plus") {
                    let script = Script()
                    model.notebook.contents.scripts.append(script)
                    opened = script.id
                }
            } header: {
                Text("Scripts")
            } footer: {
                Text("Your scripts stay on this iPhone.")
            }
            GlassesSection(
                controls: "Double tap the ring for the next page, triple tap to go back, shake to hide the text. A tap on the glasses also turns the page.")
        }
        .navigationTitle("Teleprompter")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $opened) { ScriptView(id: $0) }
    }
}

private struct ScriptView: View {
    let id: UUID
    @Environment(AppModel.self) private var model
    @AppStorage("prompterSpeed") private var wordsPerMinute = 0
    @State private var isImporting = false
    @State private var isRunning = false

    private var script: Binding<Script> {
        Binding(
            get: { model.notebook.contents.scripts.first { $0.id == id } ?? Script(id: id) },
            set: { new in
                guard let index = model.notebook.contents.scripts.firstIndex(where: { $0.id == id }) else { return }
                model.notebook.contents.scripts[index] = new
            }
        )
    }

    private var pages: [PrompterPage] { prompterPages(script: script.wrappedValue.text) }

    var body: some View {
        let pages = pages
        List {
            Section {
                GlassesPreview(page: pages.first?.page ?? FrameGlasses.blank)
                    .listRowInsets(EdgeInsets())
                Picker("Next page", selection: $wordsPerMinute) {
                    Text("When I tap").tag(0)
                    ForEach([100, 120, 140, 160], id: \.self) { Text("\($0) words a minute").tag($0) }
                }
                Button("Start") {
                    model.startPrompter(script.wrappedValue, wordsPerMinute: wordsPerMinute)
                    isRunning = true
                }
                .frame(maxWidth: .infinity)
                .disabled(pages.isEmpty)
            } footer: {
                if model.glasses.state == .off {
                    Text("Frame is not connected, so the text shows on this iPhone only.")
                }
            }
            Section("Script") {
                TextField("Title", text: script.title)
                TextField("Type or paste your text", text: script.text, axis: .vertical)
                    .lineLimit(6...)
                Button("Import a text file", systemImage: "doc") { isImporting = true }
            }
        }
        .navigationTitle(script.wrappedValue.name)
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.plainText]) { result in
            do { try load(result.get()) } catch { model.problem = error.localizedDescription }
        }
        .fullScreenCover(isPresented: $isRunning) { PrompterSession() }
    }

    private func load(_ file: URL) throws {
        let isScoped = file.startAccessingSecurityScopedResource()
        defer { if isScoped { file.stopAccessingSecurityScopedResource() } }
        var encoding = String.Encoding.utf8
        script.wrappedValue.text = try String(contentsOf: file, usedEncoding: &encoding)
        if script.wrappedValue.title.isEmpty {
            script.wrappedValue.title = file.deletingPathExtension().lastPathComponent
        }
    }
}

private struct PrompterSession: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let prompter = model.prompter
        NavigationStack {
            VStack(spacing: 24) {
                Spacer()
                GlassesPreview(page: model.glasses.page)
                HStack(spacing: 12) {
                    Button("Back", systemImage: "chevron.left") { prompter.turn(by: -1) }
                        .disabled(prompter.index == 0)
                    Button(prompter.isHidden ? "Show" : "Hide", systemImage: prompter.isHidden ? "eye" : "eye.slash") {
                        prompter.toggleHidden()
                    }
                    Button("Next", systemImage: "chevron.right") { prompter.turn(by: 1) }
                        .disabled(prompter.index >= prompter.pages.count - 1)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                Spacer()
                if model.isListening {
                    Text("The ring is listening: double tap for next, triple tap for back, shake to hide.")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            }
            .padding(20)
            .toolbar { Button("End") { dismiss() } }
        }
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            model.stopGlasses()
        }
    }
}

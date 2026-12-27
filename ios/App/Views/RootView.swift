import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Group {
            switch model.setup {
            case .loading: ProgressView()
            case .needed: WelcomeView()
            case .ring, .sample:
                TabView {
                    TodayView().tabItem { Label("Today", systemImage: "heart.text.square") }
                    SleepView().tabItem { Label("Sleep", systemImage: "bed.double") }
                    TrendsView().tabItem { Label("Trends", systemImage: "chart.xyaxis.line") }
                    ToolsView().tabItem { Label("Tools", systemImage: "wand.and.stars") }
                    RingView().tabItem { Label("Ring", systemImage: "circle.circle") }
                }
            }
        }
        .alert(
            "Something went wrong",
            isPresented: Binding(get: { model.problem != nil }, set: { if !$0 { model.problem = nil } })
        ) {
            Button("OK") {}
        } message: {
            Text(model.problem ?? "")
        }
    }
}

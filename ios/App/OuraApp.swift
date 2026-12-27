import BackgroundTasks
import SwiftUI
import UserNotifications

@main
struct OuraApp: App {
    @State private var model = AppModel.shared
    @Environment(\.scenePhase) private var phase

    init() {
        UNUserNotificationCenter.current().delegate = ForegroundNotifications.shared
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .task { await model.start() }
        }
        .onChange(of: phase) { _, phase in
            switch phase {
            case .active: Task { await model.syncIfStale() }
            case .background: BackgroundSync.schedule()
            default: break
            }
        }
        .backgroundTask(.appRefresh(BackgroundSync.identifier)) {
            BackgroundSync.schedule()
            await model.syncInBackground()
        }
    }
}

/// iOS decides when, and whether, these run. Usually it is a few times a day.
enum BackgroundSync {
    static let identifier = "com.akerbalnerd.ouraapp.sync"

    static func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 2 * 3600)
        try? BGTaskScheduler.shared.submit(request)
    }
}

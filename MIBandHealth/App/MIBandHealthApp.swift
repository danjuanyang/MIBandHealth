import SwiftUI

@main
struct MIBandHealthApp: App {
    @State private var app = AppState()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(app)
        }
    }
}

struct RootView: View {
    @Environment(AppState.self) private var app

    var body: some View {
        if app.isSignedIn {
            TabView {
                Tab("今日", systemImage: "leaf.fill") {
                    TodayView()
                }
                Tab("趋势", systemImage: "chart.line.uptrend.xyaxis") {
                    TrendsView()
                }
                Tab("活动", systemImage: "figure.run") {
                    ActivityView()
                }
                Tab("设置", systemImage: "gearshape.fill") {
                    SettingsView()
                }
            }
            .tabBarMinimizeBehavior(.onScrollDown)
            .tint(Palette.mint)
            .task {
                if app.phase == .signedIn, app.snapshot.syncedAt == nil {
                    await app.sync()
                }
            }
        } else {
            LoginView()
        }
    }
}

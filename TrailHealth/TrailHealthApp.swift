import SwiftUI
import ComposableArchitecture

@main
struct TrailHealthApp: App {
    var body: some Scene {
        WindowGroup {
            AppView(
                store: Store(initialState: AppFeature.State()) {
                    AppFeature()
                }
            )
        }
    }
}

// MARK: - Root view

struct AppView: View {
    @Bindable var store: StoreOf<AppFeature>

    var body: some View {
        TabView(selection: $store.selectedTab.sending(\.tabSelected)) {
            TrailListView(store: store.scope(state: \.trailList, action: \.trailList))
                .tabItem { Label("Explore", systemImage: "mountain.2.fill") }
                .tag(AppFeature.State.Tab.trails)

            RecommendView(store: store.scope(state: \.recommend, action: \.recommend))
                .tabItem { Label("For You", systemImage: "sparkles") }
                .tag(AppFeature.State.Tab.recommend)

            MapContainerView(store: store.scope(state: \.map, action: \.map))
                .tabItem { Label("Map", systemImage: "map.fill") }
                .tag(AppFeature.State.Tab.map)

            SessionView(store: store.scope(state: \.session, action: \.session))
                .tabItem { Label("Record", systemImage: "record.circle") }
                .tag(AppFeature.State.Tab.session)

            ElevationChartView(store: store.scope(state: \.elevationChart, action: \.elevationChart))
                .tabItem { Label("History", systemImage: "chart.line.uptrend.xyaxis") }
                .tag(AppFeature.State.Tab.history)
        }
        // Starts listening for hikes from the watch. On the root view rather than in a
        // tab, because a hike can arrive whichever tab happens to be open.
        .task { await store.send(.task).finish() }
    }
}

// MARK: - Preview

#Preview {
    AppView(store: Store(initialState: AppFeature.State()) {
        AppFeature()
    } withDependencies: {
        $0.trailAPIClient = .previewValue
        $0.healthKitClient = .previewValue
        $0.locationClient = .previewValue
        $0.storageClient = .previewValue
        $0.tileCacheClient = .previewValue
        $0.recommendationClient = .previewValue
    })
}

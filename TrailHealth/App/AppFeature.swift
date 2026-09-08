import Foundation
import ComposableArchitecture

@Reducer
struct AppFeature {
    @ObservableState
    struct State: Equatable {
        var selectedTab: Tab = .trails
        var trailList = TrailListFeature.State()
        var recommend = RecommendFeature.State()
        var map = MapFeature.State()
        var session = SessionFeature.State()
        var elevationChart = ElevationChartFeature.State()

        enum Tab: Hashable { case trails, recommend, map, session, history }
    }

    enum Action {
        case tabSelected(State.Tab)
        /// Fired once when the app starts, to begin listening for hikes from the watch.
        case task
        /// A hike recorded on the watch has arrived. See `WatchSyncClient`.
        case hikeReceivedFromWatch(HikingSession)
        case watchImportFailed(String)
        case trailList(TrailListFeature.Action)
        case recommend(RecommendFeature.Action)
        case map(MapFeature.Action)
        case session(SessionFeature.Action)
        case elevationChart(ElevationChartFeature.Action)
    }

    @Dependency(\.watchSyncClient) var watchSyncClient
    @Dependency(\.storageClient) var storageClient

    var body: some ReducerOf<Self> {
        Scope(state: \.trailList, action: \.trailList) { TrailListFeature() }
        Scope(state: \.recommend, action: \.recommend) { RecommendFeature() }
        Scope(state: \.map, action: \.map) { MapFeature() }
        Scope(state: \.session, action: \.session) { SessionFeature() }
        Scope(state: \.elevationChart, action: \.elevationChart) { ElevationChartFeature() }

        Reduce { state, action in
            switch action {

            case let .tabSelected(tab):
                state.selectedTab = tab
                return .none

            case .task:
                // Delivery is driven by the system, not by this app being open — a hike
                // finished on the watch arrives whenever the pair is next together, which
                // may be long after the watch stopped recording.
                return .run { send in
                    watchSyncClient.activate()
                    for await hike in AsyncStream(HikingSession.self, { continuation in
                        watchSyncClient.receive { continuation.yield($0) }
                    }) {
                        await send(.hikeReceivedFromWatch(hike))
                    }
                }

            case let .hikeReceivedFromWatch(hike):
                return .run { send in
                    do {
                        // `importSession`, not `saveSession`: the hike arrives complete,
                        // and `saveSession` writes only the header — every track point
                        // would be silently dropped.
                        try await storageClient.importSession(session: hike)
                        await send(.elevationChart(.task))
                    } catch {
                        await send(.watchImportFailed(error.localizedDescription))
                    }
                }

            case let .watchImportFailed(message):
                // Surfaced through the History tab's own error path rather than inventing
                // a second place for errors to appear.
                return .send(.elevationChart(.sessionsLoaded(.failure(
                    WatchImportError.failed(message)))))

            // Trails loaded in the list become the routes the map draws, and the pool
            // the recommender chooses from — so it doesn't refetch what Explore has.
            case let .trailList(.searchResponse(.success(trails))):
                state.map.trails = trails
                state.recommend.trails = trails
                return .none

            // Selecting a trail hands it to the map and switches tabs.
            case let .trailList(.trailSelected(trail)):
                state.map.selectedTrail = trail
                if !state.map.trails.contains(where: { $0.id == trail.id }) {
                    state.map.trails = state.trailList.trails
                }
                state.selectedTab = .map
                // The map presents the detail sheet over the route now, so the list's
                // own sheet is redundant here — and worse, only one sheet can be up at
                // a time, so leaving it set silently blocks the map's.
                // `TrailListFeature` keeps its own presentation for standalone use.
                state.trailList.selectedTrail = nil
                return .none

            // A recommended route goes to the map the same way a listed one does.
            case let .recommend(.trailSelected(trail)):
                state.map.selectedTrail = trail
                if !state.map.trails.contains(where: { $0.id == trail.id }) {
                    // Not the pool alone: a service pick is a route the app never held.
                    state.map.trails = state.recommend.knownTrails
                }
                state.selectedTab = .map
                state.trailList.selectedTrail = nil
                return .none

            // The recommender fetches its own candidates when the hiker reaches it before
            // Explore has loaded; those are just as good for the map.
            case let .recommend(.recommendationResponse(.success(outcome))):
                if state.map.trails.isEmpty {
                    state.map.trails = outcome.candidates
                }
                return .none

            // A finished hike should show up in History immediately.
            case .session(.sessionCompleted):
                state.selectedTab = .history
                return .send(.elevationChart(.task))

            case .trailList, .recommend, .map, .session, .elevationChart:
                return .none
            }
        }
    }
}

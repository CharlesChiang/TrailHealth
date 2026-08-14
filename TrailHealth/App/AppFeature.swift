import Foundation
import ComposableArchitecture

@Reducer
struct AppFeature {
    @ObservableState
    struct State: Equatable {
        var selectedTab: Tab = .trails
        var trailList = TrailListFeature.State()
        var map = MapFeature.State()
        var session = SessionFeature.State()
        var elevationChart = ElevationChartFeature.State()

        enum Tab: Hashable { case trails, map, session, history }
    }

    enum Action {
        case tabSelected(State.Tab)
        case trailList(TrailListFeature.Action)
        case map(MapFeature.Action)
        case session(SessionFeature.Action)
        case elevationChart(ElevationChartFeature.Action)
    }

    var body: some ReducerOf<Self> {
        Scope(state: \.trailList, action: \.trailList) { TrailListFeature() }
        Scope(state: \.map, action: \.map) { MapFeature() }
        Scope(state: \.session, action: \.session) { SessionFeature() }
        Scope(state: \.elevationChart, action: \.elevationChart) { ElevationChartFeature() }

        Reduce { state, action in
            switch action {

            case let .tabSelected(tab):
                state.selectedTab = tab
                return .none

            // Trails loaded in the list become the routes the map draws.
            case let .trailList(.searchResponse(.success(trails))):
                state.map.trails = trails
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

            // A finished hike should show up in History immediately.
            case .session(.sessionCompleted):
                state.selectedTab = .history
                return .send(.elevationChart(.task))

            case .trailList, .map, .session, .elevationChart:
                return .none
            }
        }
    }
}

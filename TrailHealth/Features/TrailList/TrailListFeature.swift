import Foundation
import ComposableArchitecture

@Reducer
struct TrailListFeature {
    @ObservableState
    struct State: Equatable {
        var trails: [Trail] = []
        var isLoading = false
        /// How many routes to pull. Not a radius: the Data API applies no location
        /// filter, so this is a slice of the catalogue rather than a search area.
        var routeLimit: Int = 25
        var selectedTrail: Trail?
        var errorMessage: String?
    }

    enum Action {
        case task
        case refreshRequested
        case trailSelected(Trail)
        case detailDismissed
        case searchResponse(Result<[Trail], Error>)
        case dismissError
    }

    @Dependency(\.trailAPIClient) var trailAPIClient

    private enum CancelID { case search }

    var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {

            case .task:
                guard state.trails.isEmpty else { return .none }
                return search(state: &state)

            case .refreshRequested:
                return search(state: &state)

            case let .searchResponse(.success(trails)):
                state.isLoading = false
                state.trails = trails
                return .none

            case let .searchResponse(.failure(error)):
                state.isLoading = false
                state.errorMessage = error.localizedDescription
                return .none

            case let .trailSelected(trail):
                state.selectedTrail = trail
                return .none

            case .detailDismissed:
                state.selectedTrail = nil
                return .none

            case .dismissError:
                state.errorMessage = nil
                return .none
            }
        }
    }

    private func search(state: inout State) -> Effect<Action> {
        state.isLoading = true
        state.errorMessage = nil
        let limit = state.routeLimit
        return .run { send in
            await send(.searchResponse(Result {
                try await trailAPIClient.fetchRoutes(limit: limit)
            }))
        }
        .cancellable(id: CancelID.search, cancelInFlight: true)
    }
}

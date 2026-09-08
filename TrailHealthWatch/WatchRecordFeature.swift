import Foundation
import ComposableArchitecture

/// The watch's recording screen.
///
/// It wraps `SessionFeature` — the same reducer the phone runs — rather than
/// reimplementing the state machine. Everything about starting, pausing, appending fixes
/// and persisting them is identical on both platforms and stays that way by construction.
///
/// What this adds is the one thing only the watch does: when a hike finishes, hand it to
/// the phone.
@Reducer
struct WatchRecordFeature {

    @ObservableState
    struct State: Equatable {
        var session = SessionFeature.State()
        /// The hike currently being recorded. Captured when it starts, because
        /// `SessionFeature` clears its own state on completion and the id is needed
        /// afterwards to read the finished hike back.
        var recordingID: UUID?
        var syncState: SyncState = .idle

        enum SyncState: Equatable {
            case idle
            case sending
            case sent
            /// Delivery could not even be queued. The hike is still on the watch.
            case failed(String)
        }
    }

    enum Action {
        case session(SessionFeature.Action)
        case syncFinished(Result<Bool, Error>)
    }

    @Dependency(\.storageClient) var storageClient
    @Dependency(\.watchSyncClient) var watchSyncClient

    var body: some ReducerOf<Self> {
        Scope(state: \.session, action: \.session) { SessionFeature() }

        Reduce { state, action in
            switch action {

            // Brought up at launch, not at send time: activation is asynchronous and a
            // hike that has just finished cannot wait for it.
            case .session(.task):
                return .run { _ in watchSyncClient.activate() }

            // Runs after the child, so the session it created is already in state.
            case .session(.startTapped):
                state.recordingID = state.session.currentSession?.id
                state.syncState = .idle
                return .none

            case .session(.sessionCompleted):
                guard let id = state.recordingID else { return .none }
                state.recordingID = nil
                state.syncState = .sending

                return .run { send in
                    // Read back from storage rather than keeping a copy: local storage is
                    // the source of truth, and by this point it holds every fix and sample
                    // that was appended during the hike.
                    guard let hike = try await storageClient.loadSession(id: id) else {
                        await send(.syncFinished(.success(false)))
                        return
                    }
                    try await watchSyncClient.send(session: hike)
                    await send(.syncFinished(.success(true)))
                } catch: { error, send in
                    await send(.syncFinished(.failure(error)))
                }

            case let .syncFinished(.success(delivered)):
                // "Queued", not "arrived" — `transferFile` hands off to the system, which
                // delivers whenever the phone is next reachable. Saying "sent" here would
                // be a claim this code cannot make.
                state.syncState = delivered ? .sent : .failed("The hike wasn't found on this watch.")
                return .none

            case let .syncFinished(.failure(error)):
                state.syncState = .failed(error.localizedDescription)
                return .none

            case .session:
                return .none
            }
        }
    }
}

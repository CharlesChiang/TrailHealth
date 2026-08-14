import Foundation
import ComposableArchitecture

@Reducer
struct ElevationChartFeature {
    @ObservableState
    struct State: Equatable {
        var sessions: [HikingSession] = []
        var selectedSession: HikingSession?
        var elevationPoints: [ElevationPoint] = []
        var isLoading = false
        var errorMessage: String?
        /// Temp file produced by an export, handed to the share sheet.
        var exportedFile: URL?
        var isImporting = false
        var isShowingFileImporter = false
    }

    enum Action {
        case task
        case sessionsLoaded(Result<[HikingSession], Error>)
        case sessionSelected(HikingSession)
        case deleteRequested(UUID)
        case deleteCompleted(UUID)
        case dismissError
        // Track files — GPX out, GPX or FIT in
        case exportRequested(HikingSession)
        case exportReady(URL)
        case exportDismissed
        case importButtonTapped
        case fileImporterDismissed
        case fileSelected(URL)
        case importCompleted(HikingSession)
        case failed(String)
    }

    @Dependency(\.storageClient) var storageClient
    @Dependency(\.trackFileClient) var trackFileClient
    @Dependency(\.uuid) var uuid

    var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {

            case .task:
                state.isLoading = true
                return .run { send in
                    await send(.sessionsLoaded(Result {
                        try await storageClient.loadSessions()
                    }))
                }

            case let .sessionsLoaded(.success(sessions)):
                state.isLoading = false
                state.sessions = sessions
                // Keep the current selection if it still exists, else fall back to newest.
                let previousID = state.selectedSession?.id
                let selected = sessions.first { $0.id == previousID } ?? sessions.first
                // Only rebuild the chart when the selection actually changed. Deriving it
                // again for the same hike is wasted work over thousands of points, and
                // `CLLocation.distance(from:)` is not bit-identical between calls, so a
                // redundant pass also makes the series jitter in the last decimal places.
                if selected?.id != previousID {
                    state.elevationPoints = selected.map { .derive(from: $0) } ?? []
                }
                state.selectedSession = selected
                return .none

            case let .sessionsLoaded(.failure(error)):
                state.isLoading = false
                state.errorMessage = error.localizedDescription
                return .none

            case let .sessionSelected(session):
                state.selectedSession = session
                state.elevationPoints = .derive(from: session)
                return .none

            case let .deleteRequested(id):
                return .run { send in
                    try await storageClient.deleteSession(id: id)
                    await send(.deleteCompleted(id))
                }

            case let .deleteCompleted(id):
                state.sessions.removeAll { $0.id == id }
                if state.selectedSession?.id == id {
                    state.selectedSession = state.sessions.first
                    state.elevationPoints = state.selectedSession.map { .derive(from: $0) } ?? []
                }
                return .none

            case let .exportRequested(session):
                return .run { send in
                    do {
                        await send(.exportReady(try await trackFileClient.exportGPX(session: session)))
                    } catch {
                        await send(.failed(error.localizedDescription))
                    }
                }

            case let .exportReady(url):
                state.exportedFile = url
                return .none

            case .exportDismissed:
                state.exportedFile = nil
                return .none

            case .importButtonTapped:
                state.isShowingFileImporter = true
                return .none

            case .fileImporterDismissed:
                state.isShowingFileImporter = false
                return .none

            case let .fileSelected(url):
                state.isShowingFileImporter = false
                state.isImporting = true
                return .run { [id = uuid()] send in
                    do {
                        let session = try await trackFileClient.importTrack(url: url, id: id)
                        // `importSession` rather than `saveSession`: an imported file
                        // arrives with its whole track already in hand, and `saveSession`
                        // writes only the header, so the points would be lost on reload.
                        try await storageClient.importSession(session: session)
                        await send(.importCompleted(session))
                    } catch {
                        await send(.failed(error.localizedDescription))
                    }
                }

            case let .importCompleted(session):
                state.isImporting = false
                // Select synchronously so the chart shows the import immediately; the
                // reload then refreshes the list, and `sessionsLoaded` keeps this
                // selection because it matches on id.
                state.selectedSession = session
                state.elevationPoints = .derive(from: session)
                return .send(.task)

            case let .failed(message):
                state.isImporting = false
                state.errorMessage = message
                return .none

            case .dismissError:
                state.errorMessage = nil
                return .none
            }
        }
    }
}

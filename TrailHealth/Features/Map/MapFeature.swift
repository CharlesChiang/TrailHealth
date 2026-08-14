import Foundation
import ComposableArchitecture
import CoreLocation

@Reducer
struct MapFeature {
    @ObservableState
    struct State: Equatable {
        var trails: [Trail] = []
        var selectedTrail: Trail?
        var cacheStatus: CacheStatus = .unknown
        var downloadProgress: Double = 0
        var cacheBytes: Int = 0
        var validation: TileValidationReport?
        var isValidating = false
        var mapCenter = CLLocationCoordinate2D(latitude: 47.42, longitude: 10.99)
        var zoomLevel: Double = 10
        var errorMessage: String?

        enum CacheStatus: Equatable {
            case unknown
            /// Viewport is not covered by an offline pack — tiles come from the network.
            case online
            /// Viewport is fully covered; the map renders with no connectivity.
            case offlineReady
            case downloading
        }

        var isDownloading: Bool { cacheStatus == .downloading }

        /// The area a "Download Area" tap will cover: the current viewport with margin.
        var downloadBounds: (sw: CLLocationCoordinate2D, ne: CLLocationCoordinate2D) {
            let latSpan = 0.15, lonSpan = 0.2
            return (
                sw: CLLocationCoordinate2D(
                    latitude: mapCenter.latitude - latSpan,
                    longitude: mapCenter.longitude - lonSpan
                ),
                ne: CLLocationCoordinate2D(
                    latitude: mapCenter.latitude + latSpan,
                    longitude: mapCenter.longitude + lonSpan
                )
            )
        }
    }

    enum Action {
        case task
        case mapRegionChanged(center: CLLocationCoordinate2D, zoom: Double)
        case trailTapped(Trail)
        case trailDetailDismissed
        case downloadRegionTapped
        case downloadProgressed(Double)
        case downloadFinished
        case downloadFailed(String)
        case coverageChecked(Bool)
        case cacheBytesLoaded(Int)
        case validateTapped
        case validationFinished(TileValidationReport)
        case dismissError
    }

    @Dependency(\.tileCacheClient) var tileCache

    private enum CancelID { case download, coverage }

    var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {

            case .task:
                return .run { send in
                    await tileCache.refreshPacks()
                    await send(.cacheBytesLoaded(tileCache.cacheBytes()))
                }

            case let .mapRegionChanged(center, zoom):
                state.mapCenter = center
                state.zoomLevel = zoom
                guard state.cacheStatus != .downloading else { return .none }
                let bounds = state.downloadBounds
                // Debounced so panning doesn't spawn a coverage check per frame.
                return .run { send in
                    try await Task.sleep(for: .milliseconds(250))
                    let covered = await tileCache.isRegionCovered(
                        sw: bounds.sw,
                        ne: bounds.ne
                    )
                    await send(.coverageChecked(covered))
                }
                .cancellable(id: CancelID.coverage, cancelInFlight: true)

            case let .coverageChecked(covered):
                guard state.cacheStatus != .downloading else { return .none }
                state.cacheStatus = covered ? .offlineReady : .online
                // A report describes the area it was run on; moving away invalidates it.
                if !covered { state.validation = nil }
                return .none

            case let .trailTapped(trail):
                state.selectedTrail = trail
                return .none

            case .trailDetailDismissed:
                state.selectedTrail = nil
                return .none

            case .downloadRegionTapped:
                guard state.cacheStatus != .downloading else { return .none }
                state.cacheStatus = .downloading
                state.downloadProgress = 0
                state.errorMessage = nil

                let bounds = state.downloadBounds
                let request = OfflineRegionRequest(
                    name: "Region \(String(format: "%.3f,%.3f", state.mapCenter.latitude, state.mapCenter.longitude))",
                    southWest: bounds.sw,
                    northEast: bounds.ne
                )
                return .run { send in
                    do {
                        for try await progress in tileCache.downloadRegion(region: request) {
                            await send(.downloadProgressed(progress))
                        }
                        await send(.downloadFinished)
                    } catch {
                        await send(.downloadFailed(error.localizedDescription))
                    }
                }
                .cancellable(id: CancelID.download, cancelInFlight: true)

            case let .downloadProgressed(progress):
                state.downloadProgress = progress
                return .none

            case .downloadFinished:
                state.cacheStatus = .offlineReady
                state.downloadProgress = 1
                // A finished download is not the same as usable data — verify it.
                // Sequential rather than merged so the order is deterministic.
                return .run { send in
                    await send(.cacheBytesLoaded(tileCache.cacheBytes()))
                    await send(.validateTapped)
                }

            case .validateTapped:
                guard !state.isValidating else { return .none }
                state.isValidating = true
                let request = OfflineRegionRequest(
                    name: "validation",
                    southWest: state.downloadBounds.sw,
                    northEast: state.downloadBounds.ne
                )
                return .run { send in
                    await send(.validationFinished(tileCache.validateRegion(region: request)))
                }

            case let .validationFinished(report):
                state.isValidating = false
                state.validation = report
                return .none

            case let .downloadFailed(message):
                state.cacheStatus = .online
                state.downloadProgress = 0
                state.errorMessage = message
                return .none

            case let .cacheBytesLoaded(bytes):
                state.cacheBytes = bytes
                return .none

            case .dismissError:
                state.errorMessage = nil
                return .none
            }
        }
    }
}

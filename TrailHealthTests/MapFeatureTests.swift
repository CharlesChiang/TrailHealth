import Foundation
import Testing
import CoreLocation
import ComposableArchitecture
@testable import TrailHealth

/// Covers the offline-download state machine and the coverage badge that tells the
/// user whether the current viewport will render without a network.
@MainActor
struct MapFeatureTests {

    @Test("Download reports progress and ends in the offline-ready state")
    func downloadReportsProgress() async {
        let store = makeStore {
            $0.tileCacheClient.downloadRegion = { _ in
                AsyncThrowingStream { continuation in
                    continuation.yield(0.25)
                    continuation.yield(0.75)
                    continuation.yield(1.0)
                    continuation.finish()
                }
            }
            $0.tileCacheClient.cacheBytes = { 8_388_608 }
        }

        await store.send(.downloadRegionTapped) {
            $0.cacheStatus = .downloading
            $0.downloadProgress = 0
        }
        await store.receive(\.downloadProgressed) { $0.downloadProgress = 0.25 }
        await store.receive(\.downloadProgressed) { $0.downloadProgress = 0.75 }
        await store.receive(\.downloadProgressed) { $0.downloadProgress = 1.0 }
        await store.receive(\.downloadFinished) {
            $0.cacheStatus = .offlineReady
            $0.downloadProgress = 1
        }
        await store.receive(\.cacheBytesLoaded) { $0.cacheBytes = 8_388_608 }
        // Every completed download is followed by a decode check of what it stored.
        await store.receive(\.validateTapped) { $0.isValidating = true }
        await store.receive(\.validationFinished) {
            $0.isValidating = false
            $0.validation = .empty
        }
    }

    @Test("A second download tap is ignored while one is running")
    func concurrentDownloadIgnored() async {
        var state = MapFeature.State()
        state.cacheStatus = .downloading

        let store = makeStore(state: state)
        await store.send(.downloadRegionTapped)
    }

    @Test("A failed download reverts to online and surfaces the reason")
    func downloadFailureSurfaces() async {
        let store = makeStore {
            $0.tileCacheClient.downloadRegion = { _ in
                AsyncThrowingStream { continuation in
                    continuation.finish(throwing: TileCacheError.downloadFailed("no connection"))
                }
            }
        }

        await store.send(.downloadRegionTapped) {
            $0.cacheStatus = .downloading
            $0.downloadProgress = 0
        }
        await store.receive(\.downloadFailed) {
            $0.cacheStatus = .online
            $0.downloadProgress = 0
            $0.errorMessage = TileCacheError.downloadFailed("no connection").localizedDescription
        }

        await store.send(.dismissError) { $0.errorMessage = nil }
    }

    @Test("Panning into a covered area shows Offline Ready")
    func coveredAreaShowsOfflineReady() async {
        let store = makeStore { $0.tileCacheClient.isRegionCovered = { _, _ in true } }
        let center = CLLocationCoordinate2D(latitude: 47.42, longitude: 10.99)

        await store.send(.mapRegionChanged(center: center, zoom: 12)) {
            $0.mapCenter = center
            $0.zoomLevel = 12
        }
        await store.receive(\.coverageChecked) { $0.cacheStatus = .offlineReady }
    }

    @Test("Panning into an uncovered area shows Online Only")
    func uncoveredAreaShowsOnline() async {
        let store = makeStore { $0.tileCacheClient.isRegionCovered = { _, _ in false } }
        let center = CLLocationCoordinate2D(latitude: 47.42, longitude: 10.99)

        await store.send(.mapRegionChanged(center: center, zoom: 12)) {
            $0.mapCenter = center
            $0.zoomLevel = 12
        }
        await store.receive(\.coverageChecked) { $0.cacheStatus = .online }
    }

    @Test("Coverage checks never overwrite an in-flight download's status")
    func coverageDoesNotClobberDownload() async {
        var state = MapFeature.State()
        state.cacheStatus = .downloading

        let store = makeStore(state: state)
        await store.send(.coverageChecked(false))

        #expect(store.state.cacheStatus == .downloading)
    }

    @Test("Tapping a route selects it")
    func trailTapSelects() async {
        var state = MapFeature.State()
        state.trails = Trail.mockPreviews

        let store = makeStore(state: state)
        await store.send(.trailTapped(.mockZugspitz)) { $0.selectedTrail = .mockZugspitz }
    }

    @Test("The download area is a margin around the current centre")
    func downloadBoundsBracketCentre() {
        var state = MapFeature.State()
        state.mapCenter = CLLocationCoordinate2D(latitude: 47.42, longitude: 10.99)

        let bounds = state.downloadBounds

        #expect(bounds.sw.latitude < state.mapCenter.latitude)
        #expect(bounds.ne.latitude > state.mapCenter.latitude)
        #expect(bounds.sw.longitude < state.mapCenter.longitude)
        #expect(bounds.ne.longitude > state.mapCenter.longitude)
    }
}

private extension MapFeatureTests {
    func makeStore(
        state: MapFeature.State = MapFeature.State(),
        overrides: (inout DependencyValues) -> Void = { _ in }
    ) -> TestStoreOf<MapFeature> {
        TestStore(initialState: state) {
            MapFeature()
        } withDependencies: {
            $0.tileCacheClient = .quiet
            overrides(&$0)
        }
    }
}

extension TileCacheClient {
    static let quiet = TileCacheClient(
        downloadRegion: { _ in .finished() },
        isTileCached: { _, _, _ in false },
        isRegionCovered: { _, _ in false },
        cacheBytes: { 0 },
        validateRegion: { _ in .empty },
        clearCache: {},
        refreshPacks: {}
    )
}

// MARK: - Offline data validation

@MainActor
struct TileValidationTests {

    @Test("A finished download automatically validates the tiles it stored")
    func downloadTriggersValidation() async {
        let report = TileValidationReport(
            tilesSampled: 6,
            tilesDecoded: 6,
            featureCount: 900,
            layerNames: ["countries", "geolines"],
            problems: []
        )
        let store = TestStore(initialState: MapFeature.State()) {
            MapFeature()
        } withDependencies: {
            $0.tileCacheClient = .quiet
            $0.tileCacheClient.downloadRegion = { _ in
                AsyncThrowingStream { $0.finish() }
            }
            $0.tileCacheClient.validateRegion = { _ in report }
        }

        await store.send(.downloadRegionTapped) {
            $0.cacheStatus = .downloading
            $0.downloadProgress = 0
        }
        await store.receive(\.downloadFinished) {
            $0.cacheStatus = .offlineReady
            $0.downloadProgress = 1
        }
        await store.receive(\.cacheBytesLoaded)
        await store.receive(\.validateTapped) { $0.isValidating = true }
        await store.receive(\.validationFinished) {
            $0.isValidating = false
            $0.validation = report
        }
    }

    @Test("A pack that downloaded but decodes to nothing is reported as unhealthy")
    func emptyPackIsFlagged() async {
        let report = TileValidationReport(
            tilesSampled: 4,
            tilesDecoded: 4,
            featureCount: 0,
            layerNames: [],
            problems: ["Tiles decoded but contain no features"]
        )
        let store = TestStore(initialState: MapFeature.State()) {
            MapFeature()
        } withDependencies: {
            $0.tileCacheClient = .quiet
            $0.tileCacheClient.validateRegion = { _ in report }
        }

        await store.send(.validateTapped) { $0.isValidating = true }
        await store.receive(\.validationFinished) {
            $0.isValidating = false
            $0.validation = report
        }

        // Bytes on disk are not the same as usable map data.
        #expect(!report.isHealthy)
    }

    @Test("Panning off the validated area clears the stale report")
    func movingAwayClearsReport() async {
        var state = MapFeature.State()
        state.validation = TileValidationReport(
            tilesSampled: 4, tilesDecoded: 4, featureCount: 10,
            layerNames: ["countries"], problems: []
        )
        state.cacheStatus = .offlineReady

        let store = TestStore(initialState: state) {
            MapFeature()
        } withDependencies: { $0.tileCacheClient = .quiet }

        await store.send(.coverageChecked(false)) {
            $0.cacheStatus = .online
            $0.validation = nil
        }
    }

    @Test("Report summary and health reflect what was decoded")
    func reportSemantics() {
        let healthy = TileValidationReport(
            tilesSampled: 8, tilesDecoded: 8, featureCount: 1_200,
            layerNames: ["countries", "geolines"], problems: []
        )
        #expect(healthy.isHealthy)
        #expect(healthy.summary.contains("8/8"))
        #expect(healthy.summary.contains("1200"))

        let partial = TileValidationReport(
            tilesSampled: 8, tilesDecoded: 5, featureCount: 300,
            layerNames: ["countries"], problems: ["3 tiles unreadable"]
        )
        #expect(!partial.isHealthy)

        #expect(!TileValidationReport.empty.isHealthy)
        #expect(TileValidationReport.empty.summary == "Nothing checked yet.")
    }
}

// MARK: - Detail sheet

@MainActor
struct MapDetailSheetTests {

    @Test("Tapping a route selects it, which is what presents the sheet")
    func tapPresentsSheet() async {
        var state = MapFeature.State()
        state.trails = Trail.mockPreviews

        let store = TestStore(initialState: state) {
            MapFeature()
        } withDependencies: { $0.tileCacheClient = .quiet }

        await store.send(.trailTapped(.mockZugspitz)) { $0.selectedTrail = .mockZugspitz }
    }

    @Test("Dismissing the sheet clears the selection")
    func dismissClearsSelection() async {
        var state = MapFeature.State()
        state.trails = Trail.mockPreviews
        state.selectedTrail = .mockZugspitz

        let store = TestStore(initialState: state) {
            MapFeature()
        } withDependencies: { $0.tileCacheClient = .quiet }

        await store.send(.trailDetailDismissed) { $0.selectedTrail = nil }
    }

    @Test("Selecting a different route swaps the sheet's subject in place")
    func switchingRoutes() async {
        var state = MapFeature.State()
        state.trails = Trail.mockPreviews
        state.selectedTrail = .mockZugspitz

        let store = TestStore(initialState: state) {
            MapFeature()
        } withDependencies: { $0.tileCacheClient = .quiet }

        await store.send(.trailTapped(.mockBavarianRidge)) {
            $0.selectedTrail = .mockBavarianRidge
        }
    }
}

// MARK: - Hand-off from the list

@MainActor
struct TrailHandoffTests {

    @Test("Choosing a trail in the list hands it to the map and drops the list's own sheet")
    func listHandsOffToMap() async {
        var state = AppFeature.State()
        state.trailList.trails = Trail.mockPreviews

        let store = TestStore(initialState: state) {
            AppFeature()
        } withDependencies: {
            $0.trailAPIClient = .previewValue
            $0.tileCacheClient = .quiet
            $0.storageClient = .quiet
            $0.locationClient = .quiet
            $0.healthKitClient = .quiet
            $0.continuousClock = TestClock()
            $0.uuid = .incrementing
        }

        await store.send(.trailList(.trailSelected(.mockZugspitz))) {
            $0.trailList.selectedTrail = .mockZugspitz
            // The map takes over presentation…
            $0.map.selectedTrail = .mockZugspitz
            $0.map.trails = Trail.mockPreviews
            $0.selectedTab = .map
            // …and the list's own selection is cleared, because only one sheet can be
            // presented at a time and the list's would block the map's.
            $0.trailList.selectedTrail = nil
        }
    }
}

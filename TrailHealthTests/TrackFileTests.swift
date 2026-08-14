import Foundation
import Testing
import ComposableArchitecture
import GISTools
import GISToolsGPX
@testable import TrailHealth

/// Conversion between a recorded hike and the GPX/FIT files hikers exchange, using
/// Outdooractive's `gis-tools-gpx` and `gis-tools-fit`.
struct TrackFileConversionTests {

    // MARK: Export

    @Test("A hike exports as a GPX track, not a route or waypoints")
    func exportProducesTrack() throws {
        let collection = ascendingSession(pointCount: 5).gpxFeatureCollection
        let feature = try #require(collection.features.first)

        // GPX models a recorded track as <trk>, which the coder maps from MultiLineString.
        #expect(feature.gpxType == .track)
        #expect(feature.geometry is MultiLineString)
    }

    @Test("Exported GPX is well-formed XML carrying track points with elevation")
    func exportedGPXIsValid() throws {
        let session = ascendingSession(pointCount: 5)

        let data = try session.gpxFeatureCollection.gpxData(creator: "TrailHealth")
        let xml = try #require(String(data: data, encoding: .utf8))

        #expect(xml.contains("<gpx"))
        #expect(xml.contains("creator=\"TrailHealth\""))
        #expect(xml.contains("<trk>"))
        #expect(xml.contains("<trkpt"))
        // Altitude must survive as <ele>, otherwise the elevation profile is lost.
        #expect(xml.contains("<ele>"))
    }

    @Test("Summary statistics ride along as the track description")
    func exportCarriesSummary() throws {
        var session = ascendingSession(pointCount: 5)
        session.endDate = Date.fixture.addingTimeInterval(3600)
        session.activeCalories = 420

        let feature = try #require(session.gpxFeatureCollection.features.first)
        let description = try #require(feature.gpxDescription)

        #expect(description.contains("ascent"))
        #expect(description.contains("420 kcal"))
    }

    @Test("A hike with no points produces no exportable track")
    func emptySessionExportsNothing() async {
        let empty = HikingSession(id: UUID(0), startDate: .fixture)

        await #expect(throws: TrackFileError.emptyTrack) {
            _ = try await TrackFileClient.liveValue.exportGPX(session: empty)
        }
    }

    // MARK: Round-trip

    @Test("A hike survives a GPX round-trip with its geometry and elevation intact")
    func gpxRoundTrip() throws {
        let original = ascendingSession(pointCount: 6)

        let data = try original.gpxFeatureCollection.gpxData(creator: "TrailHealth")
        let reparsed = try #require(FeatureCollection(gpxData: data))
        let restored = try #require(HikingSession.fromGPX(reparsed, id: UUID(1)))

        #expect(restored.locationPoints.count == original.locationPoints.count)

        let first = try #require(restored.locationPoints.first)
        let originalFirst = try #require(original.locationPoints.first)
        #expect(abs(first.latitude - originalFirst.latitude) < 0.000001)
        #expect(abs(first.longitude - originalFirst.longitude) < 0.000001)
        #expect(abs(first.altitude - originalFirst.altitude) < 0.01)

        // Ascent is derived from elevation, so matching it proves the profile survived.
        #expect(abs(restored.elevationGainMeters - original.elevationGainMeters) < 0.01)
    }

    // MARK: Import

    @Test("Importing a GPX track reads Garmin heart-rate extensions")
    func importReadsHeartRateExtension() throws {
        let gpx = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="Garmin"
             xmlns="http://www.topografix.com/GPX/1/1"
             xmlns:gpxtpx="http://www.garmin.com/xmlschemas/TrackPointExtension/v1">
          <trk><name>Watch Hike</name><trkseg>
            <trkpt lat="47.4200" lon="10.9900"><ele>1000</ele>
              <time>2026-08-01T08:00:00Z</time>
              <extensions><gpxtpx:TrackPointExtension><gpxtpx:hr>112</gpxtpx:hr>
              </gpxtpx:TrackPointExtension></extensions></trkpt>
            <trkpt lat="47.4210" lon="10.9910"><ele>1050</ele>
              <time>2026-08-01T08:01:00Z</time>
              <extensions><gpxtpx:TrackPointExtension><gpxtpx:hr>128</gpxtpx:hr>
              </gpxtpx:TrackPointExtension></extensions></trkpt>
            <trkpt lat="47.4220" lon="10.9920"><ele>1120</ele>
              <time>2026-08-01T08:02:00Z</time>
              <extensions><gpxtpx:TrackPointExtension><gpxtpx:hr>141</gpxtpx:hr>
              </gpxtpx:TrackPointExtension></extensions></trkpt>
          </trkseg></trk>
        </gpx>
        """

        let collection = try #require(FeatureCollection(gpxData: Data(gpx.utf8)))
        let session = try #require(HikingSession.fromGPX(collection, id: UUID(0)))

        #expect(session.locationPoints.count == 3)
        #expect(session.heartRateSamples.map(\.bpm) == [112, 128, 141])
        // 1000 → 1050 → 1120 is 120 m of climbing.
        #expect(abs(session.elevationGainMeters - 120) < 0.01)
        #expect(session.status == .completed)
        // Imported files carry no energy figure, so one is estimated.
        #expect(session.activeCalories > 0)
    }

    @Test("A GPX without timestamps still imports as a usable route")
    func importWithoutTimestamps() throws {
        let gpx = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="test" xmlns="http://www.topografix.com/GPX/1/1">
          <trk><trkseg>
            <trkpt lat="47.42" lon="10.99"><ele>900</ele></trkpt>
            <trkpt lat="47.43" lon="10.99"><ele>950</ele></trkpt>
          </trkseg></trk>
        </gpx>
        """

        let collection = try #require(FeatureCollection(gpxData: Data(gpx.utf8)))
        let session = try #require(HikingSession.fromGPX(collection, id: UUID(0)))

        #expect(session.locationPoints.count == 2)
        #expect(session.totalDistanceMeters > 0)
    }

    @Test("A GPX with no track points is rejected rather than imported empty")
    func emptyGPXRejected() throws {
        let gpx = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="test" xmlns="http://www.topografix.com/GPX/1/1"></gpx>
        """

        let collection = try #require(FeatureCollection(gpxData: Data(gpx.utf8)))
        #expect(HikingSession.fromGPX(collection, id: UUID(0)) == nil)
    }

    @Test("Unsupported extensions are refused with a message naming the format")
    func unsupportedExtensionRejected() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("track-\(UUID().uuidString).kml")
        try Data("<kml/>".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        await #expect(throws: TrackFileError.unsupportedFormat("kml")) {
            _ = try await TrackFileClient.liveValue.importTrack(url: url, id: UUID(0))
        }
    }

    @Test("Malformed GPX is reported rather than silently producing an empty hike")
    func malformedGPXReported() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("broken-\(UUID().uuidString).gpx")
        try Data("this is not xml at all".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        await #expect(throws: (any Error).self) {
            _ = try await TrackFileClient.liveValue.importTrack(url: url, id: UUID(0))
        }
    }
}

// MARK: - Feature wiring

@MainActor
struct TrackFileFeatureTests {

    @Test("Exporting hands a file URL to the share sheet")
    func exportPresentsShareSheet() async {
        let url = URL(fileURLWithPath: "/tmp/hike.gpx")
        let store = TestStore(initialState: ElevationChartFeature.State()) {
            ElevationChartFeature()
        } withDependencies: {
            $0.storageClient = .quiet
            $0.trackFileClient.exportGPX = { _ in url }
            $0.uuid = .incrementing
        }

        await store.send(.exportRequested(.mockCompleted))
        await store.receive(\.exportReady) { $0.exportedFile = url }
        await store.send(.exportDismissed) { $0.exportedFile = nil }
    }

    @Test("An export failure surfaces instead of presenting an empty sheet")
    func exportFailureSurfaces() async {
        let store = TestStore(initialState: ElevationChartFeature.State()) {
            ElevationChartFeature()
        } withDependencies: {
            $0.storageClient = .quiet
            $0.trackFileClient.exportGPX = { _ in throw TrackFileError.emptyTrack }
            $0.uuid = .incrementing
        }

        await store.send(.exportRequested(.mockCompleted))
        await store.receive(\.failed) {
            $0.errorMessage = TrackFileError.emptyTrack.localizedDescription
        }
        #expect(store.state.exportedFile == nil)
    }

    @Test("An imported track is persisted before the list reloads")
    func importPersistsThenReloads() async {
        let imported = HikingSession.mockCompleted
        let saved = LockIsolated<[UUID]>([])

        let store = TestStore(initialState: ElevationChartFeature.State()) {
            ElevationChartFeature()
        } withDependencies: {
            $0.storageClient = .quiet
            $0.storageClient.importSession = { session in
                saved.withValue { $0.append(session.id) }
            }
            $0.storageClient.loadSessions = { [imported] }
            $0.trackFileClient.importTrack = { _, _ in imported }
            $0.uuid = .incrementing
        }

        await store.send(.fileSelected(URL(fileURLWithPath: "/tmp/watch.fit"))) {
            $0.isShowingFileImporter = false
            $0.isImporting = true
        }
        await store.receive(\.importCompleted) {
            $0.isImporting = false
            $0.selectedSession = imported
            $0.elevationPoints = .derive(from: imported)
        }

        // Persisted before anything else, so a successful import survives relaunch.
        #expect(saved.value == [imported.id])

        await store.receive(\.task) { $0.isLoading = true }
        // The chart is not rebuilt: the selection is unchanged, so the points stand.
        await store.receive(\.sessionsLoaded) {
            $0.isLoading = false
            $0.sessions = [imported]
        }
    }

    @Test("A failed import clears the progress indicator and reports why")
    func importFailureSurfaces() async {
        let store = TestStore(initialState: ElevationChartFeature.State()) {
            ElevationChartFeature()
        } withDependencies: {
            $0.storageClient = .quiet
            $0.trackFileClient.importTrack = { _, _ in
                throw TrackFileError.noTrackPoints("FIT")
            }
            $0.uuid = .incrementing
        }

        await store.send(.fileSelected(URL(fileURLWithPath: "/tmp/empty.fit"))) {
            $0.isShowingFileImporter = false
            $0.isImporting = true
        }
        await store.receive(\.failed) {
            $0.isImporting = false
            $0.errorMessage = TrackFileError.noTrackPoints("FIT").localizedDescription
        }
    }
}

// MARK: - Fixture

private func ascendingSession(pointCount: Int) -> HikingSession {
    var session = HikingSession(id: UUID(0), startDate: .fixture)
    session.locationPoints = (0..<pointCount).map { index in
        LocationPoint(
            timestamp: Date.fixture.addingTimeInterval(Double(index) * 60),
            latitude: 47.42 + Double(index) * 0.001,
            longitude: 10.99,
            altitude: 1_000 + Double(index) * 50,
            horizontalAccuracy: 5,
            speed: 1.1
        )
    }
    return session
}

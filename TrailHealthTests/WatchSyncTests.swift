import Testing
import Foundation
import ComposableArchitecture
@testable import TrailHealth

/// The watch → phone handover.
///
/// None of this can be checked on a simulator: watchOS refuses the location grant that
/// `simctl privacy` sets, and a simulated `HKWorkoutSession` produces no heart rate to
/// record. What *is* checkable here is the part that fails silently rather than loudly —
/// a hike that encodes on the watch and decodes into something different on the phone.
@Suite("Watch sync")
struct WatchSyncTests {

    /// The transfer is JSON over `transferFile`, and both ends must agree on how dates are
    /// written. They are configured separately, in two places, and a mismatch does not
    /// throw — it decodes timestamps that are wrong by decades, or fails the whole hike
    /// after it has already left the watch.
    @Test("A hike survives the encode/decode the transfer puts it through")
    func roundTrip() throws {
        let original = HikingSession.mockCompleted

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(original)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let restored = try decoder.decode(HikingSession.self, from: data)

        #expect(restored.id == original.id)
        #expect(restored.status == original.status)
        #expect(restored.locationPoints.count == original.locationPoints.count)
        #expect(restored.heartRateSamples.count == original.heartRateSamples.count)
        // Seconds, not milliseconds: ISO8601 without fractional seconds is what both
        // sides use, and the assertion should hold to exactly that precision.
        #expect(abs(restored.startDate.timeIntervalSince(original.startDate)) < 1)
        #expect(abs((restored.endDate ?? .distantPast)
            .timeIntervalSince(original.endDate ?? .distantPast)) < 1)
        // The numbers the History tab renders have to come back intact, not just the rows.
        #expect(abs(restored.totalDistanceMeters - original.totalDistanceMeters) < 0.5)
        #expect(abs(restored.elevationGainMeters - original.elevationGainMeters) < 0.5)
    }

    /// The received hike must go in through `importSession`.
    ///
    /// `saveSession` writes the header only — track points normally arrive one at a time
    /// during a hike. A hike from the watch arrives complete, so saving it that way would
    /// store a session with no route and no heart rate, and nothing would report an error.
    @Test("A hike from the watch is imported whole, not saved as a header")
    func importsCompleteSession() async throws {
        let hike = HikingSession.mockCompleted
        let imported = LockIsolated<[HikingSession]>([])
        let savedHeaders = LockIsolated<[HikingSession]>([])

        let store = await TestStore(initialState: AppFeature.State()) {
            AppFeature()
        } withDependencies: {
            $0.storageClient.importSession = { session in imported.withValue { $0.append(session) } }
            $0.storageClient.saveSession = { session in savedHeaders.withValue { $0.append(session) } }
            $0.storageClient.loadSessions = { [hike] }
        }
        store.exhaustivity = .off

        await store.send(\.hikeReceivedFromWatch, hike)
        // Asserted rather than skipped: reloading History is the visible half of this
        // feature. Without it the hike is on disk and the tab still shows yesterday's.
        await store.receive(\.elevationChart.task)
        await store.receive(\.elevationChart.sessionsLoaded.success)

        #expect(store.state.elevationChart.sessions.map(\.id) == [hike.id])
        #expect(imported.value.map(\.id) == [hike.id])
        #expect(savedHeaders.value.isEmpty)
        #expect(imported.value.first?.locationPoints.count == hike.locationPoints.count)
    }

    /// A hike that cannot be stored must say so. It has already left the watch by this
    /// point, so swallowing the error loses it with nothing on screen to explain why.
    @Test("A failed import is surfaced rather than swallowed")
    func failedImportSurfaces() async throws {
        struct Boom: Error {}
        let store = await TestStore(initialState: AppFeature.State()) {
            AppFeature()
        } withDependencies: {
            $0.storageClient.importSession = { _ in throw Boom() }
        }
        store.exhaustivity = .off

        await store.send(\.hikeReceivedFromWatch, HikingSession.mockCompleted)
        await store.skipReceivedActions()

        #expect(store.state.elevationChart.errorMessage != nil)
    }
}

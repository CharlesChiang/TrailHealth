import Foundation
import Testing
import CoreLocation
import LRUCache
import GISTools
@testable import TrailHealth

// MARK: - Chart derivation

struct ElevationDerivationTests {

    @Test("Distance axis starts at zero and never goes backwards")
    func distanceAxisIsMonotonic() {
        let session = ascendingSession(pointCount: 6)

        let points = [ElevationPoint].derive(from: session)

        #expect(points.count == 6)
        #expect(points.first?.distanceMeters == 0)
        for (earlier, later) in zip(points, points.dropFirst()) {
            #expect(later.distanceMeters >= earlier.distanceMeters)
        }
    }

    @Test("Heart rate is interpolated between samples onto the distance axis")
    func heartRateInterpolation() throws {
        var session = ascendingSession(pointCount: 5)
        session.heartRateSamples = [
            HeartRateSample(timestamp: .fixture, bpm: 100),
            HeartRateSample(timestamp: Date.fixture.addingTimeInterval(240), bpm: 140),
        ]

        let points = [ElevationPoint].derive(from: session)

        #expect(points.first?.heartRateBPM == 100)
        #expect(points.last?.heartRateBPM == 140)

        let middle = try #require(points.dropFirst().dropLast().first)
        let bpm = try #require(middle.heartRateBPM)
        #expect(bpm > 100 && bpm < 140)
    }

    @Test("A track with no heart rate yields nil rather than a fabricated value")
    func noHeartRateStaysNil() {
        let points = [ElevationPoint].derive(from: ascendingSession(pointCount: 3))

        #expect(points.allSatisfy { $0.heartRateBPM == nil })
    }

    @Test("An empty track derives no chart points")
    func emptyTrack() {
        #expect([ElevationPoint].derive(from: HikingSession(id: UUID(0), startDate: .fixture)).isEmpty)
    }
}

// MARK: - Session statistics

struct SessionStatisticsTests {

    @Test("Elevation gain counts only ascents, ignoring descents")
    func elevationGainIgnoresDescent() {
        var session = HikingSession(id: UUID(0), startDate: .fixture)
        session.locationPoints = [1_000, 1_100, 1_050, 1_200].enumerated().map { index, altitude in
            LocationPoint.fixture(altitude: altitude, offset: Double(index) * 0.001)
        }

        // Up 100, down 50 (ignored), up 150 → 250.
        #expect(session.elevationGainMeters == 250)
    }

    @Test("Average and maximum heart rate are computed from the samples")
    func heartRateStatistics() throws {
        var session = HikingSession(id: UUID(0), startDate: .fixture)
        session.heartRateSamples = [100, 120, 140].map {
            HeartRateSample(timestamp: .fixture, bpm: $0)
        }

        #expect(try #require(session.averageHeartRate) == 120)
        #expect(try #require(session.maxHeartRate) == 140)
    }

    @Test("The calorie estimate scales with gradient and duration")
    func calorieEstimateScalesWithEffort() {
        var flat = HikingSession(id: UUID(0), startDate: .fixture)
        flat.endDate = Date.fixture.addingTimeInterval(3600)
        flat.locationPoints = (0..<20).map {
            LocationPoint.fixture(altitude: 1_000, offset: Double($0) * 0.002)
        }

        var steep = HikingSession(id: UUID(1), startDate: .fixture)
        steep.endDate = Date.fixture.addingTimeInterval(3600)
        steep.locationPoints = (0..<20).map {
            LocationPoint.fixture(altitude: 1_000 + Double($0) * 40, offset: Double($0) * 0.002)
        }

        #expect(flat.estimatedActiveCalories > 0)
        #expect(steep.estimatedActiveCalories > flat.estimatedActiveCalories)
        // MET is capped at 9, so an hour can't exceed 9 × 70 kg = 630 kcal.
        #expect(steep.estimatedActiveCalories <= 630)
    }

    @Test("A zero-duration session estimates no calories")
    func zeroDurationNoCalories() {
        var session = HikingSession(id: UUID(0), startDate: .fixture)
        session.endDate = .fixture

        #expect(session.estimatedActiveCalories == 0)
    }
}

// MARK: - GeoJSON export via GISTools

struct TrackGeoJSONTests {

    @Test("A recorded track exports as a GeoJSON Feature with a LineString")
    func trackExportsAsFeature() throws {
        var session = ascendingSession(pointCount: 4)
        session.endDate = Date.fixture.addingTimeInterval(1800)

        let feature = try #require(session.trackFeature)

        #expect(feature.geometry is LineString)
        #expect(feature.properties["sessionId"] as? String == session.id.uuidString)
    }

    @Test("Exported GeoJSON is valid and round-trips back through GISTools")
    func geoJSONRoundTrips() throws {
        let session = ascendingSession(pointCount: 4)

        let data = try #require(session.trackGeoJSONData)
        let json = try JSONSerialization.jsonObject(with: data)
        let reparsed = try #require(Feature(json: json))

        let line = try #require(reparsed.geometry as? LineString)
        #expect(line.coordinates.count == 4)
        // GeoJSON is lon/lat; the first vertex must match the first recorded fix.
        #expect(abs(line.coordinates[0].latitude - session.locationPoints[0].latitude) < 0.000001)
    }

    @Test("A track too short to form a line exports nothing")
    func singlePointHasNoLine() {
        var session = HikingSession(id: UUID(0), startDate: .fixture)
        session.locationPoints = [.fixture(altitude: 1_000)]

        #expect(session.trackLineString == nil)
        #expect(session.trackGeoJSONData == nil)
    }
}

// MARK: - Tile math

struct TileMathTests {

    @Test("Tile bounds are ordered south-west to north-east")
    func tileBoundsOrdering() {
        let bounds = TileMath.bounds(z: 12, x: 2_180, y: 1_430)

        #expect(bounds.sw.latitude < bounds.ne.latitude)
        #expect(bounds.sw.longitude < bounds.ne.longitude)
    }

    @Test("Zoom 0 is a single tile spanning the whole world")
    func zoomZeroCoversWorld() {
        let bounds = TileMath.bounds(z: 0, x: 0, y: 0)

        #expect(abs(bounds.sw.longitude - -180) < 0.0001)
        #expect(abs(bounds.ne.longitude - 180) < 0.0001)
        // Web Mercator clips near ±85.05°.
        #expect(bounds.ne.latitude > 85 && bounds.ne.latitude < 86)
    }

    @Test("Tile count grows with zoom for the same bounding box")
    func tileCountGrowsWithZoom() {
        let sw = CLLocationCoordinate2D(latitude: 47.3, longitude: 10.8)
        let ne = CLLocationCoordinate2D(latitude: 47.5, longitude: 11.2)

        let atTen = TileMath.tiles(southWest: sw, northEast: ne, zoom: 10).count
        let atTwelve = TileMath.tiles(southWest: sw, northEast: ne, zoom: 12).count

        #expect(atTen >= 1)
        #expect(atTwelve > atTen)
    }

    @Test("A tile's own bounds resolve back to that tile")
    func tileRoundTrip() {
        let z = 11, x = 1_090, y = 715
        let bounds = TileMath.bounds(z: z, x: x, y: y)

        let tiles = TileMath.tiles(southWest: bounds.sw, northEast: bounds.ne, zoom: z)

        #expect(tiles.contains { $0.x == x && $0.y == y })
    }
}

// MARK: - LRU eviction

struct LRUCacheTests {

    @Test("The least recently used entry is evicted once the cost limit is passed")
    func costLimitEviction() {
        let cache = LRUCache<String, Data>(totalCostLimit: 25)
        cache.setValue(Data(repeating: 0, count: 10), forKey: "a", cost: 10)
        cache.setValue(Data(repeating: 0, count: 10), forKey: "b", cost: 10)

        // Touching "a" makes "b" the least recently used.
        _ = cache.value(forKey: "a")
        cache.setValue(Data(repeating: 0, count: 10), forKey: "c", cost: 10)

        #expect(cache.value(forKey: "a") != nil)
        #expect(cache.value(forKey: "b") == nil)
        #expect(cache.value(forKey: "c") != nil)
    }

    @Test("The count limit evicts independently of cost")
    func countLimitEviction() {
        let cache = LRUCache<Int, String>(countLimit: 3)
        for (key, value) in [(1, "one"), (2, "two"), (3, "three"), (4, "four")] {
            cache.setValue(value, forKey: key)
        }

        #expect(cache.value(forKey: 1) == nil)
        #expect(cache.value(forKey: 4) != nil)
    }

    @Test("Clearing removes every entry")
    func clearingEmptiesCache() {
        let cache = LRUCache<String, Bool>(countLimit: 10)
        cache.setValue(true, forKey: "12/2180/1430")
        cache.removeAllValues()

        #expect(cache.value(forKey: "12/2180/1430") == nil)
    }
}

// MARK: - Shared fixture

private func ascendingSession(pointCount: Int) -> HikingSession {
    var session = HikingSession(id: UUID(0), startDate: .fixture)
    session.locationPoints = (0..<pointCount).map { index in
        LocationPoint(
            timestamp: Date.fixture.addingTimeInterval(Double(index) * 60),
            latitude: 47.42 + Double(index) * 0.001,
            longitude: 10.99,
            altitude: 1_000 + Double(index) * 100,
            horizontalAccuracy: 5,
            speed: 1.1
        )
    }
    return session
}

// MARK: - Distance

struct DistanceTests {

    @Test("Distance is identical across repeated calls")
    func distanceIsDeterministic() {
        let a = LocationPoint.fixture(altitude: 1_000)
        let b = LocationPoint.fixture(altitude: 1_000, offset: 0.01)

        // CLLocation.distance(from:) does not guarantee this, which is why the model
        // computes its own — anything derived from it can then be asserted exactly.
        #expect(a.distance(to: b) == a.distance(to: b))
    }

    @Test("Haversine agrees with CoreLocation to well within GPS accuracy")
    func distanceMatchesCoreLocation() {
        // Segment lengths spanning a single GPS fix up to a long valley traverse.
        for offset in [0.00005, 0.0005, 0.005, 0.05] {
            let a = LocationPoint.fixture(altitude: 1_000)
            let b = LocationPoint.fixture(altitude: 1_000, offset: offset)

            let haversine = a.distance(to: b)
            let coreLocation = a.clLocation.distance(from: b.clLocation)
            let relativeError = abs(haversine - coreLocation) / coreLocation

            #expect(relativeError < 0.005, "offset \(offset) drifted \(relativeError)")
        }
    }

    @Test("Distance is symmetric and zero for a repeated fix")
    func distanceProperties() {
        let a = LocationPoint.fixture(altitude: 900)
        let b = LocationPoint.fixture(altitude: 900, offset: 0.02)

        #expect(a.distance(to: a) == 0)
        #expect(abs(a.distance(to: b) - b.distance(to: a)) < 0.000001)
    }
}

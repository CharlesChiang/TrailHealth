import Foundation
import CoreLocation
import Dependencies
import DependenciesMacros

// The companion recommendation service (`trail-advisor`).
//
// It exists to do three things this app cannot: aggregate Outdooractive's two-phase API
// server-side, precompute terrain features the API doesn't expose, and hold the ranking
// logic somewhere it can change without an App Store release.

// MARK: - Wire types

/// What the app sends. **Note what is not here.**
///
/// No heart rate, no per-hike records, no GPS traces, no timestamps, no identifier. The
/// device derives this envelope locally from its own history and sends only the result.
/// Two anonymous scalars is a real reduction from a hike history — it is not anonymity,
/// and it shouldn't be described as such.
struct ServiceConstraints: Encodable, Sendable, Equatable {
    var targetDistanceKm: Double?
    var maxAscentMeters: Double?
    var maxDifficulty: Int?
    var referenceDistanceKm: Double?
    var referenceAscentMeters: Double?
    var paceMinPerKm: Double?
}

struct ServiceRecommendations: Sendable, Equatable {
    var picks: [TrailRecommendation]
    var candidates: [Trail]
    /// Which engine the service itself used, echoed so the app can report the truth rather
    /// than "service" for something the service ranked locally.
    var serviceEngine: String
}

enum TrailAdvisorError: Error, LocalizedError {
    case notConfigured
    case http(Int)
    case noCoverage

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "No service URL is configured."
        case let .http(code): return "The service returned HTTP \(code)."
        case .noCoverage: return "The service has no routes for this area."
        }
    }
}

// MARK: - Client

@DependencyClient
struct TrailAdvisorClient: Sendable {
    var isConfigured: @Sendable () -> Bool = { false }
    var recommend: @Sendable (
        _ query: String,
        _ constraints: ServiceConstraints?,
        _ center: CLLocationCoordinate2D,
        _ radiusKm: Double,
        _ limit: Int
    ) async throws -> ServiceRecommendations
}

extension TrailAdvisorClient: DependencyKey {

    /// Where the service lives.
    ///
    /// The default is the deployed instance, so someone who clones this repository and
    /// presses Run gets the full experience without setting anything up. Point
    /// `TRAIL_ADVISOR_URL` at `http://127.0.0.1:8080` in the scheme's environment to work
    /// against a locally-run service instead.
    ///
    /// HTTPS matters here beyond good practice: `.dev` is on the HSTS preload list, so the
    /// connection is encrypted or it does not happen, and App Transport Security is
    /// satisfied without an exception.
    static var baseURL: URL? {
        if let override = ProcessInfo.processInfo.environment["TRAIL_ADVISOR_URL"],
           let url = URL(string: override) {
            return url
        }
        return URL(string: "https://api.tcchiang.dev")
    }

    static let liveValue = TrailAdvisorClient(
        isConfigured: { baseURL != nil },
        recommend: { query, constraints, center, radiusKm, limit in
            guard let baseURL else { throw TrailAdvisorError.notConfigured }

            var request = URLRequest(url: baseURL.appendingPathComponent("v1/recommendations"))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            // Short on purpose. A recommendation the hiker waits ten seconds for is worse
            // than one the phone produces instantly, so the budget is tight and a timeout
            // is a fallback rather than an error.
            request.timeoutInterval = 8

            request.httpBody = try JSONEncoder().encode(ServiceRequest(
                query: query,
                area: .init(lat: center.latitude, lon: center.longitude, radiusKm: radiusKm),
                constraints: constraints,
                limit: limit))

            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw http.statusCode == 503
                    ? TrailAdvisorError.noCoverage
                    : TrailAdvisorError.http(http.statusCode)
            }

            let decoded = try JSONDecoder().decode(ServiceResponse.self, from: data)
            return ServiceRecommendations(
                picks: decoded.picks.map {
                    TrailRecommendation(trailID: $0.trailId, reason: $0.reason)
                },
                candidates: decoded.candidates.map(\.asTrail),
                serviceEngine: decoded.engine)
        }
    )

    static let previewValue = TrailAdvisorClient(
        isConfigured: { true },
        recommend: { _, _, _, _, _ in
            try await Task.sleep(for: .milliseconds(300))
            return ServiceRecommendations(
                picks: Trail.mockPreviews.map {
                    TrailRecommendation(trailID: $0.id, reason: "Preview recommendation.")
                },
                candidates: Trail.mockPreviews,
                serviceEngine: "localScoring")
        }
    )

    static let testValue = TrailAdvisorClient()
}

extension DependencyValues {
    var trailAdvisorClient: TrailAdvisorClient {
        get { self[TrailAdvisorClient.self] }
        set { self[TrailAdvisorClient.self] = newValue }
    }
}

// MARK: - Codable shapes

private struct ServiceRequest: Encodable {
    struct Area: Encodable {
        let lat: Double
        let lon: Double
        let radiusKm: Double
    }
    let query: String
    let area: Area
    let constraints: ServiceConstraints?
    let limit: Int
}

private struct ServiceResponse: Decodable {
    struct Pick: Decodable {
        let trailId: String
        let reason: String
    }
    struct Candidate: Decodable {
        let id: String
        let title: String
        let summary: String
        let lengthMeters: Double
        let ascentMeters: Int
        let descentMeters: Int
        let difficulty: Int
        let categoryName: String
        let imageURL: String?
        let geometry: String

        /// The service returns geometry in Outdooractive's own wire format rather than
        /// GeoJSON, so it parses with the same code the app already uses for the API's
        /// responses — one parser, not two that can disagree.
        var asTrail: Trail {
            Trail(
                id: id,
                title: title,
                summary: summary,
                lengthMeters: lengthMeters,
                ascentMeters: ascentMeters,
                descentMeters: descentMeters,
                difficulty: difficulty,
                coordinates: OATour.parseGeometry(geometry),
                imageURL: imageURL.flatMap(URL.init(string:)),
                categoryName: categoryName)
        }
    }
    let engine: String
    let picks: [Pick]
    let candidates: [Candidate]
}

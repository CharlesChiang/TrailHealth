import Foundation
import CoreLocation
import Dependencies
import DependenciesMacros

// Wraps the Outdooractive Data API using the public test credentials documented at
// developers.outdooractive.com.
//
// The API has no single "search tours near here" call. Discovery is two-phase:
//   1. /filter/{type}  → a list of bare IDs
//   2. /oois/{id,id,…} → the full objects for those IDs
// so `fetchRoutes` performs both and returns fully-populated Trails.
//
// **There is no location filtering, and there cannot be one here.** `/filter/tour` accepts
// `lat`, `lon` and `radius` and ignores all three: calls 480 km apart return the identical
// ~9,800 ids, as does a call with no location parameters at all. This method used to be
// `searchNearby(center:radiusKm:)` and sent those parameters, which made both the code and
// the UI claim a filter that was never applied. Filtering client-side would mean pulling
// the whole catalogue down to the phone first — which is exactly the job the companion
// service exists to do.
@DependencyClient
struct TrailAPIClient: Sendable {
    var fetchRoutes: @Sendable (_ limit: Int) async throws -> [Trail]
    var fetchTrail: @Sendable (_ id: String) async throws -> Trail
    var categoryTree: @Sendable () async throws -> [TrailCategory]
}

// MARK: - DependencyKey

extension TrailAPIClient: DependencyKey {
    static let liveValue = TrailAPIClient(
        fetchRoutes: { limit in
            let ids = try await OAAPI.fetchIDs(limit: limit)
            guard !ids.isEmpty else { return [] }
            return try await OAAPI.fetchTours(ids: ids)
                .map { $0.toTrail() }
                .filter { !$0.coordinates.isEmpty }
        },
        fetchTrail: { id in
            guard let tour = try await OAAPI.fetchTours(ids: [id]).first else {
                throw TrailAPIError.notFound(id)
            }
            return tour.toTrail()
        },
        categoryTree: {
            try await OAAPI.fetchCategoryTree()
        }
    )

    static let previewValue = TrailAPIClient(
        fetchRoutes: { _ in
            try await Task.sleep(for: .milliseconds(400))
            return Trail.mockPreviews
        },
        fetchTrail: { id in
            Trail.mockPreviews.first { $0.id == id } ?? .mockZugspitz
        },
        categoryTree: { [] }
    )

    static let testValue = TrailAPIClient()
}

extension DependencyValues {
    var trailAPIClient: TrailAPIClient {
        get { self[TrailAPIClient.self] }
        set { self[TrailAPIClient.self] = newValue }
    }
}

// MARK: - Networking

private enum OAAPI {
    static let baseURL = "https://www.outdooractive.com/api/project/api-dev-oa"
    static let apiKey = "yourtest-outdoora-ctiveapi"

    private static func get(_ path: String, query: [URLQueryItem] = []) async throws -> Data {
        guard var components = URLComponents(string: baseURL + path) else {
            throw TrailAPIError.badURL
        }
        components.queryItems = [URLQueryItem(name: "key", value: apiKey)] + query
        guard let url = components.url else { throw TrailAPIError.badURL }

        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 20

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw TrailAPIError.httpError(-1)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw TrailAPIError.httpError(http.statusCode)
        }
        return data
    }

    /// Phase 1 — the filter endpoint returns only `{"data":[{"id":"…"}]}`.
    ///
    /// It honours **none** of the filters it accepts. `limit` is ignored — every call comes
    /// back with ~9,800 ids — and so are `lat`, `lon`, and `radius`, verified by comparing
    /// responses from coordinates 480 km apart against one with no location at all: byte
    /// for byte the same set.
    ///
    /// So nothing is sent but the key, and the truncation happens here. Sending parameters
    /// the server ignores would imply a filter is being applied when none is.
    static func fetchIDs(limit: Int) async throws -> [String] {
        let data = try await get("/filter/tour")
        let decoded = try JSONDecoder().decode(OAFilterResponse.self, from: data)
        return Array(decoded.data.map(\.id).prefix(limit))
    }

    /// Phase 2 — batch-fetch full objects. The API caps the URL length, so chunk the IDs.
    static func fetchTours(ids: [String]) async throws -> [OATour] {
        var all: [OATour] = []
        for chunk in ids.chunked(into: 10) {
            let data = try await get("/oois/\(chunk.joined(separator: ","))")
            let decoded = try JSONDecoder().decode(OAOoisResponse.self, from: data)
            all.append(contentsOf: decoded.tour ?? [])
        }
        return all
    }

    static func fetchCategoryTree() async throws -> [TrailCategory] {
        let data = try await get("/category/tree/tour")
        let decoded = try JSONDecoder().decode(OACategoryTreeResponse.self, from: data)
        return decoded.category?.map { $0.toCategory() } ?? []
    }
}

private extension Array {
    func chunked(into size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map {
            Array(self[$0 ..< Swift.min($0 + size, count)])
        }
    }
}

// MARK: - Errors

enum TrailAPIError: LocalizedError, Equatable {
    case badURL
    case httpError(Int)
    case notFound(String)

    var errorDescription: String? {
        switch self {
        case .badURL:
            return "Could not construct the API URL."
        case .httpError(let code):
            return "The Outdooractive API returned HTTP \(code)."
        case .notFound(let id):
            return "Trail \(id) was not found."
        }
    }
}

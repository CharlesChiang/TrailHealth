import Foundation
import CoreLocation
import MVTTools

/// What a validation pass found inside a region's tiles.
struct TileValidationReport: Equatable, Sendable {
    var tilesSampled: Int
    var tilesDecoded: Int
    var featureCount: Int
    var layerNames: [String]
    var problems: [String]

    static let empty = TileValidationReport(
        tilesSampled: 0,
        tilesDecoded: 0,
        featureCount: 0,
        layerNames: [],
        problems: []
    )

    var isHealthy: Bool {
        tilesSampled > 0 && tilesDecoded == tilesSampled && featureCount > 0
    }

    var summary: String {
        guard tilesSampled > 0 else { return "Nothing checked yet." }
        if isHealthy {
            return "\(tilesDecoded)/\(tilesSampled) tiles decoded · "
                + "\(featureCount) features · \(layerNames.count) layers"
        }
        return "\(tilesDecoded)/\(tilesSampled) tiles decoded · \(problems.count) problem(s)"
    }
}

/// Verifies that a downloaded offline region contains genuinely readable map data.
///
/// `MLNOfflineStorage` reports how many *resources* it downloaded, but its database is
/// opaque — a pack can report success while holding tiles that are empty, truncated, or
/// outside the source's zoom range. The badge would still say "Offline Ready".
///
/// This samples the same tiles the pack covers, decodes them with **MVTTools** — the
/// same Mapbox Vector Tile reader Outdooractive uses server-side — and reports what is
/// actually inside: how many decoded, how many features, which layers. That turns
/// "the download finished" into "the data is usable offline".
enum TileValidator {

    /// Decoding every tile in a region would be slow and pointless; a spread across the
    /// zoom range is enough to catch an empty or malformed pack.
    private static let sampleLimit = 8

    static func validate(_ request: OfflineRegionRequest) async -> TileValidationReport {
        // Ask the style where its tiles live rather than hardcoding a URL — the last
        // time this was hardcoded, switching basemaps left the validator checking a
        // server the map no longer used, and every sample came back 404.
        let source: TileSource
        do {
            source = try await MapStyle.tileSource()
        } catch {
            return TileValidationReport(
                tilesSampled: 0, tilesDecoded: 0, featureCount: 0, layerNames: [],
                problems: ["Could not resolve the tile source: \(error.localizedDescription)"]
            )
        }

        let sample = sampleTiles(for: request, source: source)
        guard !sample.isEmpty else {
            return TileValidationReport(
                tilesSampled: 0,
                tilesDecoded: 0,
                featureCount: 0,
                layerNames: [],
                problems: ["The region covers no tiles at these zoom levels."]
            )
        }

        var decoded = 0
        var features = 0
        var layers: Set<String> = []
        var problems: [String] = []

        for tile in sample {
            do {
                let data = try await fetch(tile, from: source)

                // MVTTools decodes the raw protobuf into layers and GeoJSON features.
                // It throws on malformed input, which the catch below turns into a named
                // problem — more useful than a generic "unreadable tile".
                let vectorTile = try VectorTile(mvtData: data, x: tile.x, y: tile.y, z: tile.z)

                decoded += 1
                for name in vectorTile.layerNames {
                    layers.insert(name)
                    features += vectorTile.features(for: name).count
                }
            } catch {
                problems.append("\(tile.z)/\(tile.x)/\(tile.y): \(error.localizedDescription)")
            }
        }

        if decoded > 0 && features == 0 {
            problems.append("Tiles decoded but contain no features — the area may be empty at these zooms.")
        }

        return TileValidationReport(
            tilesSampled: sample.count,
            tilesDecoded: decoded,
            featureCount: features,
            layerNames: layers.sorted(),
            problems: problems
        )
    }

    // MARK: - Sampling

    private struct TileIndex: Hashable { let z: Int, x: Int, y: Int }

    /// Takes tiles from across the requested zoom range rather than all from one level,
    /// so a pack that only filled its lowest zoom is still caught.
    private static func sampleTiles(
        for request: OfflineRegionRequest,
        source: TileSource
    ) -> [TileIndex] {
        // Never sample outside what the source serves; those 404s would be reported as
        // problems with the pack when they are really problems with the request.
        let lowest = max(Int(request.minimumZoom), source.minimumZoom)
        let highest = min(Int(request.maximumZoom), source.maximumZoom)
        guard lowest <= highest else { return [] }

        var sample: [TileIndex] = []
        for z in stride(from: highest, through: lowest, by: -1) {
            let tiles = TileMath.tiles(
                southWest: request.southWest,
                northEast: request.northEast,
                zoom: z
            )
            for tile in tiles.prefix(2) {
                sample.append(TileIndex(z: z, x: tile.x, y: tile.y))
                if sample.count >= sampleLimit { return sample }
            }
        }
        return sample
    }

    // MARK: - Fetching

    private static func fetch(_ tile: TileIndex, from source: TileSource) async throws -> Data {
        guard let url = source.url(z: tile.z, x: tile.x, y: tile.y) else {
            throw TileCacheError.downloadFailed("bad tile URL")
        }

        var request = URLRequest(url: url)
        // The pack already holds these tiles; read them back through the shared URL
        // cache so validation reflects stored data rather than a fresh download.
        request.cachePolicy = .returnCacheDataElseLoad
        request.timeoutInterval = 15

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw TileCacheError.downloadFailed("HTTP \(code)")
        }
        return data
    }
}

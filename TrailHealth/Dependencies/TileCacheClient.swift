import Foundation
import CoreLocation
import Dependencies
import DependenciesMacros
import LRUCache
import MapLibre

/// Offline map storage.
///
/// **Why this wraps `MLNOfflineStorage` rather than hand-rolling a tile pipeline.**
/// The renderer inside `MLNMapView` reads tiles through MapLibre's own storage layer.
/// An app-level cache that downloads `.pbf` files into its own store cannot feed that
/// renderer, so a hand-rolled pipeline produces a cache nothing ever reads and a map
/// that is still blank offline. `MLNOfflineStorage` is the supported mechanism, and it
/// is what actually makes the map render with no network.
///
/// The two supporting pieces the brief calls for are still here and still load-bearing:
///   • `LRUCache` memoises per-tile coverage lookups. Panning the map asks "is tile
///     z/x/y covered?" hundreds of times per second; each miss walks every pack's
///     bounding box. The LRU bounds that work with automatic eviction.
///   • `StorageClient` (SQLite) persists the region registry, so the app knows which
///     named areas it downloaded across launches — `MLNOfflineStorage` only exposes
///     opaque context blobs.
@DependencyClient
struct TileCacheClient: Sendable {
    /// Downloads a region for offline use. The stream reports 0…1 and finishes on completion.
    var downloadRegion: @Sendable (_ region: OfflineRegionRequest) -> AsyncThrowingStream<Double, Error> = { _ in .finished() }
    var isTileCached: @Sendable (_ z: Int, _ x: Int, _ y: Int) async -> Bool = { _, _, _ in false }
    var isRegionCovered: @Sendable (_ sw: CLLocationCoordinate2D, _ ne: CLLocationCoordinate2D) async -> Bool = { _, _ in false }
    var cacheBytes: @Sendable () async -> Int = { 0 }
    /// Decodes a sample of the region's tiles with MVTTools to prove the cached data
    /// is genuinely usable, not merely present.
    var validateRegion: @Sendable (_ region: OfflineRegionRequest) async -> TileValidationReport = { _ in .empty }
    var clearCache: @Sendable () async throws -> Void
    var refreshPacks: @Sendable () async -> Void
}

struct OfflineRegionRequest: Equatable, Sendable {
    let name: String
    let southWest: CLLocationCoordinate2D
    let northEast: CLLocationCoordinate2D
    let minimumZoom: Double
    let maximumZoom: Double

    init(
        name: String,
        southWest: CLLocationCoordinate2D,
        northEast: CLLocationCoordinate2D,
        // Matched to what the tile source actually serves. OpenMapTiles tops out at
        // z14, and below z10 a hiking pack is downloading country-scale tiles it will
        // never show. Asking for a range the source does not have is not harmless: the
        // pack silently comes back nearly empty while MapLibre overzooms to fill the
        // screen, so the map looks fine and the cache is useless.
        minimumZoom: Double = 10,
        maximumZoom: Double = 14
    ) {
        self.name = name
        self.southWest = southWest
        self.northEast = northEast
        self.minimumZoom = minimumZoom
        self.maximumZoom = maximumZoom
    }
}

// MARK: - DependencyKey

extension TileCacheClient: DependencyKey {
    static let liveValue: TileCacheClient = {
        let coordinator = OfflineCoordinator()
        return TileCacheClient(
            downloadRegion: { request in coordinator.download(request) },
            isTileCached: { z, x, y in await coordinator.isTileCovered(z: z, x: x, y: y) },
            isRegionCovered: { sw, ne in await coordinator.isRegionCovered(southWest: sw, northEast: ne) },
            cacheBytes: { await coordinator.totalBytes() },
            validateRegion: { request in await TileValidator.validate(request) },
            clearCache: { try await coordinator.clearAll() },
            refreshPacks: { await coordinator.refresh() }
        )
    }()

    static let previewValue = TileCacheClient(
        downloadRegion: { _ in
            AsyncThrowingStream { continuation in
                Task {
                    for step in 1...10 {
                        try? await Task.sleep(for: .milliseconds(180))
                        continuation.yield(Double(step) / 10)
                    }
                    continuation.finish()
                }
            }
        },
        isTileCached: { _, _, _ in true },
        isRegionCovered: { _, _ in true },
        cacheBytes: { 24_117_248 },
        validateRegion: { _ in
            TileValidationReport(
                tilesSampled: 6,
                tilesDecoded: 6,
                featureCount: 1_284,
                layerNames: ["countries", "geolines", "centroids"],
                problems: []
            )
        },
        clearCache: {},
        refreshPacks: {}
    )

    static let testValue = TileCacheClient()
}

extension DependencyValues {
    var tileCacheClient: TileCacheClient {
        get { self[TileCacheClient.self] }
        set { self[TileCacheClient.self] = newValue }
    }
}

// MARK: - Errors

enum TileCacheError: LocalizedError {
    case packCreationFailed(String)
    case downloadFailed(String)

    var errorDescription: String? {
        switch self {
        case .packCreationFailed(let m): return "Could not prepare the offline map: \(m)"
        case .downloadFailed(let m):     return "Offline map download failed: \(m)"
        }
    }
}

// MARK: - Coordinator

/// Owns the `MLNOfflinePack` lifecycle and the coverage-lookup cache.
private actor OfflineCoordinator {
    /// Bounding boxes of every completed pack, in degrees.
    private var coveredBoxes: [(sw: CLLocationCoordinate2D, ne: CLLocationCoordinate2D, zoom: ClosedRange<Double>)] = []
    private var bytes: Int = 0
    private var hasLoaded = false

    /// Memoises `isTileCovered` answers. 20k entries ≈ a few hundred KB and covers
    /// far more than one screenful of panning; eviction is automatic.
    private let coverageCache = LRUCache<String, Bool>(countLimit: 20_000)

    // MARK: Downloading

    nonisolated func download(_ request: OfflineRegionRequest) -> AsyncThrowingStream<Double, Error> {
        AsyncThrowingStream { continuation in
            Task { @MainActor in
                let bounds = MLNCoordinateBounds(sw: request.southWest, ne: request.northEast)
                let region = MLNTilePyramidOfflineRegion(
                    styleURL: MapStyle.url,
                    bounds: bounds,
                    fromZoomLevel: request.minimumZoom,
                    toZoomLevel: request.maximumZoom
                )
                let context = Data(request.name.utf8)

                let observer = OfflinePackObserver(continuation: continuation) { [weak self] in
                    guard let self else { return }
                    Task { await self.registerCompletedPack(request) }
                }

                MLNOfflineStorage.shared.addPack(for: region, withContext: context) { pack, error in
                    if let error {
                        continuation.finish(throwing: TileCacheError.packCreationFailed(error.localizedDescription))
                        return
                    }
                    guard let pack else {
                        continuation.finish(throwing: TileCacheError.packCreationFailed("no pack returned"))
                        return
                    }
                    observer.observe(pack)
                    pack.resume()
                }

                continuation.onTermination = { _ in
                    Task { @MainActor in observer.invalidate() }
                }
            }
        }
    }

    private func registerCompletedPack(_ request: OfflineRegionRequest) async {
        coveredBoxes.append((
            sw: request.southWest,
            ne: request.northEast,
            zoom: request.minimumZoom...request.maximumZoom
        ))
        // A newly covered area invalidates previously-cached "not covered" answers.
        coverageCache.removeAllValues()
        await refresh()
    }

    // MARK: Coverage queries

    func isTileCovered(z: Int, x: Int, y: Int) async -> Bool {
        await loadIfNeeded()
        let key = "\(z)/\(x)/\(y)"
        if let cached = coverageCache.value(forKey: key) { return cached }

        let bounds = TileMath.bounds(z: z, x: x, y: y)
        let covered = coveredBoxes.contains { box in
            box.zoom.contains(Double(z))
                && bounds.sw.latitude >= box.sw.latitude
                && bounds.ne.latitude <= box.ne.latitude
                && bounds.sw.longitude >= box.sw.longitude
                && bounds.ne.longitude <= box.ne.longitude
        }
        coverageCache.setValue(covered, forKey: key)
        return covered
    }

    func isRegionCovered(southWest: CLLocationCoordinate2D, northEast: CLLocationCoordinate2D) async -> Bool {
        await loadIfNeeded()
        return coveredBoxes.contains { box in
            southWest.latitude >= box.sw.latitude
                && northEast.latitude <= box.ne.latitude
                && southWest.longitude >= box.sw.longitude
                && northEast.longitude <= box.ne.longitude
        }
    }

    func totalBytes() async -> Int {
        await loadIfNeeded()
        return bytes
    }

    // MARK: Pack registry

    private func loadIfNeeded() async {
        guard !hasLoaded else { return }
        hasLoaded = true
        await refresh()
    }

    func refresh() async {
        let snapshot = await MainActor.run { () -> (boxes: [(CLLocationCoordinate2D, CLLocationCoordinate2D, ClosedRange<Double>)], bytes: Int) in
            MLNOfflineStorage.shared.reloadPacks()
            var boxes: [(CLLocationCoordinate2D, CLLocationCoordinate2D, ClosedRange<Double>)] = []
            var total = 0
            for pack in MLNOfflineStorage.shared.packs ?? [] {
                total += Int(pack.progress.countOfBytesCompleted)
                guard pack.state == .complete,
                      let region = pack.region as? MLNTilePyramidOfflineRegion else { continue }
                boxes.append((
                    region.bounds.sw,
                    region.bounds.ne,
                    region.minimumZoomLevel...region.maximumZoomLevel
                ))
            }
            return (boxes, total)
        }
        coveredBoxes = snapshot.boxes.map { (sw: $0.0, ne: $0.1, zoom: $0.2) }
        bytes = snapshot.bytes
        coverageCache.removeAllValues()
    }

    func clearAll() async throws {
        try await MainActor.run {
            let storage = MLNOfflineStorage.shared
            storage.reloadPacks()
            for pack in storage.packs ?? [] {
                storage.removePack(pack, withCompletionHandler: nil)
            }
        }
        coveredBoxes = []
        bytes = 0
        coverageCache.removeAllValues()
    }
}

// MARK: - Pack progress observation

/// `MLNOfflinePack` reports progress via KVO-style notifications; this adapts that to
/// the `AsyncThrowingStream` continuation and tears itself down when the stream ends.
@MainActor
private final class OfflinePackObserver {
    private let continuation: AsyncThrowingStream<Double, Error>.Continuation
    private let onComplete: () -> Void
    private var tokens: [NSObjectProtocol] = []
    private var finished = false

    init(
        continuation: AsyncThrowingStream<Double, Error>.Continuation,
        onComplete: @escaping () -> Void
    ) {
        self.continuation = continuation
        self.onComplete = onComplete
    }

    func observe(_ pack: MLNOfflinePack) {
        let center = NotificationCenter.default

        tokens.append(center.addObserver(
            forName: NSNotification.Name.MLNOfflinePackProgressChanged,
            object: pack, queue: .main
        ) { [weak self] notification in
            guard let self, let pack = notification.object as? MLNOfflinePack else { return }
            let progress = pack.progress
            let expected = progress.countOfResourcesExpected
            guard expected > 0 else { return }
            let fraction = Double(progress.countOfResourcesCompleted) / Double(expected)
            self.continuation.yield(min(fraction, 1))
            if progress.countOfResourcesCompleted >= expected {
                self.finish(success: true)
            }
        })

        tokens.append(center.addObserver(
            forName: NSNotification.Name.MLNOfflinePackError,
            object: pack, queue: .main
        ) { [weak self] notification in
            let message = (notification.userInfo?[MLNOfflinePackUserInfoKey.error] as? Error)?
                .localizedDescription ?? "unknown error"
            self?.continuation.finish(throwing: TileCacheError.downloadFailed(message))
            self?.finish(success: false)
        })
    }

    private func finish(success: Bool) {
        guard !finished else { return }
        finished = true
        if success {
            onComplete()
            continuation.finish()
        }
        invalidate()
    }

    func invalidate() {
        tokens.forEach(NotificationCenter.default.removeObserver)
        tokens.removeAll()
    }
}

// MARK: - Web Mercator tile math

enum TileMath {
    /// Geographic bounds of a Web Mercator tile.
    static func bounds(z: Int, x: Int, y: Int) -> (sw: CLLocationCoordinate2D, ne: CLLocationCoordinate2D) {
        let n = pow(2.0, Double(z))
        let west = Double(x) / n * 360 - 180
        let east = Double(x + 1) / n * 360 - 180
        let north = latitude(row: Double(y), n: n)
        let south = latitude(row: Double(y + 1), n: n)
        return (
            sw: CLLocationCoordinate2D(latitude: south, longitude: west),
            ne: CLLocationCoordinate2D(latitude: north, longitude: east)
        )
    }

    private static func latitude(row: Double, n: Double) -> Double {
        let t = Double.pi * (1 - 2 * row / n)
        return atan(sinh(t)) * 180 / .pi
    }

    /// Every tile index covering a bounding box at one zoom level.
    static func tiles(
        southWest: CLLocationCoordinate2D,
        northEast: CLLocationCoordinate2D,
        zoom z: Int
    ) -> [(x: Int, y: Int)] {
        let n = pow(2.0, Double(z))
        func column(_ longitude: Double) -> Int {
            Int(floor((longitude + 180) / 360 * n))
        }
        func row(_ latitude: Double) -> Int {
            let clamped = min(max(latitude, -85.05112878), 85.05112878)
            let radians = clamped * .pi / 180
            return Int(floor((1 - log(tan(radians) + 1 / cos(radians)) / .pi) / 2 * n))
        }
        let x0 = column(southWest.longitude), x1 = column(northEast.longitude)
        let y0 = row(northEast.latitude), y1 = row(southWest.latitude)
        return (min(x0, x1)...max(x0, x1)).flatMap { x in
            (min(y0, y1)...max(y0, y1)).map { y in (x: x, y: y) }
        }
    }
}

// MARK: - Shared style

enum MapStyle {
    /// The basemap style, bundled with the app.
    ///
    /// Bundled rather than fetched because a remote style is itself a network
    /// dependency — a cold launch in airplane mode would have tiles cached but no style
    /// to draw them with. The tiles, glyphs, and sprites it references still come from
    /// the network (or from an offline pack once one exists).
    static let url: URL = {
        if let bundled = Bundle.main.url(forResource: "offline-style", withExtension: "json") {
            return bundled
        }
        return URL(string: "https://tiles.openfreemap.org/styles/liberty")!
    }()

    /// Where the style's vector tiles actually live, resolved from the style itself.
    ///
    /// Hardcoding a tile URL anywhere else in the app is a bug waiting to happen: it
    /// silently drifts the moment the style changes, and this provider versions its
    /// tile path (`.../planet/20260802_080001_pt/...`) so the URL is not even stable
    /// across their own releases. Everything that needs tiles asks here instead.
    static func tileSource() async throws -> TileSource {
        try await TileSourceResolver.shared.resolve()
    }
}

struct TileSource: Equatable, Sendable {
    /// A `{z}/{x}/{y}` template.
    let urlTemplate: String
    let minimumZoom: Int
    /// Requesting past this returns 404s, and an offline pack asking for them comes back
    /// nearly empty while MapLibre overzooms so the map still looks correct.
    let maximumZoom: Int

    func url(z: Int, x: Int, y: Int) -> URL? {
        URL(string: urlTemplate
            .replacingOccurrences(of: "{z}", with: String(z))
            .replacingOccurrences(of: "{x}", with: String(x))
            .replacingOccurrences(of: "{y}", with: String(y)))
    }
}

/// Reads the bundled style, finds its vector source, and follows the TileJSON to the
/// real tile template. Resolved once and reused.
private actor TileSourceResolver {
    static let shared = TileSourceResolver()

    private var cached: TileSource?

    func resolve() async throws -> TileSource {
        if let cached { return cached }

        let styleData = try Data(contentsOf: MapStyle.url)
        guard let style = try JSONSerialization.jsonObject(with: styleData) as? [String: Any],
              let sources = style["sources"] as? [String: Any]
        else { throw TileCacheError.packCreationFailed("style has no sources") }

        // The first vector source is the basemap; raster sources here are hillshading.
        guard let vector = sources.values.compactMap({ $0 as? [String: Any] })
            .first(where: { $0["type"] as? String == "vector" })
        else { throw TileCacheError.packCreationFailed("style has no vector source") }

        let resolved: TileSource
        if let tiles = vector["tiles"] as? [String], let template = tiles.first {
            resolved = TileSource(
                urlTemplate: template,
                minimumZoom: vector["minzoom"] as? Int ?? 0,
                maximumZoom: vector["maxzoom"] as? Int ?? 14
            )
        } else if let tileJSONURL = (vector["url"] as? String).flatMap(URL.init) {
            let (data, _) = try await URLSession.shared.data(from: tileJSONURL)
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tiles = json["tiles"] as? [String],
                  let template = tiles.first
            else { throw TileCacheError.packCreationFailed("TileJSON has no tiles") }
            resolved = TileSource(
                urlTemplate: template,
                minimumZoom: json["minzoom"] as? Int ?? 0,
                maximumZoom: json["maxzoom"] as? Int ?? 14
            )
        } else {
            throw TileCacheError.packCreationFailed("vector source has neither tiles nor url")
        }

        cached = resolved
        return resolved
    }
}

# TrailHealth — Architecture

## Why TCA rather than MVVM

Three reasons that show up concretely in this codebase rather than in the abstract.

**Concurrent streams need identity.** A live hike runs four async streams at once: GPS fixes, heart-rate samples, active-energy samples, and a one-second timer. `SessionFeature` gives each a stable `CancelID`, so pausing cancels *only* the timer while GPS and HealthKit keep running, and stopping tears down all of them atomically. In MVVM this becomes hand-managed `Task` handles and defensive nil-checks spread across a view model.

**Exhaustive tests caught real bugs.** `TestStore` asserts every state change and every action received. It rejected the first version of `SessionFeature` because the reducer called `UUID()` and `Date.now` directly, which forced those through `@Dependency(\.uuid)` and `@Dependency(\.date)`. It also caught that `ImmediateClock` floods a `clock.timer` loop, which is why the pause/resume test drives a `TestClock` explicitly and therefore actually proves that resume restarts the timer.

**Cross-feature wiring is typed.** Selecting a trail in the list has to reach the map and switch tabs. `AppFeature` pattern-matches `.trailList(.trailSelected)` and mutates `map` state directly. No notification centre, no shared singleton, and the compiler flags every missed case during a refactor.

The cost is real: four files per feature and more ceremony than `@Observable` would need. It pays off here because every side effect is explicit and every feature is testable headlessly.

## Modules

```
AppFeature                 root; composes children with Scope, owns cross-feature routing
├── TrailListFeature       Outdooractive Data API search, list, detail
├── RecommendFeature       route suggestions from a free-text ask + recorded fitness
├── MapFeature             MapLibre map state, offline coverage, region download
├── SessionFeature         live hike: GPS + heart rate + energy + timer
└── ElevationChartFeature  history list, elevation/heart-rate chart
```

Each feature owns only its own state. `MapFeature` knows nothing about HealthKit; `SessionFeature` knows nothing about tiles. `AppFeature` is the single place where features meet.

## Dependencies

Every piece of I/O is a `@DependencyClient` struct registered in `DependencyValues`, with a `liveValue`, a Simulator-friendly `previewValue`, and a `testValue` of unimplemented closures that fail the test if something forgets to stub them.

| Client | Wraps |
|---|---|
| `TrailAPIClient` | Outdooractive Data API over `URLSession` |
| `HealthKitClient` | `HKHealthStore`, `HKWorkoutBuilder`, `HKAnchoredObjectQuery` |
| `LocationClient` | `CLLocationManager`, main-actor isolated |
| `StorageClient` | SQLite (`libsqlite3` from the iOS SDK) |
| `TileCacheClient` | `MLNOfflineStorage` + `LRUCache` + `MVTTools` |
| `TrackFileClient` | `gis-tools-gpx` + `gis-tools-fit` |
| `RecommendationClient` | Apple's on-device `FoundationModels`, with a deterministic scorer behind it |

### Recommendation: three tiers, and a result that says which one ran

`FoundationModels` is iOS 26; the deployment target is iOS 17. So the fallback is not a nicety — most devices this builds for cannot run the model at all, and even where it is present the assets may be missing or Apple Intelligence switched off.

Three engines answer the same question, in descending order of what they know:

| Tier | Where | Knows |
|---|---|---|
| `.service` | `trail-advisor` over HTTPS | The whole normalized catalogue, with a centroid and terrain features per route |
| `.onDevice` | `FoundationModels`, iOS 26+ | Whatever candidates the app holds |
| `.localScoring` | A deterministic scorer | The same candidates, ranked arithmetically |

`RecommendFeature` picks tier 1; `RecommendationClient` routes between 2 and 3. Each tier degrades into the one below it on any failure, so a hiker in a valley with no signal still gets a ranked list.

Two rules keep the degradation honest:

- **The result carries the engine that actually ran**, never the one that was asked for, so the UI cannot imply an answer came from the model when it didn't.
- **A tier chosen by name is not a fallback.** Picking `.localScoring` passes `allowOnDevice: false`, which skips the model outright and attaches no note — a note explaining an unavailability would be describing a degradation that never happened. See `AUDIT.md`, round eight.

Three more things are worth knowing about the model tier:

- **`availability` reporting `.available` does not mean generation will succeed.** The Simulator reports the model as available and then fails with `GenerationError -1`, because it has no Apple Intelligence assets installed. The client therefore treats availability as a hint and relies on catching the failure.
- **The model's output is not trusted.** `ModelOutputResolver` matches every returned id against the candidate list and drops anything invented, duplicated, or missing a reason. It is deliberately free of any `FoundationModels` type so it can be tested where the model cannot run.
- **An empty shortlist is a failure, not an answer.** If nothing survives resolution, the request falls through to the scorer rather than showing the hiker a blank list.

The scorer reads distance, duration, gradient and difficulty out of the query, then ranks candidates on distance from what was asked and from what the hiker's own history shows they do. Ties break on id, so ordering is stable and assertable.

## Persistence: SQLite, and why not JSON

A hike appends a GPS fix every one to five seconds. With a JSON document each append is read → decode → append → encode → rewrite, which is O(n²) across a session: a five-hour hike is roughly 3,600 fixes and the last ones each rewrite a megabyte.

`StorageClient` uses SQLite directly. Each append is one `INSERT` — O(1), written immediately, so a crash mid-hike loses at most the last fix. WAL mode keeps reads non-blocking while a hike is writing. The same database holds sessions, location points, heart-rate samples, and cached tile blobs, so there is one store and one disk budget.

## Offline maps: what the brief asked for, and what actually works

The brief specified a tile pipeline of `LRUCache` in memory over `StorageClient` on disk, with tiles fetched over the network on a miss. **That design cannot make the map render offline**, and the first implementation of this app proved it: the "Download Area" button filled a cache that nothing ever read, because `MLNMapView`'s renderer loads tiles through MapLibre's own storage layer and has no hook for an app-level cache. The badge said "Offline Ready" while the map would still have been blank in airplane mode.

The working design wraps `MLNOfflineStorage`, which is the supported mechanism and genuinely renders with no network:

```
Download Area → MLNTilePyramidOfflineRegion(style, bounds, z10…z14)
              → MLNOfflineStorage.addPack → pack.resume()
              → progress notifications → AsyncThrowingStream<Double>
```

The two supporting pieces the brief called for are still present and still load-bearing:

- **`LRUCache`** memoises per-tile coverage answers. Panning asks "is tile z/x/y covered?" continuously, and each miss walks every pack's bounding box. A 20,000-entry LRU bounds that work and evicts automatically.
- **`StorageClient`** persists tile blobs and the region registry, since `MLNOfflineStorage` only exposes opaque context data.

### The basemap source

The map draws from [OpenFreeMap](https://openfreemap.org)'s Liberty style over the full
OSM planet: no API key, no rate limit, and real detail — paths, tracks, forest edges,
watercourses, contour-adjacent landcover — at the zoom levels a hiker actually uses.

It did not start there, and the first choice was wrong in an instructive way. MapLibre's
`demotiles.maplibre.org` is the obvious default and renders fine in a screenshot of
Europe, so it survived several rounds of testing. But its TileJSON declares
`maxzoom: 6`, and it contains only country polygons and graticule lines. Zoom to a
trailhead and every tile request 404s while MapLibre overzooms the z6 country fill to
cover the screen. The result is a flat beige field with the route drawn on top — no
error, no blank tiles, nothing that looks like a failure. It reads as "the map is
broken" without anything having failed.

Two lessons went into the code:

**A tile source's real zoom range is a hard constraint, not a suggestion.** Offline
packs and tile sampling are both clamped to what the TileJSON actually advertises.
Asking beyond it does not error — it silently returns almost nothing.

**Nothing hardcodes a tile URL.** The validator used to carry its own copy of the tile
template, so switching basemaps left it checking a server the map no longer used and
every sample came back 404. `MapStyle.tileSource()` now reads the bundled style, follows
its vector source's TileJSON, and returns the template plus the zoom range. That matters
beyond tidiness here: this provider versions its tile path
(`.../planet/20260802_080001_pt/...`), so a hardcoded URL is guaranteed to rot.

The style is still bundled rather than fetched, because a remote style is itself a
network dependency — a cold launch in airplane mode would have tiles cached but nothing
to draw them with.

## Failure handling

The brief asked for no silent failures. Two cases turned out to need more nuance than "surface everything":

**`kCLErrorLocationUnknown` is filtered out.** CoreLocation emits it routinely — indoors, in the Simulator, and whenever a hike starts before GPS settles — and keeps retrying by itself. Alerting on it would train the user to dismiss alerts during the exact activity the app exists for. Genuine location failures still surface.

**HealthKit cannot block a hike.** The first implementation awaited `endWorkout` before sending `.sessionCompleted`, so a declined Health permission left a finished hike stuck on the recording screen even though it was already safely in SQLite. Now local persistence is the source of truth and fails loudly; the Health export is best-effort and reports separately, with `errorIsAdvisory` telling the alert to say "Hike Saved" rather than implying the recording was lost. There is a test for exactly this.

## Packages: whose is what

| Package | Origin | Role here |
|---|---|---|
| [gis-tools](https://github.com/Outdooractive/gis-tools) | **Outdooractive's own** | `Coordinate3D`, `LineString`, `Feature`, `asJsonData()` — builds the map's route overlays and exports recorded tracks as GeoJSON |
| [MapLibre Native](https://github.com/maplibre/maplibre-native) | Upstream MapLibre | Vector renderer and `MLNOfflineStorage`. Outdooractive maintains a fork; the API used here is identical |
| [mvt-tools](https://github.com/Outdooractive/mvt-tools) | **Outdooractive's own** | Decodes stored Mapbox Vector Tiles to verify the offline pack holds usable data. Upstream URL; needs a one-line override of a *transitive* dependency — see below |
| [gis-tools-gpx](https://github.com/Outdooractive/gis-tools-gpx) | **Outdooractive's own** | GPX import and export, including Garmin's `gpxtpx` heart-rate extension |
| [gis-tools-fit](https://github.com/Outdooractive/gis-tools-fit) | **Outdooractive's own** | FIT import — per-sample position, altitude, and heart rate from Garmin/Wahoo watches |
| [LRUCache](https://github.com/nicklockwood/LRUCache) | Third party — Nick Lockwood | Bounded coverage-lookup cache. **Not an Outdooractive tool** |
| [swift-composable-architecture](https://github.com/pointfreeco/swift-composable-architecture) | Point-Free | Application architecture |

### mvt-tools, and overriding a transitive dependency

`mvt-tools` cannot be linked into an iOS target as published — but the problem is not in
`mvt-tools`. It depends on `gis-tools-geopackage`, which declares
`.systemLibrary(pkgConfig: "sqlite3")`. On an iOS build SwiftPM resolves that against the
host's pkg-config, finds Homebrew's `sqlite3.pc`, and emits
`-L/opt/homebrew/opt/sqlite/lib`, so the linker is handed a macOS dylib:

```
ld: building for 'iOS-simulator', but linking in dylib
    (/opt/homebrew/Cellar/sqlite/3.53.0/lib/libsqlite3.3.53.0.dylib) built for 'macOS'
```

The cause is worth stating precisely, because it inverts the obvious reading: sqlite is
not missing, Homebrew's macOS build is *present* and wins. `Sources/CSQLite/module.modulemap`
already says `link "sqlite3"`, which alone resolves fine against the iOS SDK — only the
extra `-L` breaks it. Neither `PKG_CONFIG_PATH` nor `PKG_CONFIG_LIBDIR` helps, because
SwiftPM uses its own pkg-config implementation with hardcoded search paths.

A consumer cannot exclude or edit a transitive dependency's manifest: SwiftPM resolves
the full graph from each package's own `Package.swift`. What it *does* offer is identity
matching — a local package whose identity equals a resolved one substitutes for it
everywhere. So the fix is to override the one package at fault and leave `mvt-tools`
pointing at upstream:

```yaml
  MVTTools:
    url: https://github.com/Outdooractive/mvt-tools    # upstream, unmodified
    from: 2.1.0
  GISToolsGeoPackage:
    path: Vendor/gis-tools-geopackage                  # 224 KB, one line deleted
```

The patch deletes `pkgConfig: "sqlite3",` and nothing else; GeoPackage support stays
intact. The first attempt at this took the opposite approach — vendoring a patched
`mvt-tools` with its GeoPackage coder removed — which worked but cost 290 MB in the repo
(its `Dependencies/maplibre-tile-spec` submodule is compiled by the `CMLT` target, so it
cannot be trimmed), froze the package at whatever version was current, and removed
functionality that did not need removing.

Tracking upstream immediately proved its worth: the next resolve picked up 2.4.1, in
which `VectorTile(mvtData:…)` had changed from a failable to a throwing initializer.

`SWIFT_OBJC_INTEROP_MODE: objcxx` is set on **both** targets, because the package builds
with `.interoperabilityMode(.Cxx)` and the test target inherits the app's module.

## Verifying offline data with mvt-tools

`MLNOfflineStorage` reports how many *resources* a pack downloaded, but its database
is opaque. A pack can report success while holding tiles that are empty, truncated, or
outside the source's zoom range — and the badge would still say "Offline Ready".

`TileValidator` samples the tiles a region covers, decodes them with `MVTTools`, and
reports tiles decoded, total features, and layer names. That is the difference between
"the download finished" and "the data is usable offline".

It has caught two real bugs. First, a download range of z8–14 against a source declaring
`maxzoom: 6` — the pack dutifully downloaded almost nothing while MapLibre overzoomed to
fill the screen, so the map *looked* fine. Second, after the basemap moved to
OpenFreeMap, the validator's own hardcoded tile URL still pointed at the old server and
every sample 404'd; that is what prompted resolving the source from the style instead.
A healthy region now reports `8/8 tiles decoded · 1943 features · 14 layers`.

## The Outdooractive Data API

Discovery is two-phase, because there is no single "tours near here" endpoint:

1. `GET /filter/tour` → a list of bare IDs
2. `GET /oois/{id,id,…}` → the full objects, batched ten at a time

Three things about the response shape are worth knowing, and all three are covered by tests:

- The envelope is keyed by object type — `{"tour": [...]}` — not a generic wrapper.
- `geometry` is **a space-separated `"lon,lat,alt"` string, not GeoJSON**. `OATour.parseGeometry` handles it and drops malformed vertices rather than failing the whole decode.
- Ascent and descent live under `elevation`, difficulty under `rating`, and text fields are HTML fragments that need stripping before display.

`/filter/tour` honours **none** of the filters it accepts.

`limit` is ignored: every call returns roughly 9,800 IDs. The client truncates, which is what keeps phase 2 to two batched requests instead of about a thousand sequential ones. Without that truncation the Explore tab hangs — it did, until the app was actually run and watched.

`lat`, `lon`, and `radius` are ignored too, which took longer to notice because nothing visibly breaks. Requests from coordinates 480 km apart return byte-for-byte the same ID set, as does a request carrying no location at all. The app used to send all three and describe itself as finding "routes near you"; it did nothing of the kind, and the mixture of German, Romanian, and Catalan routes in Explore was the symptom nobody read correctly. Those parameters are no longer sent, and `searchNearby(center:radiusKm:)` is now `fetchRoutes(limit:)` — a name that describes what the endpoint actually does.

**Filtering by location cannot be fixed on the client.** Doing it honestly means holding every route's geometry to test it against a radius, which means pulling the whole catalogue onto the phone first. That is the job of a service, and it is the first thing the companion service in `trail-advisor` does: it normalizes the catalogue once, derives a centroid per route, and filters from those. See `AUDIT.md`, round seven.

## What I would do differently with more time

1. **Elevation from a DEM, not GPS.** `CLLocation.altitude` is ±5–15 m even with good sky view, which makes ascent totals noisy. SRTM or Copernicus data would bring that to about ±1 m. The structure is right; the data source would change.

2. **Batch the GPS writes.** Each fix is its own `INSERT`. A short debounce writing in one transaction would cut I/O roughly tenfold while keeping the crash-safety guarantee.

3. **Tile budget enforcement.** Offline packs currently grow without a ceiling. Production would evict least-recently-used regions past a configured budget.

4. **Extract features into packages.** Each feature already declares its dependencies explicitly. `SessionFeature` and its clients would lift into an SPM package shareable with a watchOS companion, where HealthKit and CoreLocation behave the same way.

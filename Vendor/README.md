# Vendor/gis-tools-geopackage

A local copy of [Outdooractive/gis-tools-geopackage](https://github.com/Outdooractive/gis-tools-geopackage)
with one line removed, so that `mvt-tools` can be used from its upstream URL on iOS.

Do not delete this directory — the project does not build without it.

## Why it exists

`mvt-tools` cannot be linked into an iOS target as published. It depends on
`gis-tools-geopackage`, which declares:

```swift
.systemLibrary(
    name: "CSQLite",
    pkgConfig: "sqlite3",
    providers: [.apt(["libsqlite3-dev"]), .brew(["sqlite3"])])
```

On an iOS build, SwiftPM resolves `pkgConfig: "sqlite3"` against the host's pkg-config,
finds Homebrew's `sqlite3.pc`, and emits `-L/opt/homebrew/opt/sqlite/lib`. The linker
then refuses:

```
ld: building for 'iOS-simulator', but linking in dylib
    (/opt/homebrew/Cellar/sqlite/3.53.0/lib/libsqlite3.3.53.0.dylib) built for 'macOS'
```

Note which way round the cause runs: the problem is not that sqlite is *missing*, it is
that Homebrew's macOS build is *present* and wins. Uninstalling it is not a fix either —
the project would then only build on machines that happen to lack it.

`Sources/CSQLite/module.modulemap` already contains `link "sqlite3"`, which on its own
resolves correctly against the iOS SDK's `libsqlite3.tbd`. Only the extra `-L` from
pkg-config breaks the build.

## The patch

Exactly one line is deleted from `Package.swift`:

```diff
         .systemLibrary(
             name: "CSQLite",
-            pkgConfig: "sqlite3",
             providers: [
                 .apt(["libsqlite3-dev"]),
                 .brew(["sqlite3"]),
             ]),
```

`Tests/` and its `testTarget` declaration are also dropped, purely to keep the copy
small (224 KB instead of 10 MB). Nothing in `Sources/` is modified, so GeoPackage
support is fully intact.

## How it takes effect

SwiftPM matches packages by *identity*, and a local package's identity comes from its
directory name. A local package at `Vendor/gis-tools-geopackage` therefore has the same
identity as the one `mvt-tools` pulls in, and substitutes for it across the whole
dependency graph:

```yaml
  MVTTools:
    url: https://github.com/Outdooractive/mvt-tools    # upstream, unmodified
    from: 2.1.0
  GISToolsGeoPackage:
    path: Vendor/gis-tools-geopackage                  # override for the transitive dep
```

This is why `mvt-tools` itself needs no fork and tracks upstream releases normally —
it resolved to 2.4.1 on the last update, which changed
`VectorTile(mvtData:…)` from a failable to a throwing initializer.

Importing `MVTTools` also requires `SWIFT_OBJC_INTEROP_MODE: objcxx` on **both** the app
and test targets, because the package builds with `.interoperabilityMode(.Cxx)`. Without
it on the test target, `@testable import TrailHealth` fails with *"module was built with
C++ interoperability enabled"*.

## Approaches that do not work

- **Declaring `mvt-tools` alone and hoping to exclude the GeoPackage dependency.** SwiftPM
  resolves the full graph from each package's own manifest; a consumer cannot exclude,
  override, or edit a transitive dependency's declarations.
- **`PKG_CONFIG_PATH` / `PKG_CONFIG_LIBDIR`.** SwiftPM uses its own pkg-config
  implementation with hardcoded search paths that include Homebrew's prefix.
- **Reordering `OTHER_LDFLAGS`.** The `-L` injected by SwiftPM is searched first.

## Worth raising upstream

The proper fix belongs in `gis-tools-geopackage`: make `pkgConfig` conditional so Apple
platforms fall through to the SDK's own libsqlite3, which the module map already links.
That is a small, well-scoped issue or PR, and it would remove the need for this directory
entirely.

`gis-tools` itself already shows the pattern for optional functionality — it uses SwiftPM
traits — so putting the GeoPackage coder behind a trait in `mvt-tools` would be an
equally reasonable proposal.

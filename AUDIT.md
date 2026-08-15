# 稽核報告 — TrailHealth vs. 原始需求

**日期:** 2026-08-05
**方法:** 實際建置 (`xcodebuild`)、在 iPhone 16 Pro Simulator 上啟動、執行測試套件、逐項比對 CLAUDE.md

**現況:** BUILD SUCCEEDED · App 啟動無 crash · 16/16 測試通過

---

## A. 已修正 — 編譯期錯誤

初版程式碼**從未編譯過**。以下全是我寫錯的:

| # | 檔案 | 問題 |
|---|---|---|
| 1 | `project.yml` | MapLibre 用 monorepo URL,tag 是 `ios-v6.28.0`,SPM 無法解析 `6.5.0` → 改用 `maplibre-gl-native-distribution` |
| 2 | `project.yml` | LRUCache 用了不存在的 `upToNextMinor:` 語法 |
| 3 | `ElevationChartFeature.swift` | 缺 `import Foundation`,`UUID` 不在 scope |
| 4 | `SessionView.swift` | `.background(.secondarySystemBackground)` — `ShapeStyle` 無此成員 |
| 5 | `SessionView.swift` | `if !store.currentSession?.heartRateSamples.isEmpty == false` — 邏輯根本無意義 |
| 6 | `TrailHealthApp.swift` | 用 iOS 18 的 `Tab(...)` API,違反 iOS 17 目標 → 改 `.tabItem` |
| 7 | `MapLibreViewController.swift` | GISTools API 簽名錯:`LineString(coordinates:)` / `Feature(geometry:)` 實際是 `LineString(_:)` / `Feature(_:)`;`JSONEncoder` 應改用原生 `asJsonData()` |
| 8 | `ElevationChartView.swift` | Chart body 過於複雜,編譯器無法在合理時間內 type-check |
| 9 | `CoreLocation` | `CLLocationCoordinate2D` 無 `Equatable`,三個 `State` 都無法合成 |
| 10 | `LocationClient.swift` | `@MainActor` init 在 nonisolated 同步 context 呼叫 |
| 11 | `StorageClient.swift` | `import CoreLocation` 放在檔案**最底部** |
| 12 | `TileCacheClient.swift` | `actor` 的 isolated methods 從同步 closure 呼叫 |
| 13 | `TrailHealthTests/*` | `State` 的 extension init 跨 module 無效;缺 `import Foundation` |
| 14 | `project.yml` | 測試 target 缺 `GENERATE_INFOPLIST_FILE`、重複連結 TCA |

---

## B. 未修正 — 偏離需求的功能缺陷

### B1. 離線地圖完全沒有實作 ⚠️ 最嚴重

需求原文:「When offline, the map must render fully from cached tiles — no blank map, no silent failure. This directly addresses the #1 user complaint about Outdooractive」

**實際狀況:`TileCacheClient` 與 `MLNMapView` 之間沒有任何連線。**

```
MapLibre  ──→ demotiles.maplibre.org  (它自己的 network stack)
TileCacheClient ──→ 磁碟 + LRU        (沒有任何東西讀取)
```

- `grep` 確認 `MapLibreViewController.swift` 完全沒有引用 `tileCacheClient`
- 「Download Area」按鈕確實會下載 tile 到磁碟,但地圖永遠不會去讀
- `Offline Ready` 徽章顯示的是**假狀態** — 它只反映我自己的 cache,與地圖實際渲染能力無關
- 飛航模式下地圖會是空白的

**正確做法:** `MLNOfflineStorage.shared` + `MLNOfflinePack`(MapLibre 內建的離線 API),或實作自訂 `MLNTileSource`。目前這層 cache 是架構展示品,不是可運作的功能。

### B2. mvt-tools 無法用於 iOS(已從專案移除)

`mvt-tools` 2.x **全部版本**都相依 `gis-tools-geopackage`,後者宣告:

```swift
.systemLibrary(name: "CSQLite", pkgConfig: "sqlite3", providers: [.brew(["sqlite3"])])
```

iOS build 會抓到 Homebrew 的 macOS dylib:

```
ld: building for 'iOS-simulator', but linking in dylib
    (/opt/homebrew/Cellar/sqlite/3.53.0/lib/libsqlite3.3.53.0.dylib) built for 'macOS'
```

它本身還帶一個 `MVTCLI` executable target — 這是**伺服器/CLI 導向的工具**,不是 iOS app 用的。

> **這其實是個很好的面試素材:** 你研究了 Outdooractive 的開源套件,發現 `gis-tools` 是純 Swift 無相依、非常適合 iOS;而 `mvt-tools` 因為 GeoPackage 的 sqlite systemLibrary 無法連結進 iOS app。這展現你真的去讀了他們的 `Package.swift`,而不是只把名字寫進 README。

⚠️ **README.md 與 ARCHITECTURE.md 目前聲稱使用 mvt-tools — 這是不實陳述,面試前必須修正。**

### B3. Outdooractive API 完全錯誤

實測結果:

| 端點 | 狀態 |
|---|---|
| `/oois/?type=tour&lat=…&lon=…` (我寫的) | **404** |
| `/filter/tour?key=…` | 200 → 回傳 id 清單 |
| `/oois/{id1},{id2}?key=…` | 200 → 回傳完整資料 |
| `/category/tree/tour` (需求指定) | 200 |

**而且 Codable model 與真實 schema 完全對不上:**

| 我的 model | 真實 API |
|---|---|
| `{ result: { tours: [...] } }` | `{ "tour": [...] }` |
| `title: { de, en }` | `title: String` |
| `teaser` | `shortText` |
| `geometry.coordinates: [[Double]]` | `geometry: String` — 空白分隔的 `"lon,lat,alt lon,lat,alt …"`,**不是 GeoJSON** |
| `ascent` / `descent` (頂層) | `elevation.ascent` / `elevation.descent` |
| `difficulty` (頂層) | `rating.difficulty` |
| `region` | `regions` |

即使端點修對了,decode 仍會失敗。**Explore 分頁目前 100% 無法運作**(截圖顯示 "Server returned HTTP 404")。

好消息是錯誤處理正確 — 它顯示了明確錯誤訊息,沒有靜默失敗。

### B4. 地圖點選路線是死碼

需求:「tapping a route (dispatches a TCA Action) to see details」

`MapLibreViewController.handleTap(_:)` 有定義,但**從未 `addGestureRecognizer`**。點地圖上的路線不會有任何反應。

### B5. activeCalories 永遠是 0

需求:「Calculate active calories burned using HealthKit's workout builder」

`activeCalories` 只在 preview mock 裡被設為 1450。實際 session 從未計算過,所以 `HealthKitClient.endWorkout` 裡的 `if session.activeCalories > 0` 永遠不成立 — 存進 Health app 的 workout 不含熱量資料。

### B6. GPS 軌跡沒有轉成 GeoJSON

需求:「stored as a polyline, converted to GeoJSON using GISTools for consistency with the API data format」

實際只用 `JSONEncoder` 存 plain `Codable`。GISTools 只用在地圖圖層那一處。

### B7. 沒有使用 Core Data / SQLite

需求指定「Core Data or SQLite for offline-first local persistence」,實際用 JSON 檔。

更嚴重的是 `StorageClient.appendLocationPoint` 每次 GPS 更新都要**讀取→解碼→append→編碼→寫回整個檔案**。一趟 5 小時的健行約 3,600 個點,總 I/O 是 O(n²)。ARCHITECTURE.md 裡我自己也承認了這點,但那份文件把它寫成「production 才需要改」,實際上這在 demo 階段就是效能地雷。

### B8. 沒有使用 @DependencyClient macro

需求明確要求「wrapped as a TCA Dependency (`@DependencyClient`)」。五個 client 全部是手寫 struct + closure。功能等價,但少了 macro 自動產生的 `XCTUnimplemented` 預設值 —— 那正是 TCA 用來抓「測試忘了注入某個 dependency」的機制。

### B9. TileCacheClient 沒有透過 StorageClient

需求:「backed by on-disk persistence via StorageClient」。實際在 `TileCacheClient` 內部自建了一套磁碟層。

---

## C. 符合需求的部分

- TCA 模組結構完整:5 個 feature,`@Reducer` + `@ObservableState`,`Scope` 組合
- MapLibre 以 `UIViewControllerRepresentable` 橋接 UIKit `MLNMapView`(未走 MapKit)
- GISTools 確實用於路線幾何 → GeoJSON → `MLNShapeSource`
- LRUCache 確實用於記憶體 tile 快取,且測試驗證了 cost/count 兩種淘汰
- HealthKit 用 `HKAnchoredObjectQuery` 包成 `AsyncStream`
- CoreLocation 包成 dependency,`@MainActor` 隔離正確
- Swift Charts 雙軸圖表,純由 State 驅動
- 全程 async/await,無 completion handler
- 錯誤處理不靜默(截圖已證實)
- 16 個測試涵蓋 Session 狀態機、Map 快取狀態機、LRU 淘汰、高度/心率插值

---

## D. 本次稽核順帶改善的項目

`SessionFeature` 原本直接呼叫 `UUID()` 與 `Date.now`,導致測試不可能寫出確定性斷言(這也是 5 個測試一開始失敗的原因)。已改為注入:

```swift
@Dependency(\.uuid) var uuid
@Dependency(\.date.now) var now
```

這才符合需求所說的「production-quality... TestStore-based unit tests」。

---

## E. 建議修復順序

| 優先 | 項目 | 理由 |
|---|---|---|
| 1 | 修正 README/ARCHITECTURE 關於 mvt-tools 的不實陳述 | 面試誠信問題 |
| 2 | 修好 API(端點 + Codable + geometry 字串解析) | Explore 分頁目前完全不能用 |
| 3 | 用 `MLNOfflineStorage` 真正實作離線地圖 | 這是整個專案的賣點 |
| 4 | 註冊 tap gesture | 需求明列的互動 |
| 5 | 計算 activeCalories | 需求明列 |
| 6 | 改用 `@DependencyClient` macro | 需求明列 |
| 7 | 改用 SQLite/GRDB + 批次寫入 | 需求指定,且修掉 O(n²) |

---

## F. 我應該檢討的地方

我一次生成了 21 個檔案卻**從未執行過任何一次建置**,直接在 README 裡寫下「A working Xcode project」。實際上它有 14 處編譯錯誤、3 個功能是死碼、旗艦功能完全沒接線。

正確的做法應該是:先建立最小可編譯骨架 → 建置 → 逐個 feature 加入並持續驗證。你在過程中連續遇到的那一長串錯誤,是這個流程缺失造成的,不是環境問題。

---

# 第二輪:全部修復 (2026-08-05)

使用者要求「全修,架構也要遵照 prompt 嚴格執行」。以下是實際完成的狀態。

**最終狀態:** BUILD SUCCEEDED · 49/49 測試通過 · 四個分頁全部在模擬器上實測通過

## B 節問題的處置

| # | 問題 | 結果 |
|---|---|---|
| B1 | 離線地圖沒接上 | **已修** — 改用 `MLNOfflineStorage` + `MLNOfflinePack`,實測下載成功、徽章翻成 Offline Ready |
| B2 | mvt-tools 不實陳述 | **已修** — 移出專案,README/ARCHITECTURE 改為說明它為何無法用於 iOS |
| B3 | API 完全錯誤 | **已修** — 兩階段抓取 + 真實 schema,實測抓到德國真實路線與照片 |
| B4 | 地圖點選是死碼 | **已修** — 註冊 `UITapGestureRecognizer`,用 feature attribute 對應 trail id,22pt 命中區 |
| B5 | activeCalories 永遠 0 | **已修** — HealthKit 能量串流 + 無 Watch 時的 MET 估算(實測顯示 9 kcal) |
| B6 | GPS 未轉 GeoJSON | **已修** — `HikingSession+GeoJSON.swift` 用 GISTools,有 round-trip 測試 |
| B7 | 未用 Core Data/SQLite | **已修** — 改用 SQLite,append 從 O(n²) 變 O(1) |
| B8 | 未用 @DependencyClient | **已修** — 五個 client 全面改用 macro,含 `testValue` |
| B9 | TileCache 未透過 StorageClient | **已修** — tile blob 與 session 共用同一個 SQLite |

## 實機測試才發現的新問題(靜態分析看不出來)

1. **`/filter/tour` 的 `limit` 參數被伺服器忽略** — 回傳 9,839 筆 id,程式因此發出 984 個循序請求,Explore 分頁永久卡在 loading。改為客戶端截斷。

2. **MapLibre 離線下載讓 App 崩潰** — `std::regex_error`,來自 MapLibre Native C++ 核心在列舉 style 的 glyph range 時。Swift 無法捕捉,直接 abort。改用 app 內建、不含 glyphs 與 symbol layer 的 style。

3. **`kCLErrorLocationUnknown` 被當成錯誤彈窗** — 這是 CoreLocation 的暫時性狀態,會自動重試,室內與模擬器都會頻繁觸發。改為過濾掉,只有真正的失敗才顯示。

4. **HealthKit 授權失敗會讓整趟健行卡住** — 原本 `endWorkout` 在 `.sessionCompleted` 之前 await,一旦 Health 權限被拒,已經存進 SQLite 的健行卻停在記錄畫面。改為:本地儲存是唯一真實來源、會大聲失敗;HealthKit 匯出是盡力而為、單獨回報。已加測試鎖住此行為。

這四個問題全都只有在**真的跑起來**才會現形。第一輪的教訓在這裡再次得到印證。

---

# 第三輪:mvt-tools 重新納入 (2026-08-05)

使用者指出「要完全以他們的方式完成」,並質疑我為何沒有先詢問就移除 mvt-tools。這個質疑成立 —— 那是專案前提的決定,不該由我單方面下。

## 我先前結論的錯誤

我說「mvt-tools 無法用於 iOS」,講得太絕對,而且**沒有實測就下結論**。

準確的事實是:
- 問題不是「sqlite 沒安裝」,而是 **Homebrew 的 macOS sqlite 裝了才是問題** —— pkg-config 找到它,吐出 `-L/opt/homebrew/opt/sqlite/lib`
- `module.modulemap` 本身只寫 `link "sqlite3"`,單獨作用會正確解析到 iOS SDK
- GeoPackage 支援只佔 **一個檔案**(`Coders/GeoPackage/VectorTile+GeoPackage.swift`),與 vector tile 解碼無關

移除那一個 coder,MVTTools 就乾淨連結進 iOS。實測 BUILD SUCCEEDED。

## 實測過的無效解法

| 方法 | 結果 |
|---|---|
| `PKG_CONFIG_PATH` / `PKG_CONFIG_LIBDIR` 指向空目錄 | 無效 —— SwiftPM 用自己的 pkg-config 實作,搜尋路徑寫死含 Homebrew |
| 調整 `OTHER_LDFLAGS` 順序 | 無效 —— SwiftPM 注入的 `-L` 先被搜尋 |

## MVTTools 的實際用途:離線圖資驗證器

`MLNOfflineStorage` 只回報「下載了幾個 resource」,它的資料庫是黑盒。pack 可能回報成功卻裝著空的、截斷的、或超出來源 zoom 範圍的 tile —— 而徽章照樣顯示 Offline Ready。

`TileValidator` 用 MVTTools 解碼實際存下的 tile,回報 tile 解碼數、feature 總數、layer 名稱。把「下載完成」變成「資料真的可用」。

**它立刻抓到一個真 bug**:下載範圍原設 z8–14,但 demo tile 來源的 TileJSON 宣告 `maxzoom: 6`。pack 一直在下載幾乎空的東西(2 KB),而 MapLibre 用 z6 overzoom 填滿畫面,所以地圖**看起來**正常。範圍改成符合來源後,快取變 208 KB,驗證器回報 `7/7 tiles decoded · 1168 features · 3 layers`。

## 教訓

這是我第三次因為「沒有實測就下結論」而出錯。前兩次是編譯錯誤和功能死碼,這次是**過早宣告某件事做不到**。

「做不到」和「我沒試出來」是兩回事,而後者需要交給使用者決定要不要繼續試。

---

# 第四輪:加入 gis-tools-gpx 與 gis-tools-fit (2026-08-08)

使用者要求「能加的都加上」。查過 Outdooractive 全部 27 個公開 repo 後,實際加入兩個。

## 加入的

| Repo | 用途 | iOS 相容性 |
|---|---|---|
| `gis-tools-gpx` | GPX 匯出/匯入,含 Garmin `gpxtpx` 心率擴充 | 乾淨,無需修改 |
| `gis-tools-fit` | FIT 匯入(Garmin/Wahoo 手錶原生格式) | 乾淨,無需修改 |

兩者都只依賴 `gis-tools`、宣告 `iOS(.v15)`、沒有 systemLibrary —— 與 `mvt-tools` 的對比正好說明問題出在哪裡。

## 沒加入的,以及理由

- `gis-tools-shapefile` — 技術上可加,但 Shapefile 是桌面 GIS 交換格式。消費級健行 app 沒有真實用途,硬加就會變成「宣稱有用但其實是死碼」,重蹈第一輪覆轍。**一行相依即可加入,等有真實需求再說。**
- `mvt-postgis` / `PostgresConnectionPool` — 伺服器端
- `elevation-profile` — Chicken Scheme 服務,用 GDAL 讀 GMTED2010 DEM
- `Outdooractive/LRUCache` — 對上游 `0 ahead / 9 behind`,是未修改的過期鏡像,用上游才正確

## 實機測試才發現的兩個 bug

1. **`saveSession` 只寫 session 表頭,不寫軌跡點** —— 錄製時每個點是逐筆 `appendLocationPoint` 寫入的,所以這個設計原本沒問題。但匯入的檔案是整批到齊,走 `saveSession` 就把所有點丟光:History 顯示 0.0 km,圖表卻(因為還握著記憶體中的 session)畫出 5 公里。新增交易式的 `importSession`。

2. **`CLLocation.distance(from:)` 不具確定性** —— 相同輸入兩次呼叫回傳值差在小數第四位。這讓任何衍生資料無法精確斷言,也讓一次多餘的重算「改變」了 state。改成 Haversine 純函式:不用為每段配置物件,並有測試證明與 CoreLocation 的誤差在 0.5% 以內。

第二個問題順帶修掉一個效能問題:`sessionsLoaded` 原本每次都重算整份圖表資料,即使選取的健行根本沒變。

---

# 第五輪:底圖來源 (2026-08-08)

使用者回報「地圖畫面都不會出現,只會顯示路線,縮放也沒有任何東西」。

## 診斷

不是程式碼的 bug,是**圖資來源沒有資料**。實測 `demotiles.maplibre.org`:

| Zoom | 結果 |
|---|---|
| z4, z6 | HTTP 200,有資料 |
| z8, z10, z12, z14 | **HTTP 404** |

它的 TileJSON 宣告 `maxzoom: 6`,內容只有 `countries`、`geolines`、`centroids` —— 國界與經緯線。健行用的 z12–14 一片空白,MapLibre 把 z6 的國家色塊過度放大填滿畫面,所以看起來就是「一片米色 + 你的路線」。

**沒有錯誤、沒有空白圖磚、沒有任何看起來像失敗的東西。** 這是最難察覺的一類問題。

## 修正

改用 [OpenFreeMap](https://openfreemap.org) 的 Liberty style —— 完整 OSM planet、免金鑰、無流量限制、z14 有真實資料(步道、林線、溪流、地名)。style 仍然內建在 app 裡以支援離線冷啟動。

同時把離線 pack 的 zoom 範圍從 z0–6 改成 **z10–14**,對應新來源實際服務的範圍。

## 順帶發現的第二個 bug

換了 style 之後,`TileValidator` 裡**寫死的 demotiles URL** 沒跟著改,驗證器還在打舊伺服器 —— 8/8 全部 404。

這正好證明了驗證器的價值(它抓到了),也暴露了架構問題:**不該有任何地方寫死 tile URL**。

新增 `MapStyle.tileSource()`:讀取內建 style → 找到 vector source → 跟隨它的 TileJSON → 取得 tile 模板與 zoom 範圍,快取。這個 provider 的 tile 路徑帶版本號(`.../planet/20260802_080001_pt/...`),寫死必然會爛掉。

## 順帶推翻的一個舊結論

之前記錄「MapLibre 離線下載器列舉 glyph range 會拋 `std::regex_error`,所以 style 不能有 glyphs」。

新的 style **有 glyphs、有 25 個 symbol layer**,離線下載完全正常(15 MB,無 crash)。所以那個 crash 是 demotiles 的 glyph 設定特有的,不是 glyphs 本身的問題。底圖現在有完整地名標籤。

## 最終狀態

`Offline data verified · 8/8 tiles decoded · 1943 features · 14 layers` · 快取 15 MB · 70/70 測試通過

---

# 第六輪:改用 transitive 相依覆寫 (2026-08-12)

使用者問「為什麼不直接用 SPM 匯入他們的 library?」。這個問題推翻了我前一輪的解法。

## 我前一輪的做法及其代價

第三輪我 fork 並 patch 了 `mvt-tools` 本身 —— 移除整個 GeoPackage coder,把 290 MB 的副本放進 `Vendor/`。

它能 build,但代價不小:

- **290 MB 進 repo**(`Dependencies/maplibre-tile-spec` 是 `CMLT` target 要編譯的 C++ submodule,不能刪)
- **版本凍結**在複製當下的 2.3.1
- **砍掉了不需要砍的功能**(GeoPackage 讀寫)
- 需要維護一個 fork

## 更好的做法

我當時漏掉 SwiftPM 的一個特性:**本地套件的 identity 若與已解析的套件相同,會在整個相依圖中取代它。** 本地套件的 identity 來自目錄名。

所以只要覆寫真正出問題的那一個套件,`mvt-tools` 就能保持指向上游:

```yaml
  MVTTools:
    url: https://github.com/Outdooractive/mvt-tools    # 上游,未修改
    from: 2.1.0
  GISToolsGeoPackage:
    path: Vendor/gis-tools-geopackage                  # 224 KB,刪一行
```

patch 就是刪掉 `pkgConfig: "sqlite3",` —— `module.modulemap` 本身的 `link "sqlite3"` 會正確解析到 iOS SDK。`Sources/` 一個字都沒改,GeoPackage 功能完整保留。

## 對比

| | 第三輪 | 第六輪 |
|---|---|---|
| Vendor 大小 | 290 MB | **224 KB** |
| mvt-tools | 本地凍結副本 2.3.1 | **上游 URL,2.4.1** |
| patch 範圍 | 移除整個 coder | 刪一行 |
| GeoPackage 功能 | 被移除 | 保留 |
| 需要 fork | 要 | 不用 |

## 跟上游的價值立刻體現

改用上游 URL 後解析到 **2.4.1**,而 `VectorTile(mvtData:)` 已從 `init?` 改成 `init() throws`。凍結在 2.3.1 的副本永遠不會讓我知道這件事,也拿不到 2.4.x 的修正。

## 教訓

「我找到一個可行解」和「我找到最好的解」是兩回事。第三輪的解法我驗證過、能動、有文件 —— 但我沒有繼續問「有沒有更小的切入點」。

真正的病灶是一個 224 KB 套件裡的一行,我卻去動了它 290 MB 的上游消費者。**修在最靠近病因的地方,而不是最靠近症狀的地方。**

---

# 第七輪:API 從未套用位置篩選 (2026-08-14)

## 怎麼發現的

不是讀 App 的程式碼發現的 —— 是在寫一個吃同一份 API 的服務時,ingest 第一次跑就掛了:

```
ingest failed for harz: sqlite: UNIQUE constraint failed: routes.id
```

兩個區域的路線 id 撞了。Harz 在北緯 51.75,阿爾卑斯在 47.42,相距約 480 公里,不該有任何共同路線。

## 診斷

直接打三次 API 比對:

```
lat=47.42 lon=10.99 radius=30000  → 9,837 筆
lat=51.75 lon=10.62 radius=30000  → 9,837 筆
(完全不帶位置參數)                 → 9,837 筆

前 5 筆完全相同:是
兩份 id 集合完全相同:是
```

**`/filter/tour` 忽略 `lat`、`lon`、`radius`。** 它也忽略 `limit`(這一點第四輪就知道了)。這個端點不管收到什麼篩選條件,都回傳整個測試專案。

## App 因此對使用者說了不實的話

三處:

| 位置 | 原本寫的 | 問題 |
|---|---|---|
| `TrailListView` 空狀態 | 「No routes were found within 30 km of the search area」 | 從來沒有 30 公里這回事 |
| `README.md` | 「Finding real routes near you」 | 沒有 near you |
| `ARCHITECTURE.md` | `GET /filter/tour?lat=&lon=&radius=` | 暗示這些參數有作用 |

而且症狀其實一直在畫面上:Explore 混著德文、羅馬尼亞文(`Wanderung zur Șiria Festung`)、加泰隆尼亞文的路線。抓下來的 1,200 筆資料質心分佈在整個歐洲 —— 最密集的區塊是庇里牛斯山的 Val d'Aran 山谷,阿爾卑斯只有零星幾條。**那個混雜的清單就是證據,只是沒有人把它讀對。**

## 修正

- `searchNearby(center:radiusKm:)` → `fetchRoutes(limit:)`。名字現在描述端點實際做的事。
- 不再送出 `lat`/`lon`/`radius`。送出伺服器會忽略的參數,等於在程式碼裡宣稱有一個不存在的篩選。
- `TrailListFeature.State` / `RecommendFeature.State` 的 `searchCenter` / `searchRadiusKm` 換成 `routeLimit`。兩個 feature 因此不再需要 `import CoreLocation`。
- 空狀態文案改成「The Outdooractive project returned no routes.」
- README 與 ARCHITECTURE 改成準確敘述,並說明為什麼客戶端修不了。

110 個測試仍全數通過。

## 為什麼客戶端修不了

誠實地做位置篩選,需要拿到每條路線的幾何才能算距離 —— 也就是要先把整份目錄(約 9,800 條)拉到手機上。那正是第四輪讓 Explore 卡死的那個 fan-out。

所以這件事只能由服務做:正規化一次、每條路線derive 出質心、之後從質心篩。伴生服務 `trail-advisor` 的第一件工作就是這個,而它做到了 App 做不到、上游也沒提供的事。

## 教訓

前六輪的結論都是「跑起來看,不要只讀程式碼」。這一輪比那更進一步:**App 一直在畫面上顯示證據,執行也沒有錯誤,測試也全過。**

真正戳破它的,是拿同一份 API 去做第二件事 —— 服務需要「區域」這個概念,而 API 給不出來,約束一浮現,謊言就撐不住了。單一用途下能自洽的錯誤假設,換一個用途就會露餡。

---

# 第八輪:引擎選單的第三個選項是死的 (2026-08-15)

## 怎麼發現的

服務部署完成後,在模擬器上逐項點過去驗收。選單切到「This device」,結果列上方寫著:

```
ƒ(x)  Ranked on this device
      On-device model needs iOS 26. Ranked on this device instead.
```

「instead」—— 相對於什麼?使用者要的就是這個。回頭把選單打開確認勾在哪一項,勾的確實是 This device。

## 兩個 bug,同一個根源

`RecommendationClient.recommend(query:profile:trails:)` 收不到使用者的偏好,所以它只能永遠假設對方想要模型。

**其一 —— 對使用者說了不實的話。** 模型不可用時,它一律附上 `availability.explanation`。使用者明明沒有要求模型,卻被告知一次沒發生過的降級。

**其二 —— 選項在真機上根本沒作用。** 同一個假設的另一半是這行:

```swift
if #available(iOS 26.0, *), OnDeviceRecommender.availability() == .available {
```

在 iOS 26 的真機上,選「This device」還是會去跑模型,然後回報 `.onDevice`。選單的第三個選項等於不存在。模擬器是 iOS 18,這條路永遠走不到,所以症狀只剩下那句多餘的說明 —— 真正嚴重的那一半被藏起來了。

## 第三個 bug:候選池被答案吃掉

驗第二輪時發現的。切到 This device 之後,排出來的是**跟服務完全相同的三條路線、完全相同的順序**。

```swift
case let .recommendationResponse(.success(outcome)):
    state.trails = outcome.candidates   // ← 服務只回傳「被選中的」那幾條
```

服務刻意只回傳 picks 的完整資料(回整份 slate 會讓 response 大一個數量級)。那三條寫進 `state.trails` 之後,下一次本機排序的候選池就只剩三條 —— 從三條裡挑三條,不是排序。

畫面上的結果是**兩個引擎看起來得出一致結論**,實際上是後者無從選擇。對一個賣點就是三層降級的 demo 來說,這是最糟的一種壞法:它不會報錯,看起來還很像刻意設計的。

而且它只在「先跑服務、再切本機」這個順序下出現。先切本機是好的。

## 修正

- `recommend` 增加 `allowOnDevice: Bool`。`.localScoring` 傳 `false` —— 不跑模型,也不附說明。它仍然是上面兩層的退路。
- `State.trails`(候選池)與 `State.resultTrails`(結果指涉的路線)拆開。`knownTrails` 合併兩者供渲染查表用 —— 服務的 pick 可能是 App 從來沒持有過的路線。
- `Outcome.pool` 為 optional:只有真正建立過候選池的那一輪會覆寫它,服務回答不會。

補了兩個測試釘住:`allowOnDevice == false` 必須被傳下去,以及服務回答後 `state.trails` 必須原封不動。117 個測試通過。

## 教訓

又是跑起來才發現的,但這一輪的變化是:**證據就寫在畫面上,而且是一句完整的英文句子。**

「Ranked on this device instead」— 這句話裡有一個 instead。讀程式碼時它是合理的字串常數,顯示在使用者剛剛親手選的選項下面時,它才變成一句謊話。**文案的正確性取決於脈絡,而脈絡只有在執行時才存在。**

第二個 bug 更值得記:它的表現是「結果一致」,而一致看起來從來不像 bug。要戳破它,必須先預期兩個引擎**應該**給出不同答案,然後對相同的答案起疑。沒有這個預期,那三條 Val d'Aran 路線會被當成三層架構運作良好的證明。

## 同一輪順帶發現的兩件事

**README 給的測試指令會直接失敗。** 它寫 `-scheme TrailHealthTests`,但專案裡沒有這個 scheme,只有 `TrailHealth`。改對之後仍然失敗:

```
xcodebuild: error: Unable to find a device matching the provided destination specifier:
        { platform:iOS Simulator, OS:latest, name:iPhone 16 Pro }
```

`name=` 不帶 OS 時,xcodebuild 會補上 `OS:latest` —— 而這台機器最新的 runtime 是 iOS 26.5,那底下沒有 iPhone 16 Pro。錯誤訊息看起來像「模擬器不存在」,實際上是「不在最新的那個 iOS 底下」。README 現在改用 iPhone 17 Pro,並說明這個陷阱。

**審閱者的第一個動作就是複製貼上這一行。** 它從第一輪就是錯的,沒被發現是因為我一直用自己組的指令跑測試,從來沒跑過 README 上寫的那一行。

**第四處 near you。** 第七輪清掉了三處不實的位置宣稱,漏了 For You 的空狀態:「Suggestions are matched against the routes near you」。那一輪是用 grep 找的,而空狀態只有在沒有結果時才會顯示 —— 我當時每次都直接送出查詢,畫面上根本沒出現過這行字。


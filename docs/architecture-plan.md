# OpenTrail — Architecture Plan

*Full technical architecture for an open-source, free, privacy-first, offline-first outdoor navigation app.*

---

## 1. Overview & Core Goals

OpenTrail is an open-source, **100% free (zero paywalled features, forever)**, privacy-first, offline-first outdoor navigation app for **Android and iOS**, aimed first at hikers and backpackers, with an extensible design that later serves mountain bikers and cyclists.

Core goals, in priority order:

1. **Free forever.** Every feature is free. No paywalls, no feature tiers. Donations only (see §8).
2. **Privacy-first.** Location data never leaves the device unless the user explicitly publishes something. No analytics, no telemetry, no ad SDKs, no account required.
3. **Offline-first.** Maps, routes, terrain, regulations, weather, and navigation all work with the phone in airplane mode. Network is an enhancement, never a requirement.
4. **Trustworthy outdoors data.** Public-land boundaries and regulations, weather, snow depth, radar, satellite imagery, and sun/ridge-shadow timing — from authoritative public sources.
5. **Sustainable for a solo developer.** A "fat client, paper-thin backend" design keeps infrastructure costs near zero (see §4).

---

## 2. High-Level Architecture: "Fat Client, Paper-Thin Backend"

Nearly all computation happens on the device. The backend is optional, static, and cheap.

### 2.1 Mobile UI — Flutter + MapLibre Native

The user-facing app is **Flutter**, rendering maps with **MapLibre Native** (BSD-2-Clause, $0/MAU, no vendor lock-in). MapLibre consumes our own vector tile packs (§3) and renders the snapped location puck, raw GPS dot with accuracy halo, elevation profiles, and overlay layers (satellite, radar, snow depth, public land).

### 2.2 Thin Native Background Location & Navigation Bridge

Background tracking and turn navigation are the two things Flutter cannot do reliably while the screen is off, so they live in a thin native bridge:

- **iOS — Swift:** `CLLocationManager` (background location updates) + `CoreMotion` (barometer, accelerometer, step detection), with background-mode entitlements for location/processing.
- **Android — Kotlin:** `ForegroundService` with type `location` (a mandatory, visible notification) + `FusedLocationProviderClient` + `SensorManager`, hardened against OEM background-killer behavior (§10).

This bridge is integrated with **Ferrostar** (Stadia Maps, BSD-3-Clause) — a Rust turn-by-turn navigation core with first-party Swift and Kotlin UniFFI bindings. While the Flutter UI sleeps with the screen off, the native layer alone handles: background location tracking, route snapping, off-route detection with hysteresis, and junction/turn voice/vibration alerts. Ferrostar's Rust core (`valhalla`-compatible route consumption, snap-to-route) runs identically on both platforms.

### 2.3 Data flow

```
                    ┌─────────────────────────────────────────────┐
                    │  Hardware                                   │
                    │  GNSS · barometer · accelerometer · gyro ·  │
                    │  magnetometer · step detector               │
                    └──────────────┬──────────────────────────────┘
                                   │ sensor events
                    ┌──────────────▼──────────────────────────────┐
                    │  Swift (iOS) / Kotlin (Android)             │
                    │  Native Location & Navigation Bridge        │
                    │  + Ferrostar (Rust core, UniFFI bindings)   │
                    │  background tracking · snapping ·           │
                    │  off-route detection · turn alerts          │
                    └──────────────┬──────────────────────────────┘
                                   │ position updates
                    ┌──────────────▼──────────────────────────────┐
                    │  Shared Rust Core  (opentrail-core)         │
                    │  sensor fusion · elevation · solar ·        │
                    │  route graphs · crypto · GPX sanitization   │
                    └──────────────┬──────────────────────────────┘
                                   │
                    ┌──────────────▼──────────────────────────────┐
                    │  SQLCipher Vault  (AES-256 local database)  │
                    └──────────────┬──────────────────────────────┘
                                   │ state stream
                    ┌──────────────▼──────────────────────────────┐
                    │  Flutter UI + MapLibre Native               │
                    │  map render · elevation profile · alerts UI │
                    └─────────────────────────────────────────────┘
```

### 2.4 Shared Spatial & Crypto Rust Core — `opentrail-core`

A single Rust workspace crate shared by iOS, Android, and the desktop build pipeline via UniFFI/Moxy-style bindings. It deliberately uses battle-tested open-source crates rather than hand-rolled algorithms:

| Concern | Crate(s) | Notes |
|---|---|---|
| Trail-graph offline routing / snapping | `fast_paths` + `rstar` | Contraction-hierarchy routing over an offline trail graph; R-tree for nearest-edge snapping. Hidden behind a swappable `TrailRouter` trait (§10). |
| Geometry | `geo` | Distance, haversine, buffering, simplification. |
| GPX / GeoJSON I/O | `gpx` | Parsing and writing with strict sanitization (§6). |
| PMTiles reads | `pmtiles` | Zero-copy local tile reads for DEM and vector packs. |
| Solar position | `spa` | NREL SPA algorithm for exact sun azimuth/elevation (§3.6). |
| Future swap target | **Valhalla** (MIT) | If multi-modal car/city-bike routing is ever needed, the `TrailRouter` interface allows swapping to Valhalla without touching the app layer. |

Responsibilities of `opentrail-core`:

- **Offline trail-graph snapping**: user routes and GPS traces snap to the pre-built regional trail graph (§3.3), yielding navigable, turn-instruction-bearing routes.
- **Elevation: Terrarium DEM sampling + barometer/DEM fusion** (§5.1).
- **Sun position + ridge shadows**: NREL SPA solar position plus DEM raymarching along the solar azimuth to compute true local canyon/ridge sunrise and sunset (§3.6).
- **Strict GPX/GeoJSON sanitization + privacy trimming** before anything is imported, stored, or published (§6.4).

---

## 3. Map, Terrain, Public Land & Weather Data Pipeline

### 3.1 Why we build our own offline packs from raw open data

We do **not** scrape volunteer tile servers. `tile.openstreetmap.org` and `opentopomap.org` are community-funded services whose usage policies explicitly forbid bulk/bulk-offline downloads; hammering them for map packs is both rude and policy-violating, and they are not licensed for that use pattern. Instead, OpenTrail builds its own regional packs from **raw open data sources** (OSM planet extracts, USGS 3DEP, Copernicus, PAD-US, BLM SMA, USFS) with its own tooling (§3.3), hosted on our own storage (§4). This gives us correct licenses, controlled quality, reproducible builds, and zero dependence on volunteer goodwill.

### 3.2 Why PMTiles

Map packs are distributed as **PMTiles** — a single-file, cloud-optimized tile archive in which tiles are stored in **Hilbert curve order** with an internal index, so any tile can be read with a single HTTP Range request or directly from a local file with zero copy. Comparison:

| Format | Offline | Static-HTTP range reads | Single file | Server needed |
|---|---|---|---|---|
| Loose tiles (z/x/y files) | Yes | Millions of requests | No | CDN required |
| MBTiles (SQLite) | Yes | No (needs SQLite over HTTP hacks) | Yes | Special server |
| GeoPackage | Yes | No | Yes | No |
| **PMTiles** | **Yes** | **Yes (1 Range request)** | **Yes** | **Any static host / none** |

PMTiles means one binary per region works identically on-device and behind plain static hosting — which is what keeps the backend "paper-thin" (§4).

### 3.3 Monthly batch build pipeline

A CI-driven pipeline rebuilds regional packs monthly (or on-demand for big data refreshes):

1. **Vector base map + hiking catalog:** `Planetiler` renders OSM extracts into vector **PMTiles**, and pre-seeds an OSM-derived **hiking catalog SQLite** (trail paths, names, usage tags, POIs).
2. **Public land:** `Tippecanoe` builds `lands.pmtiles` from **USGS PAD-US**, **BLM SMA**, and **USFS** ownership/management polygons.
3. **Terrain:** **USGS 3DEP** (US) and **Copernicus GLO-30** (global) DEMs are converted to **RGB Terrarium-encoded** `dem.pmtiles`.
4. **Trail graphs:** a **Rust CLI** consumes the OSM catalog and produces regional `.otg` trail-snapping graphs (contraction-hierarchy format for `fast_paths`) for offline routing.
5. **Satellite imagery** packs (§3.5) built from legally cacheable sources.
6. Every artifact is SHA-256 checksummed and published in a signed manifest (§4.2).

### 3.4 Public land regulations

- **Offline tap-to-inspect:** tap any point on the map → `lands.pmtiles` polygon lookup shows agency (BLM / USFS / NPS / state / city), name, and manager.
- **Versioned local JSON regulation ruleset** ships with each pack: camping windows, fire rules, group sizes, dogs, permits — per agency and per unit, versioned and dated.
- **Honesty rule:** static rules are never presented as authoritative. Every rules panel carries a **deep link to official live alerts** — USFS/BLM/NPS live alerts, fire-restriction bulletins, and order closures — with a clear "verify with the agency" call to action and the date the static ruleset was built.

### 3.5 Satellite imagery — legally cacheable sources only

Offline satellite imagery is built **only** from sources whose licenses permit redistribution and offline caching:

- **USGS NAIP** (US, public domain).
- **Sentinel-2 Cloudless** (global, CC BY 4.0, attribution provided in-app).

We explicitly **avoid** Esri World Imagery, Google, and Bing satellite layers: their terms of service prohibit caching/offline use, and building on them would make the offline core illegal. Attribution for every included source is rendered on the map and in an in-app "Data & licenses" screen.

### 3.6 Weather, radar, snow — direct client-to-agency APIs ($0 server relay)

The app talks **directly to public agency APIs** — no relay server, no proxy, $0 infrastructure:

| Data | Source |
|---|---|
| Elevation/terrain verification | **USGS The National Map** |
| Forecasts & alerts (US) | **NWS `api.weather.gov`** |
| Forecasts (global fallback) | **Open-Meteo** |
| Radar overlay | **IEM NEXRAD** XYZ tiles |
| Snow depth overlay | **NOAA NOHRSC SNODAS** |
| Ground-truth snow readings | **USDA SNOTEL** nearest-station readings |

Rules:

- **Pre-trip offline caching** with an explicit **fetch-timestamp warning** on the cached view ("forecast fetched 14 h ago").
- **Privacy:** all agency requests round coordinates to a **5 km grid** before the request leaves the device, so exact user position is never disclosed to any API.

### 3.7 Sun angles & ridge shadows — 100% offline

Sunrise/sunset over mountainous terrain is computed entirely on-device:

1. **NREL SPA** (`spa` crate) computes exact solar azimuth/elevation for the location and time — no network needed.
2. **DEM raymarching** casts a ray from the viewpoint along the solar azimuth across the Terrarium DEM, computing the first terrain intersection: the local ridge-shadow time, i.e., when the sun actually clears (or drops behind) the user's canyon wall — which differs from the flat-earth sunrise printed in calendars by an hour or more.

The UI renders sun position and predicted shadow direction on the map, plus "sun clears the ridge at 09:12" style readouts for campsite planning.

---

## 4. Distribution, Community Mirrors & Cost Economics

### 4.1 Static hosting on Cloudflare R2

Map/terrain/satellite packs are served from **Cloudflare R2**: **$0 egress** (the decisive property — every other CDN charges per GB, which would kill a free app), ~**$1.50/mo** for ~100 GB of US packs, ~**$5–7/mo** for global coverage. Storage is the only meaningful cost.

### 4.2 Community mirrors — signed manifests

Packs are downloadable from a list of independent mirrors:

- **Cloudflare R2** (primary),
- **Internet Archive** items,
- **volunteer mirrors** (any static host can serve a pack).

Integrity is guaranteed by a **`manifest.json` signed with Ed25519**, containing per-file **SHA-256 checksums** and the **mirror URL list**. The client verifies the signature (public key baked into the app), then can download any listed file from any mirror and verify its hash. Result: **tamper-proof failover** — even if the primary host dies or a mirror is malicious, checksum-verified packs remain obtainable, and the whole scheme works with zero always-on servers.

### 4.3 Optional community backend — Cloudflare Workers + D1 + R2

The only dynamic component, and it is optional and disposable:

- **Cloudflare Workers** (API) + **D1** (SQLite) + **R2** (blobs), designed to be **portable to a single Go/SQLite binary** so the backend can always be self-hosted — no lock-in.
- Stores: **public routes**, **timestamped decaying condition tags** (muddy, washed-out, snow, closed — freshness-weighted), **POI notes**, **anchored comparative effort votes** ("Easier than a 1-mile jog", "Similar to a 5K run", "Harder than a half-marathon"…), and **observed duration distributions** (`p25/p50/p75` plus sample count `n`) instead of a single fabricated "estimated time".
- **Zero-PII Passkey/OAuth accounts** — no email, no name, no location stored server-side.
- **Nightly static regional snapshot exports** to R2, so **>95% of reads hit the CDN** and the Workers API only serves writes and small live deltas.
- **v1 scope discipline:** community content is **text, tags, and POI notes only** — **no hi-res photo hosting** — keeping storage and moderation burden near zero.

### 4.4 Transparent cost breakdown

| Item | Cost |
|---|---|
| Apple Developer Program | $99/yr |
| Google Play one-time fee | $25 once |
| Domain | ~$12/yr |
| Infra (0 → ~50k users) | ~$2–7/mo (R2 storage; Workers/D1 in free tiers until real usage) |
| User acquisition cost | $0 (open-source community, not ads) |

Total: roughly **$130–$250/yr** at launch, scaling to ~$100/yr infra even at tens of thousands of users — sustainable for a donation-funded solo project.

---

## 5. Sensor Fusion, Battery & Reliable Offline Navigation

### 5.1 Barometer + DEM fusion

GPS altitude is noisy (±15–30 m) and unusable for elevation profiles. Instead:

- **Barometer** gives ~0.3 m short-term relative precision.
- Pressure drift (weather) is corrected by anchoring the fused altitude to the **drift-free DEM** (`dem.pmtiles`) — the DEM provides the long-term absolute reference, the barometer provides the short-term detail. Result: meter-quality elevation gain/loss over a day hike, offline.

### 5.2 Accelerometer / step detector / IMU

- **Stationary gating:** IMU detects the user stopped → the native bridge **sleeps GNSS** during breaks. This saves battery and kills the "GPS drift clouds" that accumulate fake distance and trigger false off-route alerts while the user is actually standing still.
- **Magnetometer/gyro compass heading when stationary at trail forks** — a real compass needle at a fork instead of a drifting GPS heading.
- **Explicit non-goal:** raw accelerometer **double integration is NOT used** for distance or elevation — consumer IMU error compounds catastrophically within seconds. The accelerometer's role is event detection (steps, stillness, jerk), never position integration.

### 5.3 Backcountry radio silence mode

A dedicated mode that hard-disables **all background network activity** — zero HTTP retries in cellular dead zones — so the device isn't wasting battery (and radio wake cycles) retrying requests it cannot complete. Network resume is manual/foreground-only when the user regains signal.

### 5.4 Navigation reliability

- **Ferrostar** performs continuous route matching (snap moving position to the trail graph) while the screen is off.
- **Off-route detection with hysteresis** — distance-and-time thresholds, not a single jittery threshold — prevents alert flapping under tree canopy.
- The UI renders both the **snapped puck** and the **raw GPS dot with accuracy halo** side by side, so the user always sees the truth and can judge lock quality themselves.

---

## 6. Security & Geolocation Privacy: Threat Model & Controls

### 6.1 Threat model

Adversaries: commercial trackers (via SDKs — none are included), network observers, malicious map-pack mirrors, device thieves/backups, and malicious GPX/GeoJSON files. The design goal: **zero-knowledge, local-first** — no account required, zero analytics/telemetry SDKs, and in local-only mode **zero location bytes ever leave the device**.

### 6.2 At-rest encryption

- Local database is a **SQLCipher vault: AES-256 encryption with HMAC-SHA512** integrity.
- The vault key is wrapped by:
  - **iOS Keychain / Secure Enclave** — `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (never synced to iCloud keychain, never leaves the device),
  - **Android Keystore (StrongBox/TEE when available)** — hardware-backed, non-exportable key.
- **OS cloud backups explicitly disabled:** `android:allowBackup="false"` in the manifest; `NSURLIsExcludedFromBackupKey` on the vault in iOS. Backups containing the encrypted location history must not silently leak to Apple/Google cloud.

### 6.3 Publishing privacy

- **Mandatory Privacy Trim Gate** before any route is published: a **default 200–500 m start/end trim preview** (hiding your home, car, or campsite), with the user visually confirming what is exposed.
- Published GPX/GeoJSON strips **absolute timestamps** (no schedule/routine leakage) and strips **EXIF** from anything attached.
- All network requests to agencies use the **5 km coordinate rounding** of §3.6.

### 6.4 Parsing & input hardening

- **Strict GPX/GeoJSON parsing** in `opentrail-core`: XML entities/XXE blocked; **vertex-count, bbox, and speed sanity caps** (reject absurd or pathological files); no executable metadata.
- **Plain-text note sanitization** for all community content.
- Backend writes are **rate-limited** and **community-flagged** for moderation (§4.3).

---

## 7. Key management

Four different keys are involved in building and shipping OpenTrail. Only the first one exists today.

**1. Map-pack signing key (Ed25519).** What it protects: the authenticity of every distributed map pack. The `manifest.json` shipped with each pack carries an Ed25519 signature; the app refuses packs whose manifest doesn't verify against the public key compiled into `opentrail-core` (`RELEASE_PUBLIC_KEY_HEX`). The **public** half (`opentrail-signing-key.pub`) is committed to the repo and safe to share; the **private** half (`opentrail-signing-key`) lives at `~/.config/opentrail/keys/` (mode 0600, directory 0700) and only you, on the signing machine, ever needs it. Create it with `opentrail-pipeline keygen --out-dir ~/.config/opentrail/keys/`. Rules:

- Keep an **offline backup** of the private key (e.g. an encrypted USB stick in a drawer). If the signing machine dies, the key is unrecoverable from anywhere else.
- **Never commit it, paste it into chat, email, or logs.** Only the `.pub` file belongs in the repo. CI signs nothing.
- **If it is lost:** existing app installs can no longer receive map-pack updates — a new app release with a new key is required. Old packs stay usable; new packs can't be trusted by old builds.
- **To rotate:** generate a new pair with `keygen`, replace `RELEASE_PUBLIC_KEY_HEX` in `core/opentrail-core/src/manifest.rs`, publish the new app release, and only then start signing packs with the new private key. Never sign with a key no shipped app knows about.

**2. Per-device vault key.** Protects personal location data at rest (SQLCipher AES-256). Generated on the phone, stored in the Android Keystore / iOS Keychain (hardware-backed where available), non-exportable — it never leaves the device and no one, including you, can recover a user's vault. Nothing to manage.

**3. Android app signing key.** Not created yet; needed before the first Play Store release. Losing it means losing the ability to update a published app — the Play listing would have to be abandoned under a new package name. Let Google Play hold it (**Play App Signing**) so the upload key can be reset if lost; also keep your own offline backup.

**4. USB debugging key.** The RSA key your computer uses to install on a phone over ADB. Low stakes: deleting the authorisation on the phone and re-accepting the prompt re-pairs it. Nothing to back up.

**Map-pack release checklist:**

1. Build the packs and the `manifest.json` (`opentrail-pipeline sign-manifest`).
2. Verify with `opentrail-pipeline verify-manifest` against the `.pub` file.
3. Spot-check one pack's SHA-256 from the manifest against a fresh download.
4. Upload packs + manifest to R2 and the mirror; confirm the URLs return 200.
5. Install the pack on a test device and confirm the app accepts it.

---

## 8. App Store-Compliant Donation / Support Model

**Zero paywalled features forever** — this is a founding commitment, not a launch promise.

A `SupportProvider` abstraction defines how donations are accepted per distribution channel:

- **App Store / Google Play:** **Cosmetic Supporter IAP** — custom app icons, alternative compass styles, and a small supporter badge — with an explicit, App-Review-visible note that **all features are free forever** and purchases are purely cosmetic support. Compliant with both stores' rules for digital "tip jar" content and the **15% Small Business Program** fee.
- **Zero-fee channels (F-Droid, direct Android APK, GitHub, web):** direct links to **Buy Me a Coffee / GitHub Sponsors / Liberapay** — no platform fee, 100% to the developer.

The same `SupportProvider` interface keeps the app binary identical across channels; only the provider implementation differs per store.

---

## 9. Proposed Repository Layout

```
opentrail/
├── OpenTrail.md                 # Main design document (symlinked from the vault)
├── docs/                        # Architecture plan, decision records, licenses notes
├── app/
│   ├── flutter/                 # Flutter UI + MapLibre integration
│   ├── ios/                     # Swift native bridge (CLLocationManager + CoreMotion, Ferrostar)
│   └── android/                 # Kotlin native bridge (ForegroundService + Fused + SensorManager)
├── core/
│   └── opentrail-core/          # Shared Rust crate: routing, fusion, solar, crypto, GPX
├── pipeline/
│   ├── planetiler/              # OSM vector PMTiles + hiking catalog build configs
│   ├── tippecanoe/              # lands.pmtiles (PAD-US, BLM SMA, USFS) build configs
│   ├── dem/                     # 3DEP / Copernicus → Terrarium dem.pmtiles
│   └── cli/                     # Rust CLI: .otg trail graphs, manifest signing, publishing
├── backend/
│   ├── worker/                  # Cloudflare Workers API (routes, tags, votes, accounts)
│   ├── d1/                      # D1/SQLite schema + migrations
│   └── snapshots/               # Nightly regional static export job
└── infra/                       # CI, mirror tooling, Ed25519 signing keys workflow
```

---

## 10. Alternatives & Tradeoffs

| Decision | Chosen | Rejected / deferred | Why |
|---|---|---|---|
| App framework | Flutter + Rust core | React Native (weaker Rust interop, larger JS surface); pure native (doubles UI work for a solo dev) | Flutter gives one UI for two platforms; Rust core gives one algorithm layer for three targets (iOS, Android, pipeline). |
| Routing | `fast_paths` + `rstar` trail graph | Valhalla (MIT) now | Trail-only routing is a small graph; contraction hierarchies in-process beat a Valhalla service dependency. The `TrailRouter` interface is deliberately swappable to **Valhalla if multi-modal car/city-bike routing** is ever needed. |
| Tiles | PMTiles + static hosting | Self-hosted tile-server fleet (always-on cost/ops); Mapbox (proprietary, per-MAU cost, lock-in — violates free/cost goals) | PMTiles on R2 = $0 egress, no servers, tamper-proof via mirrors. |
| Community backend | Cloudflare Workers + D1 + R2 | PocketBase (requires an always-on VM); Nostr/IPFS (exotic UX, moderation gaps) | Workers/D1 is free-tier friendly, portable to a Go/SQLite binary, and nightly snapshot exports make reads CDN-served regardless. |

---

## 11. Risks & Failure Modes

- **Security/privacy leaks** — the highest-severity class. Controls: no telemetry SDKs ever (even "helpful" ones like crash reporters with location), SQLCipher + hardware key wrapping, backups disabled, privacy trim gate mandatory, 5 km API rounding, mitmproxy + sandbox audits (§13).
- **Satellite imagery TOS traps** — the tempting sources (Esri/Google/Bing) forbid offline caching. Hard rule: NAIP and Sentinel-2 Cloudless only (§3.5); licenses reviewed per pack release.
- **Static public-land regulation staleness** — cached rules can be outdated exactly when fire restrictions change. Controls: ruleset versioning + build dates shown, prominent **deep links to official live agency bulletins**, and a general outdoor-safety disclaimer: OpenTrail is an aid, not an authority; verify closures and restrictions with the land agency before you go.
- **OEM background killers** — aggressive Android vendors kill foreground services. Controls: type-`location` foreground service with a persistent notification, battery-optimization exemption onboarding flow, work-manager resumption, and documented per-OEM guidance.
- **Partial/corrupt downloads** — interrupted pack downloads are common on trail-adjacent networks. Controls: **atomic staging** (download to temp, rename on completion), **SHA-256 verification** against the signed manifest, and a user-facing **"Verify Offline Readiness"** check that validates every pack the user plans to depend on before they leave town.

---

## 12. Phased Implementation Order

- **Phase 0 — Foundations:** repo, license, CI; `opentrail-core` skeleton with `TrailRouter` trait; Flutter app shell with MapLibre rendering a single test PMTiles pack; pipeline runs one small region end-to-end.
- **Phase 1 — Offline core:** full monthly pipeline (vector, lands, DEM, satellite); regional `.otg` trail graphs; SQLCipher vault; offline map + trail catalog + tap-to-inspect public land.
- **Phase 2 — Navigation:** native bridges (Swift + Kotlin) with Ferrostar; background tracking, snapping, off-route hysteresis, turn alerts; baro/DEM fusion; stationary gating; backcountry radio silence mode.
- **Phase 3 — Outdoors data:** agency API integrations (weather, radar, snow, SNOTEL) with offline caching + timestamp warnings; SPA + DEM ridge-shadow sun engine; GPX import/export with sanitization; privacy trim gate.
- **Phase 4 — Community & distribution:** R2 + signed manifest + mirrors; F-Droid/direct-APK channels; cosmetic supporter IAP; Workers/D1 backend for public routes, condition tags, effort votes, duration distributions; nightly snapshot exports.
- **Phase 5 — Hardening & scale:** full test-plan execution (§13); per-OEM battery hardening; multi-region pack growth; mountain-bike/cyclist profile groundwork (the Valhalla `TrailRouter` evaluation point).

---

## 13. Comprehensive Test Plan

- **Rust spatial/crypto unit tests:** every `opentrail-core` module (snapping, fusion, SPA, GPX sanitize) has exhaustive unit tests, plus **fuzz tests with `cargo-fuzz`** on all parsers (GPX, GeoJSON, PMTiles reads) targeting panics/OOMs/XXE.
- **Deterministic noisy-GPS replay harness:** recorded real-world GPS logs replayed with injected noise, canopy dropout, and drift through the native bridge + Ferrostar; assertions on snap accuracy, off-route alert timing, and hysteresis stability are fully reproducible in CI.
- **Physical battery & reliability tests:** 6-hour airplane-mode hikes on real devices measuring battery drain and elevation accuracy; **force-kill / reboot / WAL recovery** tests on the SQLCipher vault verifying zero data loss and consistent state.
- **Offline failover & corruption tests:** mid-download kill → atomic staging recovery; bit-flipped pack → SHA-256 rejection; mirror failover when the primary host is unreachable.
- **Privacy audits:** **mitmproxy** captures of every network session (expecting only 5 km-rounded agency requests and mirror downloads, zero telemetry); periodic **sandbox forensic audits** of the app container for any unexpected location bytes leaving the process.
- **Infrastructure tests:** CDN cache-hit ratio validation against the >95%-CDN-reads target; backend write rate-limit tests; snapshot-export consistency checks.

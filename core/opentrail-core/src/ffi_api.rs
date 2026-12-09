//! Binding-friendly facade for the Flutter app (flutter_rust_bridge).
//!
//! Every public item here follows the binding rules:
//!
//! * flat structs with public fields, holding only `f64`, `u32`, `i64`,
//!   `bool`, `String`, or flat `Vec`s (`Vec<f64>`, `Vec<u8>`, `Vec` of flat
//!   structs) — no trait objects, no generics, no lifetimes, no `chrono`/`time`
//!   types;
//! * functions take and return only those plain types.
//!
//! Because the core's routing and DEM objects are stateful (contraction
//! hierarchies are prepared lazily), graphs and DEM tiles are loaded once and
//! referenced through a plain `u32` handle afterwards; [`release_resource`]
//! frees the handle. Handles are process-global and must be treated as
//! opaque by the caller.
//!
//! Coordinates in flat vectors are interleaved `[lat, lon, lat, lon, ...]`.

#![forbid(unsafe_code)]

use std::collections::HashMap;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

use crate as core;
use crate::{
    dem::{compute_elevation_profile, TileDem},
    geo_io::{apply_privacy_trim, parse_and_sanitize_gpx},
    manifest::{verify_manifest, verify_sha256, PackManifest, SignedPackManifest},
    router::{Coord, FastPathsRouter, RoutingProfile, TrailGraph, TrailRouter},
};

/// Failures of the facade. Every variant carries a plain message so bindings
/// can surface it directly.
#[derive(Debug, thiserror::Error)]
pub enum FfiError {
    #[error("resource handle {0} not found (released or never loaded)")]
    UnknownHandle(u32),
    #[error("handle {0} is a DEM tile, not a graph")]
    NotAGraph(u32),
    #[error("handle {0} is a graph, not a DEM tile")]
    NotADem(u32),
    #[error("invalid input: {0}")]
    InvalidInput(String),
    #[error("core error: {0}")]
    Core(String),
    #[error("internal lock poisoned")]
    LockPoisoned,
}

/// A loaded resource referenced by handle: a routing graph or a DEM tile.
/// Not `Debug` because `FastPathsRouter` caches contraction hierarchies and
/// does not implement `Debug`. Graphs are shared as `Arc` so the registry
/// lock can be released before an expensive routing call runs.
enum Resource {
    Graph(Arc<FastPathsRouter>),
    Dem(TileDem),
}

static RESOURCES: OnceLock<Mutex<HashMap<u32, Resource>>> = OnceLock::new();
static NEXT_HANDLE: AtomicU32 = AtomicU32::new(1);

fn resources() -> &'static Mutex<HashMap<u32, Resource>> {
    RESOURCES.get_or_init(|| Mutex::new(HashMap::new()))
}

fn alloc_handle(resource: Resource) -> Result<u32, FfiError> {
    let handle = NEXT_HANDLE.fetch_add(1, Ordering::Relaxed);
    let mut map = resources().lock().map_err(|_| FfiError::LockPoisoned)?;
    map.insert(handle, resource);
    Ok(handle)
}

/// Runs `f` against the graph at `handle`.
///
/// The registry lock is released before `f` runs: a graph resource is shared
/// through an `Arc`, so first-route hierarchy preparation (which can take
/// seconds on a large graph) blocks only that graph's own hierarchy mutex,
/// not every other registry operation.
fn with_graph<T>(
    handle: u32,
    f: impl FnOnce(&FastPathsRouter) -> Result<T, FfiError>,
) -> Result<T, FfiError> {
    let router: Arc<FastPathsRouter> = {
        let map = resources().lock().map_err(|_| FfiError::LockPoisoned)?;
        match map.get(&handle) {
            Some(Resource::Graph(g)) => Arc::clone(g),
            Some(Resource::Dem(_)) => return Err(FfiError::NotAGraph(handle)),
            None => return Err(FfiError::UnknownHandle(handle)),
        }
    };
    f(&router)
}

/// Runs `f` against the DEM tile at `handle`. DEM operations are cheap, so
/// the registry lock is held for the duration (this keeps `TileDem` safely
/// contained without cloning grid data).
fn with_dem<T>(
    handle: u32,
    f: impl FnOnce(&TileDem) -> Result<T, FfiError>,
) -> Result<T, FfiError> {
    let map = resources().lock().map_err(|_| FfiError::LockPoisoned)?;
    let dem = match map.get(&handle) {
        Some(Resource::Dem(d)) => d,
        Some(Resource::Graph(_)) => return Err(FfiError::NotADem(handle)),
        None => return Err(FfiError::UnknownHandle(handle)),
    };
    f(dem)
}

/// Information about a successfully loaded `.otg` graph.
#[derive(Debug, Clone, PartialEq)]
pub struct GraphInfo {
    /// Handle to pass to the other graph functions.
    pub handle: u32,
    pub node_count: usize,
    pub edge_count: usize,
    pub min_lat: f64,
    pub min_lon: f64,
    pub max_lat: f64,
    pub max_lon: f64,
}

/// Parses `.otg` bytes into a routing graph and registers it under a fresh
/// handle.
pub fn load_graph_from_otg_bytes(bytes: Vec<u8>) -> Result<GraphInfo, FfiError> {
    let graph = TrailGraph::deserialize_otg(&bytes).map_err(|e| FfiError::Core(e.to_string()))?;
    let info = GraphInfo {
        node_count: graph.node_count(),
        edge_count: graph.edge_count(),
        min_lat: graph.bbox().min_lat,
        min_lon: graph.bbox().min_lon,
        max_lat: graph.bbox().max_lat,
        max_lon: graph.bbox().max_lon,
        handle: 0,
    };
    let handle = alloc_handle(Resource::Graph(Arc::new(FastPathsRouter::new(graph))))?;
    Ok(GraphInfo { handle, ..info })
}

/// Loads a DEM grid (row-major samples, row 0 at `max_lat`) and registers it
/// under a fresh handle.
pub fn load_dem(
    min_lon: f64,
    min_lat: f64,
    max_lon: f64,
    max_lat: f64,
    cols: u32,
    rows: u32,
    data: Vec<f64>,
) -> Result<u32, FfiError> {
    let dem = TileDem::new(
        min_lon,
        min_lat,
        max_lon,
        max_lat,
        cols as usize,
        rows as usize,
        data,
    )
    .map_err(FfiError::InvalidInput)?;
    alloc_handle(Resource::Dem(dem))
}

/// Frees a previously loaded resource. Returns whether the handle existed.
pub fn release_resource(handle: u32) -> bool {
    match resources().lock() {
        Ok(mut map) => map.remove(&handle).is_some(),
        Err(_) => false,
    }
}

/// A snapped position on the trail graph.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct SnapFix {
    pub node: u32,
    pub lat: f64,
    pub lon: f64,
    /// Distance from the query point to the snapped node, meters.
    pub distance_m: f64,
}

/// Snaps a position to the trail graph (connectivity-aware, see
/// `TrailRouter::snap_point`).
pub fn snap_to_trail(
    handle: u32,
    lat: f64,
    lon: f64,
    max_distance_m: f64,
) -> Result<SnapFix, FfiError> {
    let coord = Coord { lat, lon };
    let snapped = with_graph(handle, |router| {
        router
            .snap_point(coord, max_distance_m)
            .map_err(|e| FfiError::Core(e.to_string()))
    })?;
    Ok(SnapFix {
        node: snapped.node,
        lat: snapped.coord.lat,
        lon: snapped.coord.lon,
        distance_m: snapped.distance_m,
    })
}

/// Per-leg metrics of a route (one entry per consecutive node pair).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct RouteLeg {
    pub distance_m: f64,
    pub gain_m: f64,
    pub loss_m: f64,
}

/// A computed route in flat, binding-friendly form.
#[derive(Debug, Clone, PartialEq)]
pub struct RouteResult {
    /// Route coordinates, interleaved `[lat, lon, lat, lon, ...]`.
    pub coords: Vec<f64>,
    /// One entry per consecutive node pair.
    pub legs: Vec<RouteLeg>,
    pub total_distance_m: f64,
    pub total_gain_m: f64,
    pub total_loss_m: f64,
    pub start_node: u32,
    pub end_node: u32,
}

/// Routing profiles as `u8`: `0` = hiking, `1` = backpacking,
/// `2` = trail running.
pub const PROFILE_HIKING: u8 = 0;
pub const PROFILE_BACKPACKING: u8 = 1;
pub const PROFILE_TRAIL_RUNNING: u8 = 2;

fn profile_from_u8(v: u8) -> Result<RoutingProfile, FfiError> {
    match v {
        PROFILE_HIKING => Ok(RoutingProfile::Hiking),
        PROFILE_BACKPACKING => Ok(RoutingProfile::Backpacking),
        PROFILE_TRAIL_RUNNING => Ok(RoutingProfile::TrailRunning),
        _ => Err(FfiError::InvalidInput(format!(
            "unknown routing profile {v}"
        ))),
    }
}

/// Routes between two arbitrary coordinates over the graph at `handle`.
pub fn route_on_trail(
    handle: u32,
    from_lat: f64,
    from_lon: f64,
    to_lat: f64,
    to_lon: f64,
    profile: u8,
) -> Result<RouteResult, FfiError> {
    let profile = profile_from_u8(profile)?;
    let route = with_graph(handle, |router| {
        router
            .route_between(
                Coord {
                    lat: from_lat,
                    lon: from_lon,
                },
                Coord {
                    lat: to_lat,
                    lon: to_lon,
                },
                profile,
            )
            .map_err(|e| FfiError::Core(e.to_string()))
    })?;
    let mut coords = Vec::with_capacity(route.coords.len() * 2);
    for c in &route.coords {
        coords.push(c.lat);
        coords.push(c.lon);
    }
    let legs: Vec<RouteLeg> = route
        .leg_distance_m
        .iter()
        .zip(&route.leg_gain_m)
        .zip(&route.leg_loss_m)
        .map(|((&distance_m, &gain_m), &loss_m)| RouteLeg {
            distance_m,
            gain_m,
            loss_m,
        })
        .collect();
    Ok(RouteResult {
        coords,
        legs,
        total_distance_m: route.distance_m,
        total_gain_m: route.gain_m,
        total_loss_m: route.loss_m,
        start_node: route.from.node,
        end_node: route.to.node,
    })
}

/// Elevation profile summary over a DEM (flat copy of the core struct).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ElevationProfileResult {
    pub total_distance_m: f64,
    pub gain_m: f64,
    pub loss_m: f64,
    pub min_elevation_m: f64,
    pub max_elevation_m: f64,
    /// Steepest uphill grade along the profile (fraction).
    pub max_grade: f64,
    /// 90th percentile of |grade| across segments of at least 5 m.
    pub p90_grade: f64,
}

/// Computes an elevation profile from the DEM at `handle` along
/// `coords_flat` (interleaved `[lat, lon, ...]`), applying `hysteresis_m` as
/// the vertical dead-band for gain/loss.
pub fn elevation_profile_from_dem(
    handle: u32,
    coords_flat: Vec<f64>,
    hysteresis_m: f64,
) -> Result<ElevationProfileResult, FfiError> {
    if !coords_flat.len().is_multiple_of(2) {
        return Err(FfiError::InvalidInput(
            "coords_flat must contain lat/lon pairs".into(),
        ));
    }
    let points: Vec<Coord> = coords_flat
        .chunks(2)
        .map(|c| Coord {
            lat: c[0],
            lon: c[1],
        })
        .collect();
    if points.iter().any(|c| !c.is_valid()) {
        return Err(FfiError::InvalidInput(
            "coords_flat contains an out-of-range or non-finite coordinate".into(),
        ));
    }
    let profile = with_dem(handle, |dem| {
        Ok::<_, FfiError>(compute_elevation_profile(&points, dem, hysteresis_m))
    })?;
    Ok(ElevationProfileResult {
        total_distance_m: profile.total_distance_m,
        gain_m: profile.gain_m,
        loss_m: profile.loss_m,
        min_elevation_m: profile.min_elevation_m,
        max_elevation_m: profile.max_elevation_m,
        max_grade: profile.max_grade,
        p90_grade: profile.p90_grade,
    })
}

/// One sanitized GPX point in flat form; the `has_*` flags stand in for the
/// core's `Option` fields.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct GpxPoint {
    pub lat: f64,
    pub lon: f64,
    pub elevation_m: f64,
    pub has_elevation: bool,
    /// Absolute Unix timestamp; removed by the privacy trim when
    /// `strip_timestamps` is set.
    pub time_unix_s: i64,
    pub has_time: bool,
    /// Seconds elapsed since the first retained point (populated by the
    /// privacy trim).
    pub elapsed_s: f64,
    pub has_elapsed: bool,
}

/// A sanitized, privacy-trimmed GPX document in flat form.
#[derive(Debug, Clone, PartialEq)]
pub struct GpxDocument {
    /// Track name, sanitized (empty when absent).
    pub name: String,
    pub has_name: bool,
    /// Track notes, sanitized (empty when absent).
    pub notes: String,
    pub has_notes: bool,
    pub points: Vec<GpxPoint>,
}

/// Parses, sanitizes, and privacy-trims GPX text in one call. This is the
/// mandatory Privacy Trim Gate (§6.3): absolute timestamps are always
/// stripped in favor of elapsed seconds, and `trim_start_m` / `trim_end_m`
/// meters are cut from the start and end of the track.
///
/// Trims are validated here: they must be finite and at least
/// [`geo_io::MIN_TRIM_M`] meters (privacy default 200–500 m). A NaN or
/// negative trim is an error, and a track shorter than the two trims is an
/// error — no degraded "partial privacy" output is ever produced.
pub fn sanitize_and_privacy_trim_gpx(
    xml: String,
    trim_start_m: f64,
    trim_end_m: f64,
) -> Result<GpxDocument, FfiError> {
    let mut sanitized = parse_and_sanitize_gpx(&xml).map_err(|e| FfiError::Core(e.to_string()))?;
    apply_privacy_trim(&mut sanitized.points, trim_start_m, trim_end_m)
        .map_err(|e| FfiError::InvalidInput(e.to_string()))?;
    let points = sanitized
        .points
        .iter()
        .map(|p| GpxPoint {
            lat: p.coord.lat,
            lon: p.coord.lon,
            elevation_m: p.elevation_m.unwrap_or(0.0),
            has_elevation: p.elevation_m.is_some(),
            time_unix_s: p.time_unix_s.unwrap_or(0),
            has_time: p.time_unix_s.is_some(),
            elapsed_s: p.elapsed_s.unwrap_or(0.0),
            has_elapsed: p.elapsed_s.is_some(),
        })
        .collect();
    Ok(GpxDocument {
        name: sanitized.name.clone().unwrap_or_default(),
        has_name: sanitized.name.is_some(),
        notes: sanitized.notes.clone().unwrap_or_default(),
        has_notes: sanitized.notes.is_some(),
        points,
    })
}

/// Outcome of a verification call: `ok` plus the reason on failure, so the
/// caller gets a single boolean-style API.
#[derive(Debug, Clone, PartialEq)]
pub struct VerifyOutcome {
    pub ok: bool,
    /// Empty when `ok`; otherwise why verification failed.
    pub reason: String,
}

fn failed(reason: impl Into<String>) -> VerifyOutcome {
    VerifyOutcome {
        ok: false,
        reason: reason.into(),
    }
}

/// Verifies an Ed25519-signed pack manifest.
///
/// `manifest_json` is the canonical manifest JSON the pipeline produced;
/// `public_key_hex` is the 32-byte verifying key, `signature_hex` the
/// 64-byte signature. Authenticity of the manifest only — each downloaded
/// pack must still pass [`verify_sha256_digest`].
pub fn verify_signed_manifest(
    manifest_json: String,
    public_key_hex: String,
    signature_hex: String,
) -> Result<VerifyOutcome, FfiError> {
    let manifest: PackManifest = serde_json::from_str(&manifest_json)
        .map_err(|e| FfiError::InvalidInput(format!("manifest JSON: {e}")))?;
    let signed = SignedPackManifest {
        manifest,
        public_key: public_key_hex,
        signature: signature_hex,
    };
    match verify_signed(&signed) {
        Ok(()) => Ok(VerifyOutcome {
            ok: true,
            reason: String::new(),
        }),
        Err(e) => Ok(failed(e.to_string())),
    }
}

fn verify_signed(signed: &SignedPackManifest) -> Result<(), core::manifest::ManifestError> {
    let verifying_key = core::manifest::verifying_key_from_hex(&signed.public_key)?;
    verify_manifest(signed, &verifying_key)
}

/// Verifies downloaded pack bytes against the expected SHA-256 hex digest.
pub fn verify_sha256_digest(
    bytes: Vec<u8>,
    expected_hex: String,
) -> Result<VerifyOutcome, FfiError> {
    match verify_sha256(&bytes, &expected_hex) {
        Ok(()) => Ok(VerifyOutcome {
            ok: true,
            reason: String::new(),
        }),
        Err(e) => Ok(failed(e.to_string())),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::manifest::{generate_signing_key, sign_manifest, PackEntry};
    use crate::router::Surface;

    /// Trail A (E-W):  0 -- 1 -- 2 -- 3 -- 4 with a junction arm 2 -- 5.
    fn sample_otg_bytes() -> Vec<u8> {
        let at = |lon: f64, lat: f64| crate::router::TrailNode {
            id: 0,
            lat,
            lon,
            ele_m: 100.0,
        };
        let lat = 45.0;
        let nodes = vec![
            at(-0.004, lat),
            at(-0.002, lat),
            at(0.0, lat),
            at(0.002, lat),
            at(0.004, lat),
            at(0.0, 45.002),
        ];
        let mk = |from: u32, to: u32| crate::router::TrailEdge {
            from,
            to,
            distance_m: 150.0,
            gain_m: 5.0,
            loss_m: 5.0,
            surface: Surface::Dirt,
            sac_scale: crate::router::SacScale::T1Hiking,
        };
        let edges = vec![mk(0, 1), mk(1, 2), mk(2, 3), mk(3, 4), mk(2, 5)];
        TrailGraph::new(nodes, edges)
            .expect("valid graph")
            .serialize_otg()
    }

    #[test]
    fn load_snap_and_route_round_trip() {
        let info = load_graph_from_otg_bytes(sample_otg_bytes()).expect("load");
        assert_eq!(info.node_count, 6);
        assert_eq!(info.edge_count, 5);
        assert!(info.min_lat <= 45.0 && info.max_lat >= 45.002);

        let snap = snap_to_trail(info.handle, 45.0, 0.0022, 100.0).expect("snap");
        assert_eq!(snap.node, 3);

        let route =
            route_on_trail(info.handle, 45.0, -0.004, 45.002, 0.0, PROFILE_HIKING).expect("route");
        assert_eq!(route.coords.len(), route.legs.len() * 2 + 2);
        assert_eq!(route.start_node, 0);
        assert_eq!(route.end_node, 5);
        let leg_sum: f64 = route.legs.iter().map(|l| l.distance_m).sum();
        assert!((leg_sum - route.total_distance_m).abs() < 1e-6);
        let gain_sum: f64 = route.legs.iter().map(|l| l.gain_m).sum();
        assert!((gain_sum - route.total_gain_m).abs() < 1e-6);
        assert!(route.total_distance_m > 100.0);

        // Out-of-range snap fails through the facade as well.
        assert!(snap_to_trail(info.handle, 45.1, 0.4, 100.0).is_err());
        // Unknown handles fail cleanly.
        assert!(matches!(
            snap_to_trail(u32::MAX, 45.0, 0.0, 100.0),
            Err(FfiError::UnknownHandle(_))
        ));

        assert!(release_resource(info.handle));
        assert!(!release_resource(info.handle));
    }

    #[test]
    fn route_rejects_unknown_profile() {
        let info = load_graph_from_otg_bytes(sample_otg_bytes()).expect("load");
        assert!(matches!(
            route_on_trail(info.handle, 45.0, 0.0, 45.0, 0.002, 9),
            Err(FfiError::InvalidInput(_))
        ));
        release_resource(info.handle);
    }

    #[test]
    fn elevation_profile_from_dem_round_trip() {
        // 2 x 2 grid rising eastward from 0 m to 100 m.
        let handle = load_dem(0.0, 45.0, 0.002, 45.002, 2, 2, vec![0.0, 100.0, 0.0, 100.0])
            .expect("load dem");
        let profile =
            elevation_profile_from_dem(handle, vec![45.0, 0.0, 45.0, 0.002, 45.002, 0.0], 4.0)
                .expect("profile");
        assert!(profile.total_distance_m > 100.0);
        assert!(profile.gain_m + profile.loss_m > 0.0);

        // Odd-length coordinate vector is rejected.
        assert!(matches!(
            elevation_profile_from_dem(handle, vec![45.0], 4.0),
            Err(FfiError::InvalidInput(_))
        ));
        release_resource(handle);
    }

    #[test]
    fn handle_type_mismatch_is_typed() {
        let dem = load_dem(0.0, 45.0, 0.002, 45.002, 2, 2, vec![0.0, 1.0, 0.0, 1.0]).expect("dem");
        assert!(matches!(
            snap_to_trail(dem, 45.0, 0.0, 100.0),
            Err(FfiError::NotAGraph(_))
        ));
        let graph = load_graph_from_otg_bytes(sample_otg_bytes()).expect("graph");
        assert!(matches!(
            elevation_profile_from_dem(graph.handle, vec![45.0, 0.0, 45.0, 0.001], 0.0),
            Err(FfiError::NotADem(_))
        ));
        release_resource(dem);
        release_resource(graph.handle);
    }

    const SAMPLE_GPX: &str = r#"<?xml version="1.0" encoding="UTF-8"?>
<gpx version="1.1" creator="test" xmlns="http://www.topografix.com/GPX/1/1">
  <trk><name>Evening Loop &amp; Run</name>
  <trkseg>
    <trkpt lat="45.0000" lon="0.0000"><ele>100</ele><time>2026-05-01T08:00:00Z</time></trkpt>
    <trkpt lat="45.0000" lon="0.0700"><ele>110</ele><time>2026-05-01T08:01:00Z</time></trkpt>
    <trkpt lat="45.0000" lon="0.1400"><ele>120</ele><time>2026-05-01T08:02:00Z</time></trkpt>
  </trkseg></trk>
</gpx>"#;

    #[test]
    fn sanitize_and_privacy_trim_gpx_end_to_end() {
        let doc =
            sanitize_and_privacy_trim_gpx(SAMPLE_GPX.to_string(), 200.0, 200.0).expect("sanitize");
        assert!(doc.has_name);
        assert!(
            !doc.name.contains('<'),
            "markup must be stripped: {}",
            doc.name
        );
        // Timestamps are stripped unconditionally, in favor of elapsed
        // seconds; the 3-point sample track is ~11 km long, so 200 m trims
        // leave two interpolated cut points plus the middle point.
        assert_eq!(doc.points.len(), 3);
        assert!(!doc.points[0].has_time);
        assert!(doc.points[0].has_elapsed);
        assert_eq!(doc.points[0].elapsed_s, 0.0);
        // Cut points carry interpolated elevation.
        assert!(doc.points[0].has_elevation);
        assert!((doc.points[0].elevation_m - 100.0).abs() < 1.0);
        assert!((doc.points[1].elevation_m - 110.0).abs() < 1e-9);
        assert!(doc.points[2].elapsed_s > doc.points[1].elapsed_s);

        // Sub-minimum, negative, and NaN trims are rejected by the gate.
        assert!(matches!(
            sanitize_and_privacy_trim_gpx(SAMPLE_GPX.to_string(), 0.0, 200.0),
            Err(FfiError::InvalidInput(_))
        ));
        assert!(matches!(
            sanitize_and_privacy_trim_gpx(SAMPLE_GPX.to_string(), -1.0, 200.0),
            Err(FfiError::InvalidInput(_))
        ));
        assert!(matches!(
            sanitize_and_privacy_trim_gpx(SAMPLE_GPX.to_string(), f64::NAN, 200.0),
            Err(FfiError::InvalidInput(_))
        ));

        // Malformed input errors through the facade.
        assert!(sanitize_and_privacy_trim_gpx("<not-gpx/>".to_string(), 200.0, 200.0).is_err());
    }

    fn sample_manifest() -> PackManifest {
        PackManifest {
            format_version: 1,
            region: "dc-test".into(),
            created_at: "2026-05-01T00:00:00Z".into(),
            entries: vec![PackEntry {
                id: "dc-base".into(),
                region: "dc-test".into(),
                kind: "otg".into(),
                filename: "trails.otg".into(),
                sha256: "ab".repeat(32),
                size_bytes: 4096,
                built_at: "2026-05-01T00:00:00Z".into(),
                mirrors: vec!["https://mirror.example".into()],
            }],
            mirrors: vec!["https://mirror.example".into()],
        }
    }

    #[test]
    fn verify_signed_manifest_round_trip_and_tamper() {
        let signing_key = generate_signing_key().expect("key");
        let signed = sign_manifest(sample_manifest(), &signing_key).expect("sign");
        let manifest_json = serde_json::to_string(&signed.manifest).expect("serialize manifest");

        let good = verify_signed_manifest(
            manifest_json.clone(),
            signed.public_key.clone(),
            signed.signature.clone(),
        )
        .expect("no hard error");
        assert!(good.ok, "verification must pass: {}", good.reason);

        // A tampered manifest fails with a reason, not a panic.
        let tampered = manifest_json.replace("dc-test", "dc-evil");
        let bad = verify_signed_manifest(
            tampered,
            signed.public_key.clone(),
            signed.signature.clone(),
        )
        .expect("no hard error");
        assert!(!bad.ok);
        assert!(!bad.reason.is_empty());

        // A garbage key also reports failure cleanly.
        let bad_key =
            verify_signed_manifest(manifest_json, "zz".repeat(32), signed.signature.clone())
                .expect("no hard error");
        assert!(!bad_key.ok);
    }

    #[test]
    fn verify_sha256_digest_outcome() {
        use sha2::{Digest, Sha256};
        let bytes = b"pack bytes".to_vec();
        let digest = hex::encode(Sha256::digest(&bytes));
        let ok = verify_sha256_digest(bytes.clone(), digest).expect("no hard error");
        assert!(ok.ok, "{}", ok.reason);
        let bad = verify_sha256_digest(bytes, "00".repeat(32)).expect("no hard error");
        assert!(!bad.ok);
        assert!(!bad.reason.is_empty());
    }
}

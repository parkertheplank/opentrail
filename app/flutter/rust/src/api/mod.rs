//! Bridge API for the OpenTrail core — the only module the generated
//! flutter_rust_bridge code looks at.
//!
//! Every function here is a thin delegation to `opentrail_core::ffi_api`;
//! all real logic lives in the core. The structs below are flat mirrors of
//! the core's FFI types (same field names), because flutter_rust_bridge
//! turns types it cannot see defined here into opaque handles — which would
//! hide their fields from Dart. Key material is never passed through this
//! module: the release verifying key is compiled into the core, and no
//! test-only seam for it is exposed here.

use opentrail_core::ffi_api as core;

/// The version of the OpenTrail core this library was built from, as
/// reported at startup (nothing sensitive).
pub fn core_version() -> String {
    env!("CARGO_PKG_VERSION").to_string()
}

/// Verifies an Ed25519-signed pack manifest against the release verifying
/// key compiled into the core. See `ffi_api::verify_signed_manifest`.
pub fn verify_signed_manifest(
    manifest_json: String,
    signature_hex: String,
) -> Result<VerifyOutcome, FfiError> {
    core::verify_signed_manifest(manifest_json, signature_hex)
        .map(VerifyOutcome::from)
        .map_err(FfiError::from)
}

/// Parses `.otg` bytes into a routing graph and registers it under a fresh
/// handle. See `ffi_api::load_graph_from_otg_bytes`.
pub fn load_graph_from_otg_bytes(bytes: Vec<u8>) -> Result<GraphInfo, FfiError> {
    core::load_graph_from_otg_bytes(bytes)
        .map(GraphInfo::from)
        .map_err(FfiError::from)
}

/// Snaps a position to the trail graph at `handle`.
/// See `ffi_api::snap_to_trail`.
pub fn snap_to_trail(
    handle: u32,
    lat: f64,
    lon: f64,
    max_distance_m: f64,
) -> Result<SnapFix, FfiError> {
    core::snap_to_trail(handle, lat, lon, max_distance_m)
        .map(SnapFix::from)
        .map_err(FfiError::from)
}

/// Routes between two coordinates over the graph at `handle`.
/// See `ffi_api::route_on_trail`.
pub fn route_on_trail(
    handle: u32,
    from_lat: f64,
    from_lon: f64,
    to_lat: f64,
    to_lon: f64,
    profile: u8,
) -> Result<RouteResult, FfiError> {
    core::route_on_trail(handle, from_lat, from_lon, to_lat, to_lon, profile)
        .map(RouteResult::from)
        .map_err(FfiError::from)
}

/// Frees a previously loaded resource handle.
/// See `ffi_api::release_resource`.
pub fn release_resource(handle: u32) -> bool {
    core::release_resource(handle)
}

/// Switches the developer relaxation that lets *verified* manifests name
/// plain `http` mirrors on private-network hosts (local pack hosting).
/// The app calls this at startup only when it was built with the
/// `OPENTRAIL_DEV_HTTP_MIRRORS` dart-define; the default stays `https`
/// only. Signature and checksum verification are unaffected.
pub fn set_dev_http_mirrors_allowed(allowed: bool) {
    opentrail_core::manifest::set_dev_http_mirrors_allowed(allowed);
}

#[flutter_rust_bridge::frb(init)]
pub fn init_app() {
    flutter_rust_bridge::setup_default_user_utils();
}

/// Outcome of manifest or checksum verification: `ok` plus the reason on
/// failure (mirror of `ffi_api::VerifyOutcome`).
#[derive(Debug, Clone, PartialEq)]
pub struct VerifyOutcome {
    pub ok: bool,
    /// Empty when `ok`; otherwise why verification failed.
    pub reason: String,
}

impl From<core::VerifyOutcome> for VerifyOutcome {
    fn from(v: core::VerifyOutcome) -> Self {
        Self {
            ok: v.ok,
            reason: v.reason,
        }
    }
}

/// Failures of the bridge facade (mirror of `ffi_api::FfiError`). Every
/// variant carries a plain message so Dart can surface it directly.
#[derive(Debug, Clone)]
pub enum FfiError {
    /// Resource handle not found (released or never loaded).
    UnknownHandle(u32),
    /// Handle is a DEM tile, not a graph.
    NotAGraph(u32),
    /// Handle is a graph, not a DEM tile.
    NotADem(u32),
    /// Invalid input.
    InvalidInput(String),
    /// Error from the core itself.
    Core(String),
    /// Too many live resources; release a handle before loading more.
    TooManyResources(u32),
}

impl From<core::FfiError> for FfiError {
    fn from(e: core::FfiError) -> Self {
        match e {
            core::FfiError::UnknownHandle(h) => Self::UnknownHandle(h),
            core::FfiError::NotAGraph(h) => Self::NotAGraph(h),
            core::FfiError::NotADem(h) => Self::NotADem(h),
            core::FfiError::InvalidInput(m) => Self::InvalidInput(m),
            core::FfiError::Core(m) => Self::Core(m),
            core::FfiError::TooManyResources(n) => Self::TooManyResources(n as u32),
        }
    }
}

impl std::fmt::Display for FfiError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::UnknownHandle(h) => {
                write!(
                    f,
                    "resource handle {h} not found (released or never loaded)"
                )
            }
            Self::NotAGraph(h) => write!(f, "handle {h} is a DEM tile, not a graph"),
            Self::NotADem(h) => write!(f, "handle {h} is a graph, not a DEM tile"),
            Self::InvalidInput(m) => write!(f, "invalid input: {m}"),
            Self::Core(m) => write!(f, "core error: {m}"),
            Self::TooManyResources(n) => {
                write!(
                    f,
                    "too many live resources (limit {n}); release a handle before loading more"
                )
            }
        }
    }
}

impl std::error::Error for FfiError {}

/// Information about a successfully loaded `.otg` graph (mirror of
/// `ffi_api::GraphInfo`).
#[derive(Debug, Clone, PartialEq)]
pub struct GraphInfo {
    /// Handle to pass to the other graph functions.
    pub handle: u32,
    pub node_count: u32,
    pub edge_count: u32,
    pub min_lat: f64,
    pub min_lon: f64,
    pub max_lat: f64,
    pub max_lon: f64,
}

impl From<core::GraphInfo> for GraphInfo {
    fn from(v: core::GraphInfo) -> Self {
        Self {
            handle: v.handle,
            node_count: v.node_count,
            edge_count: v.edge_count,
            min_lat: v.min_lat,
            min_lon: v.min_lon,
            max_lat: v.max_lat,
            max_lon: v.max_lon,
        }
    }
}

/// Snapped position on the trail graph (mirror of `ffi_api::SnapFix`).
#[derive(Debug, Clone, PartialEq)]
pub struct SnapFix {
    pub node: u32,
    pub lat: f64,
    pub lon: f64,
    /// Distance from the query point to the snapped node, meters.
    pub distance_m: f64,
}

impl From<core::SnapFix> for SnapFix {
    fn from(v: core::SnapFix) -> Self {
        Self {
            node: v.node,
            lat: v.lat,
            lon: v.lon,
            distance_m: v.distance_m,
        }
    }
}

/// Per-leg metrics of a route (mirror of `ffi_api::RouteLeg`).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct RouteLeg {
    pub distance_m: f64,
    /// Uphill gain in meters; `NaN` when unknown.
    pub gain_m: f64,
    /// Downhill loss in meters; `NaN` when unknown.
    pub loss_m: f64,
}

/// A computed route in flat, binding-friendly form (mirror of
/// `ffi_api::RouteResult`).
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

impl From<core::RouteResult> for RouteResult {
    fn from(v: core::RouteResult) -> Self {
        Self {
            coords: v.coords,
            legs: v.legs.iter().copied().map(RouteLeg::from).collect(),
            total_distance_m: v.total_distance_m,
            total_gain_m: v.total_gain_m,
            total_loss_m: v.total_loss_m,
            start_node: v.start_node,
            end_node: v.end_node,
        }
    }
}

impl From<core::RouteLeg> for RouteLeg {
    fn from(v: core::RouteLeg) -> Self {
        Self {
            distance_m: v.distance_m,
            gain_m: v.gain_m,
            loss_m: v.loss_m,
        }
    }
}

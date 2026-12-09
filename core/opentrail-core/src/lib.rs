//! OpenTrail shared spatial & crypto core.
//!
//! `opentrail-core` is the single Rust library shared by the iOS/Android native
//! bridges (via UniFFI/Moxy-style bindings in a later phase) and the desktop
//! data pipeline. It deliberately uses battle-tested open-source crates
//! (`geo`, `rstar`, `fast_paths`, `gpx`, `ed25519-dalek`, `sha2`) rather than
//! hand-rolled algorithms, and contains zero unsafe code.
//!
//! Modules:
//! - [`router`]: offline trail-graph snapping & routing (`.otg` format,
//!   contraction hierarchies via `fast_paths`, hidden behind the swappable
//!   [`router::TrailRouter`] trait).
//! - [`dem`]: Terrarium DEM decoding, elevation profiles with hysteresis, and
//!   barometer/DEM sensor fusion.
//! - [`solar`]: NOAA solar position plus DEM raymarching for ridge-cleared
//!   sunrise/sunset.
//! - [`geo_io`]: strict GPX parsing/sanitization, the mandatory Privacy Trim
//!   Gate, and Douglas-Peucker track simplification.
//! - [`manifest`]: signed pack manifests (Ed25519) with SHA-256 integrity.
//! - [`ffi_api`]: flat, binding-friendly facade for flutter_rust_bridge.

#![forbid(unsafe_code)]

pub mod dem;
pub mod ffi_api;
pub mod geo_io;
pub mod manifest;
pub mod router;
pub mod solar;

pub use manifest::{PackEntry, PackManifest, SignedPackManifest};
pub use router::{
    BoundingBox, Coord, FastPathsRouter, RouterError, RoutingProfile, SacScale, SnappedPoint,
    SnappedRoute, Surface, TrailEdge, TrailGraph, TrailNode, TrailRouter,
};

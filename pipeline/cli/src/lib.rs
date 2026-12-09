//! Library behind the `opentrail-pipeline` CLI.
//!
//! - [`catalog_build`]: OSM PBF → offline trail catalog SQLite.
//! - [`dem_build`]: GeoTIFF → Terrarium-encoded DEM PMTiles.
//! - [`pbf_fixture`]: minimal OSM PBF writer used by tests and CI fixtures.

pub mod catalog_build;
pub mod dem_build;
pub mod pbf_fixture;

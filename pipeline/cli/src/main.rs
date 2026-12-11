//! `opentrail-pipeline` — OpenTrail data pipeline CLI.
//!
//! Subcommands:
//! - `build-otg`: OSM PBF extract → `.otg` trail-snapping graph.
//! - `inspect-otg`: print graph stats and optionally test snap+route.
//! - `build-catalog`: OSM PBF extract → offline trail catalog SQLite.
//! - `build-dem`: GeoTIFF → Terrarium-encoded DEM PMTiles.
//! - `keygen`: generate an Ed25519 manifest signing keypair.
//! - `sign-manifest`: hash pack files and emit a signed `manifest.json`.
//! - `verify-manifest`: verify a signed manifest against a public key.

mod otg_build;

use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use clap::{Parser, Subcommand};
use opentrail_core::manifest::{
    generate_signing_key, sign_manifest, verify_manifest, verifying_key_from_hex, PackEntry,
    PackManifest, MANIFEST_FORMAT_VERSION,
};
use opentrail_core::{
    BoundingBox, Coord, FastPathsRouter, RoutingProfile, TrailGraph, TrailRouter,
};
use opentrail_pipeline::{catalog_build, dem_build};
use serde::Deserialize;
use sha2::{Digest, Sha256};

#[derive(Parser)]
#[command(
    name = "opentrail-pipeline",
    version,
    about = "OpenTrail data pipeline: trail-graph builds, catalog, DEM packs, inspection, and signed pack manifests"
)]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Build a `.otg` trail graph from an OSM PBF extract.
    BuildOtg {
        /// Input OSM PBF file.
        #[arg(long)]
        input: PathBuf,
        /// Output `.otg` file.
        #[arg(long)]
        output: PathBuf,
        /// Drop islands with fewer than this many nodes before writing the
        /// graph (the largest component is always kept). Off by default.
        #[arg(long)]
        prune_islands: Option<usize>,
        /// Keep only ways any part of which intersects this bounding box
        /// (format: min_lon,min_lat,max_lon,max_lat). Whole ways are kept
        /// (no abrupt trail cut). Omit to include the full extract.
        #[arg(
            long,
            value_name = "MIN_LON,MIN_LAT,MAX_LON,MAX_LAT",
            allow_hyphen_values = true
        )]
        bbox: Option<String>,
    },
    /// Build the offline trail catalog SQLite from an OSM PBF extract.
    BuildCatalog {
        /// Input OSM PBF file.
        #[arg(long)]
        input: PathBuf,
        /// Output `catalog.sqlite` file.
        #[arg(long)]
        output: PathBuf,
        /// Drop routes shorter than this (meters).
        #[arg(long, default_value_t = 500.0)]
        min_distance_m: f64,
        /// Keep only routes any part of which intersects this bounding box
        /// (format: min_lon,min_lat,max_lon,max_lat). Whole routes are kept
        /// (no abrupt trail cut). Omit to include the full extract.
        #[arg(
            long,
            value_name = "MIN_LON,MIN_LAT,MAX_LON,MAX_LAT",
            allow_hyphen_values = true
        )]
        bbox: Option<String>,
    },
    /// Build a Terrarium DEM PMTiles pack from a GeoTIFF.
    ///
    /// The input must be a single-CRS raster in EPSG:4326 or EPSG:3857.
    BuildDem {
        /// Input GeoTIFF elevation raster.
        #[arg(long)]
        input: PathBuf,
        /// Output `dem.pmtiles` file.
        #[arg(long)]
        output: PathBuf,
        /// Lowest tile zoom to build.
        #[arg(long, default_value_t = 0)]
        min_zoom: u8,
        /// Highest tile zoom to build.
        #[arg(long, default_value_t = 12)]
        max_zoom: u8,
    },
    /// Print stats for a `.otg` graph, optionally testing snap + route.
    InspectOtg {
        /// Input `.otg` file.
        #[arg(long)]
        input: PathBuf,
        /// Route start as `lat,lon`.
        #[arg(long)]
        from: Option<String>,
        /// Route end as `lat,lon`.
        #[arg(long)]
        to: Option<String>,
    },
    /// Generate an Ed25519 signing keypair for pack manifests.
    Keygen {
        /// Directory for the key files.
        #[arg(long)]
        out_dir: PathBuf,
    },
    /// Hash all packs in a directory and emit a signed manifest.json.
    SignManifest {
        /// Directory containing pack files (.pmtiles, .otg, .sqlite).
        #[arg(long)]
        packs_dir: PathBuf,
        /// Region id for the manifest.
        #[arg(long)]
        region: String,
        /// Mirror base URL (repeatable).
        #[arg(long = "mirror")]
        mirrors: Vec<String>,
        /// Private signing key file (hex, from `keygen`).
        #[arg(long)]
        private_key: PathBuf,
        /// Output manifest.json path.
        #[arg(long)]
        output: PathBuf,
    },
    /// Verify the Ed25519 signature of a manifest.json.
    VerifyManifest {
        /// Signed manifest file.
        #[arg(long)]
        manifest: PathBuf,
        /// Public key file (hex, from `keygen`).
        #[arg(long)]
        public_key: PathBuf,
    },
    /// Inspect a PMTiles archive (zoom range, bounds, tile count).
    InspectPmtiles {
        /// Input `.pmtiles` file.
        #[arg(long)]
        input: PathBuf,
    },
}

fn main() -> ExitCode {
    match Cli::parse().command {
        Command::BuildOtg {
            input,
            output,
            prune_islands,
            bbox,
        } => cmd_build_otg(&input, &output, prune_islands, bbox.as_deref()),
        Command::BuildCatalog {
            input,
            output,
            min_distance_m,
            bbox,
        } => cmd_build_catalog(&input, &output, min_distance_m, bbox.as_deref()),
        Command::BuildDem {
            input,
            output,
            min_zoom,
            max_zoom,
        } => cmd_build_dem(&input, &output, min_zoom, max_zoom),
        Command::InspectOtg { input, from, to } => cmd_inspect_otg(&input, from, to),
        Command::Keygen { out_dir } => cmd_keygen(&out_dir),
        Command::SignManifest {
            packs_dir,
            region,
            mirrors,
            private_key,
            output,
        } => cmd_sign_manifest(&packs_dir, &region, &mirrors, &private_key, &output),
        Command::VerifyManifest {
            manifest,
            public_key,
        } => cmd_verify_manifest(&manifest, &public_key),
        Command::InspectPmtiles { input } => cmd_inspect_pmtiles(&input),
    }
}

fn fail(e: impl std::fmt::Display) -> ExitCode {
    eprintln!("error: {e}");
    ExitCode::FAILURE
}

fn cmd_build_otg(
    input: &Path,
    output: &Path,
    prune_islands: Option<usize>,
    bbox: Option<&str>,
) -> ExitCode {
    let bbox = match bbox.map(parse_bbox_arg).transpose() {
        Ok(b) => b,
        Err(e) => return fail(e),
    };
    let graph = match otg_build::build_otg_from_pbf(input, bbox) {
        Ok(g) => g,
        Err(e) => return fail(e),
    };
    let graph = match prune_islands {
        Some(min_nodes) => {
            let pruned = graph.prune_small_islands(min_nodes);
            println!(
                "pruned islands: {} -> {} nodes",
                graph.node_count(),
                pruned.node_count()
            );
            pruned
        }
        None => graph,
    };
    println!(
        "trail graph: {} nodes, {} edges, bbox = {}",
        graph.node_count(),
        graph.edge_count(),
        format_bbox(graph_bounds(&graph))
    );
    if let Err(e) = write_file_atomically(output, &graph.serialize_otg()) {
        return fail(e);
    }
    println!("wrote {}", output.display());
    ExitCode::SUCCESS
}

/// Writes `bytes` to `output` via a temp file in the output directory,
/// renamed into place on success (mirroring the catalog and DEM writers).
fn write_file_atomically(output: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let out_dir = output.parent().unwrap_or_else(|| Path::new("."));
    fs::create_dir_all(out_dir)?;
    let tmp = out_dir.join(format!(
        ".{}.tmp-{}",
        output
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("output"),
        std::process::id()
    ));
    let result = fs::write(&tmp, bytes);
    match result {
        Ok(()) => fs::rename(&tmp, output),
        Err(e) => {
            let _ = fs::remove_file(&tmp);
            Err(e)
        }
    }
}

fn cmd_build_catalog(
    input: &Path,
    output: &Path,
    min_distance_m: f64,
    bbox: Option<&str>,
) -> ExitCode {
    let bbox = match bbox.map(parse_bbox_arg).transpose() {
        Ok(b) => b,
        Err(e) => return fail(e),
    };
    match catalog_build::build_catalog(input, output, min_distance_m, bbox) {
        Ok(stats) => {
            let bbox_note = bbox
                .map(|b| {
                    format!(
                        " bbox=({},{},{},{})",
                        b.min_lon, b.min_lat, b.max_lon, b.max_lat
                    )
                })
                .unwrap_or_default();
            println!(
                "catalog: {} hiking relation(s): {} row(s) written, {} unassemblable, {} below {min_distance_m:.0} m{bbox_note}",
                stats.relations_total, stats.routes_written, stats.skipped_unassemblable,
                stats.skipped_too_short
            );
            println!("wrote {}", output.display());
            ExitCode::SUCCESS
        }
        Err(e) => fail(e),
    }
}

/// Parses a bbox CLI arg: `min_lon,min_lat,max_lon,max_lat`.
fn parse_bbox_arg(s: &str) -> Result<opentrail_core::BoundingBox, String> {
    let parts: Vec<&str> = s.split(',').map(str::trim).collect();
    if parts.len() != 4 {
        return Err(format!(
            "expected bbox as `min_lon,min_lat,max_lon,max_lat`, got `{s}`"
        ));
    }
    let min_lon: f64 = parts[0]
        .parse()
        .map_err(|_| format!("bad min_lon `{}`", parts[0]))?;
    let min_lat: f64 = parts[1]
        .parse()
        .map_err(|_| format!("bad min_lat `{}`", parts[1]))?;
    let max_lon: f64 = parts[2]
        .parse()
        .map_err(|_| format!("bad max_lon `{}`", parts[2]))?;
    let max_lat: f64 = parts[3]
        .parse()
        .map_err(|_| format!("bad max_lat `{}`", parts[3]))?;
    let b = opentrail_core::BoundingBox {
        min_lat,
        min_lon,
        max_lat,
        max_lon,
    };
    let valid = min_lat.is_finite()
        && min_lon.is_finite()
        && max_lat.is_finite()
        && max_lon.is_finite()
        && (-90.0..=90.0).contains(&min_lat)
        && (-90.0..=90.0).contains(&max_lat)
        && (-180.0..=180.0).contains(&min_lon)
        && (-180.0..=180.0).contains(&max_lon)
        && min_lat <= max_lat
        && min_lon <= max_lon;
    if !valid {
        return Err(format!(
            "invalid bbox (check min<=max, lat in [-90,90], lon in [-180,180]): {s}"
        ));
    }
    Ok(b)
}

fn cmd_build_dem(input: &Path, output: &Path, min_zoom: u8, max_zoom: u8) -> ExitCode {
    match dem_build::build_dem(input, output, min_zoom, max_zoom) {
        Ok(stats) => {
            println!(
                "dem: {} Terrarium tile(s) for zoom {}-{}",
                stats.tiles_written, stats.min_zoom, stats.max_zoom
            );
            println!("wrote {}", output.display());
            ExitCode::SUCCESS
        }
        Err(e) => fail(e),
    }
}

fn graph_bounds(graph: &TrailGraph) -> BoundingBox {
    let coords: Vec<Coord> = graph.nodes().iter().map(|n| n.coord()).collect();
    BoundingBox::from_coords(&coords).unwrap_or(BoundingBox {
        min_lat: 0.0,
        min_lon: 0.0,
        max_lat: 0.0,
        max_lon: 0.0,
    })
}

fn format_bbox(b: BoundingBox) -> String {
    format!(
        "lat [{:.5}, {:.5}], lon [{:.5}, {:.5}]",
        b.min_lat, b.max_lat, b.min_lon, b.max_lon
    )
}

fn parse_coord(s: &str) -> Result<Coord, String> {
    let (lat, lon) = s
        .split_once(',')
        .ok_or_else(|| format!("expected `lat,lon`, got `{s}`"))?;
    let coord = Coord {
        lat: lat.trim().parse().map_err(|_| format!("bad lat `{lat}`"))?,
        lon: lon.trim().parse().map_err(|_| format!("bad lon `{lon}`"))?,
    };
    if !coord.is_valid() {
        return Err(format!("coordinate out of range: {s}"));
    }
    Ok(coord)
}

fn cmd_inspect_otg(input: &Path, from: Option<String>, to: Option<String>) -> ExitCode {
    let bytes = match fs::read(input) {
        Ok(b) => b,
        Err(e) => return fail(e),
    };
    let graph = match TrailGraph::deserialize_otg(&bytes) {
        Ok(g) => g,
        Err(e) => return fail(e),
    };
    println!(
        "nodes: {}\nedges: {}\nbbox: {}",
        graph.node_count(),
        graph.edge_count(),
        format_bbox(graph_bounds(&graph))
    );

    if let (Some(from), Some(to)) = (from, to) {
        let (from, to) = match (parse_coord(&from), parse_coord(&to)) {
            (Ok(f), Ok(t)) => (f, t),
            (Err(e), _) | (_, Err(e)) => return fail(e),
        };
        let router = FastPathsRouter::new(graph);
        let route = match router.route_between(from, to, RoutingProfile::Hiking) {
            Ok(r) => r,
            Err(e) => return fail(e),
        };
        println!(
            "route: {} nodes, {:.1} m, gain {:.1} m, loss {:.1} m (profile hiking)",
            route.nodes.len(),
            route.distance_m,
            route.gain_m,
            route.loss_m
        );
        println!(
            "snap-from: {:.1} m off-trail; snap-to: {:.1} m off-trail",
            route.from.distance_m, route.to.distance_m
        );
    }
    ExitCode::SUCCESS
}

fn cmd_keygen(out_dir: &Path) -> ExitCode {
    let key = match generate_signing_key() {
        Ok(k) => k,
        Err(e) => return fail(e),
    };
    if let Err(e) = fs::create_dir_all(out_dir) {
        return fail(e);
    }
    let private_path = out_dir.join("opentrail-signing-key");
    let public_path = out_dir.join("opentrail-signing-key.pub");
    // Create the private key with mode 0600 from the start — a write-then-
    // chmod would leave a short world-readable window.
    #[cfg(unix)]
    {
        use std::io::Write;
        use std::os::unix::fs::OpenOptionsExt;
        let file = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&private_path);
        match file {
            Ok(mut f) => {
                if let Err(e) = f.write_all(hex::encode(key.to_bytes()).as_bytes()) {
                    return fail(e);
                }
            }
            Err(e) => return fail(e),
        }
    }
    #[cfg(not(unix))]
    if let Err(e) = fs::write(&private_path, hex::encode(key.to_bytes())) {
        return fail(e);
    }
    if let Err(e) = fs::write(&public_path, hex::encode(key.verifying_key().to_bytes())) {
        return fail(e);
    }
    eprintln!(
        "WARNING: '{}' is a PRIVATE signing key. Never commit it, never share it; \
         only the .pub file belongs in the repo or on mirrors.",
        private_path.display()
    );
    println!(
        "wrote {} and {}",
        private_path.display(),
        public_path.display()
    );
    ExitCode::SUCCESS
}

/// Pack file extensions recognized by `sign-manifest`.
const PACK_EXTENSIONS: &[&str] = &["pmtiles", "otg", "sqlite"];

fn sha256_file(path: &Path) -> Result<(u64, String), Box<dyn std::error::Error>> {
    let mut file = fs::File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 1024 * 1024];
    let mut size = 0u64;
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
        size += n as u64;
    }
    Ok((size, hex::encode(hasher.finalize())))
}

fn maybe_enable_dev_http_mirrors() {
    if std::env::var("OPENTRAIL_DEV_HTTP_MIRRORS").ok().as_deref() == Some("true") {
        opentrail_core::manifest::set_dev_http_mirrors_allowed(true);
        eprintln!(
            "WARNING: OPENTRAIL_DEV_HTTP_MIRRORS=true: allowing unencrypted http:// mirrors on private-network hosts only (local development)."
        );
    }
}

fn cmd_sign_manifest(
    packs_dir: &Path,
    region: &str,
    mirrors: &[String],
    private_key: &Path,
    output: &Path,
) -> ExitCode {
    maybe_enable_dev_http_mirrors();
    let entries = match fs::read_dir(packs_dir) {
        Ok(rd) => rd,
        Err(e) => return fail(e),
    };
    let mut pack_files: Vec<PathBuf> = entries
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            p.is_file()
                && p.extension()
                    .and_then(|e| e.to_str())
                    .map(|e| PACK_EXTENSIONS.contains(&e))
                    .unwrap_or(false)
        })
        .collect();
    pack_files.sort();
    if pack_files.is_empty() {
        eprintln!(
            "error: no pack files (extensions: {}) found in {}",
            PACK_EXTENSIONS.join(", "),
            packs_dir.display()
        );
        return ExitCode::FAILURE;
    }

    let now = chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Secs, true);
    let mut manifest_entries = Vec::new();
    for path in &pack_files {
        let filename = path
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or_default()
            .to_string();
        let (size, sha) = match sha256_file(path) {
            Ok(v) => v,
            Err(e) => return fail(e),
        };
        let built_at = fs::metadata(path)
            .and_then(|m| m.modified())
            .ok()
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .and_then(|d| chrono::DateTime::from_timestamp(d.as_secs() as i64, 0))
            .map(|dt| dt.to_rfc3339_opts(chrono::SecondsFormat::Secs, true))
            .unwrap_or_else(|| now.clone());
        manifest_entries.push(PackEntry {
            id: path
                .file_stem()
                .and_then(|s| s.to_str())
                .unwrap_or(&filename)
                .to_string(),
            region: region.to_string(),
            kind: path
                .extension()
                .and_then(|e| e.to_str())
                .unwrap_or_default()
                .to_string(),
            filename,
            size_bytes: size,
            sha256: sha,
            built_at,
            mirrors: mirrors.to_vec(),
        });
    }

    let manifest = PackManifest {
        format_version: MANIFEST_FORMAT_VERSION,
        region: region.to_string(),
        created_at: now,
        entries: manifest_entries,
        mirrors: mirrors.to_vec(),
    };

    let key_hex = match fs::read_to_string(private_key) {
        Ok(h) => h,
        Err(e) => return fail(e),
    };
    let signing_key = match opentrail_core::manifest::signing_key_from_hex(&key_hex) {
        Ok(k) => k,
        Err(e) => return fail(e),
    };
    let signed = match sign_manifest(manifest, &signing_key) {
        Ok(s) => s,
        Err(e) => return fail(e),
    };
    let json = match serde_json::to_string_pretty(&signed) {
        Ok(j) => j,
        Err(e) => return fail(e),
    };
    if let Err(e) = fs::write(output, json) {
        return fail(e);
    }
    println!(
        "signed manifest with {} pack(s) -> {}",
        pack_files.len(),
        output.display()
    );
    ExitCode::SUCCESS
}

#[derive(Deserialize)]
struct SignedManifestFile {
    manifest: PackManifest,
    #[allow(dead_code)]
    public_key: String,
    signature: String,
}

fn cmd_verify_manifest(manifest_path: &Path, public_key: &Path) -> ExitCode {
    maybe_enable_dev_http_mirrors();
    let json = match fs::read_to_string(manifest_path) {
        Ok(j) => j,
        Err(e) => return fail(e),
    };
    let signed: SignedManifestFile = match serde_json::from_str(&json) {
        Ok(s) => s,
        Err(e) => return fail(e),
    };
    let key_hex = match fs::read_to_string(public_key) {
        Ok(h) => h,
        Err(e) => return fail(e),
    };
    let verifying_key = match verifying_key_from_hex(&key_hex) {
        Ok(k) => k,
        Err(e) => return fail(e),
    };
    let signed_core = opentrail_core::SignedPackManifest {
        manifest: signed.manifest,
        public_key: String::new(),
        signature: signed.signature,
    };
    match verify_manifest(&signed_core, &verifying_key) {
        Ok(()) => {
            println!("OK: manifest signature verified");
            ExitCode::SUCCESS
        }
        Err(e) => fail(e),
    }
}

fn cmd_inspect_pmtiles(input: &Path) -> ExitCode {
    let reader = match pmtiles::PmTilesReader::new_with_path(input) {
        Ok(r) => r,
        Err(e) => return fail(format!("reading PMTiles header: {e}")),
    };
    let header = reader.get_header();
    let min_lon = header.min_longitude;
    let min_lat = header.min_latitude;
    let max_lon = header.max_longitude;
    let max_lat = header.max_latitude;
    let min_zoom = header.min_zoom;
    let max_zoom = header.max_zoom;
    let tile_type = header.tile_type;
    let compression = header.tile_compression;
    let addressed = header.n_addressed_tiles().map(|n| n.get()).unwrap_or(0);
    let entries = header.n_tile_entries().map(|n| n.get()).unwrap_or(0);
    let contents = header.n_tile_contents().map(|n| n.get()).unwrap_or(0);

    println!("file: {}", input.display());
    println!("tile_type: {tile_type:?}");
    println!("tile_compression: {compression:?}");
    println!("zoom: {min_zoom}..={max_zoom}");
    println!("bounds: min_lon={min_lon}, min_lat={min_lat}, max_lon={max_lon}, max_lat={max_lat}");
    println!("tile_count(addressed): {addressed}");
    println!("tile_entries: {entries}");
    println!("tile_contents(deduped): {contents}");
    ExitCode::SUCCESS
}

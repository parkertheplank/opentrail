//! End-to-end CLI integration test: keygen → (fixture pack) → sign-manifest →
//! verify-manifest, plus `.otg` build (via the same core path `build-otg`
//! writes through) and inspect (snap + route).

use std::fs;
use std::path::PathBuf;
use std::process::Command;

use opentrail_core::{SacScale, Surface, TrailEdge, TrailGraph, TrailNode};

fn bin() -> &'static str {
    env!("CARGO_BIN_EXE_opentrail-pipeline")
}

fn run(args: &[&str]) -> (i32, String, String) {
    let out = Command::new(bin())
        .args(args)
        .output()
        .expect("spawn opentrail-pipeline");
    (
        out.status.code().unwrap_or(-1),
        String::from_utf8_lossy(&out.stdout).into_owned(),
        String::from_utf8_lossy(&out.stderr).into_owned(),
    )
}

/// Synthetic multi-trail junction graph, mirroring `core`'s unit fixture:
///
/// Trail A (E-W):  0 -- 1 -- 2 -- 3 -- 4   (node 2 = junction)
///                              |
/// Trail B (N-S):               5 -- 6
fn fixture_otg_bytes() -> Vec<u8> {
    let at = |lon: f64, lat: f64| TrailNode {
        id: 0,
        lat,
        lon,
        ele_m: f32::NAN,
    };
    let lat = 45.0;
    let nodes = vec![
        at(-0.004, lat),
        at(-0.002, lat),
        at(0.0, lat),
        at(0.002, lat),
        at(0.004, lat),
        at(0.0, 44.998),
        at(0.0, 45.002),
    ];
    let edge = |from, to| TrailEdge {
        from,
        to,
        distance_m: 150.0,
        gain_m: 0.0,
        loss_m: 0.0,
        surface: Surface::Dirt,
        sac_scale: SacScale::T1Hiking,
    };
    let edges = vec![
        edge(0, 1),
        edge(1, 2),
        edge(2, 3),
        edge(3, 4),
        edge(2, 5),
        edge(2, 6),
    ];
    TrailGraph::new(nodes, edges)
        .expect("valid fixture graph")
        .serialize_otg()
}

fn unique_tmp(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "opentrail-it-{name}-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    fs::create_dir_all(&dir).expect("mkdir");
    dir
}

#[test]
fn keygen_sign_verify_round_trip() {
    let dir = unique_tmp("manifest");

    // keygen
    let (code, stdout, stderr) = run(&["keygen", "--out-dir", dir.to_str().unwrap()]);
    assert_eq!(code, 0, "keygen failed: {stdout}{stderr}");
    assert!(
        stderr.contains("PRIVATE"),
        "keygen must warn about the private key"
    );
    let key_path = dir.join("opentrail-signing-key");
    let pub_path = dir.join("opentrail-signing-key.pub");
    assert!(key_path.is_file() && pub_path.is_file());

    // Fixture pack: build a .otg through the same core path `build-otg` uses.
    let packs_dir = dir.join("packs");
    fs::create_dir_all(&packs_dir).unwrap();
    let otg_path = packs_dir.join("test-trails.otg");
    fs::write(&otg_path, fixture_otg_bytes()).unwrap();

    // sign-manifest
    let manifest_path = dir.join("manifest.json");
    let (code, stdout, stderr) = run(&[
        "sign-manifest",
        "--packs-dir",
        packs_dir.to_str().unwrap(),
        "--region",
        "test-region",
        "--mirror",
        "https://mirror.example.com/opentrail",
        "--private-key",
        key_path.to_str().unwrap(),
        "--output",
        manifest_path.to_str().unwrap(),
    ]);
    assert_eq!(code, 0, "sign-manifest failed: {stdout}{stderr}");
    let manifest_text = fs::read_to_string(&manifest_path).unwrap();
    assert!(manifest_text.contains("test-trails.otg"));
    assert!(manifest_text.contains("sha256"));

    // verify-manifest with the matching public key
    let (code, stdout, stderr) = run(&[
        "verify-manifest",
        "--manifest",
        manifest_path.to_str().unwrap(),
        "--public-key",
        pub_path.to_str().unwrap(),
    ]);
    assert_eq!(code, 0, "verify failed: {stdout}{stderr}");
    assert!(stdout.contains("OK"));

    // Tampered manifest must fail.
    let tampered = manifest_text.replace("test-region", "evil-region");
    let tampered_path = dir.join("tampered.json");
    fs::write(&tampered_path, tampered).unwrap();
    let (code, _stdout, _stderr) = run(&[
        "verify-manifest",
        "--manifest",
        tampered_path.to_str().unwrap(),
        "--public-key",
        pub_path.to_str().unwrap(),
    ]);
    assert_ne!(code, 0, "tampered manifest must not verify");

    fs::remove_dir_all(&dir).ok();
}

#[test]
fn build_otg_prune_islands_flag() {
    let fixture = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../test-fixtures/mini.osm.pbf")
        .canonicalize()
        .expect("mini.osm.pbf fixture exists");
    let dir = unique_tmp("prune");
    let input = fixture.to_str().unwrap();

    // Plain build, no flag.
    let plain = dir.join("plain.otg");
    let (code, stdout, stderr) = run(&[
        "build-otg",
        "--input",
        input,
        "--output",
        plain.to_str().unwrap(),
    ]);
    assert_eq!(code, 0, "build-otg failed: {stdout}{stderr}");
    let plain_nodes = parse_node_count(&stdout).expect("plain build prints node count");

    // min_nodes = 2 must keep every component (no island has < 2 nodes).
    let unpruned = dir.join("unpruned.otg");
    let (code, stdout, stderr) = run(&[
        "build-otg",
        "--input",
        input,
        "--output",
        unpruned.to_str().unwrap(),
        "--prune-islands",
        "2",
    ]);
    assert_eq!(
        code, 0,
        "build-otg --prune-islands 2 failed: {stdout}{stderr}"
    );
    assert_eq!(
        parse_node_count(&stdout).expect("pruned build prints node count"),
        plain_nodes,
        "min_nodes=2 must not drop any component"
    );
    assert!(stdout.contains("pruned islands"));

    // min_nodes = 100 keeps only the largest component.
    let pruned = dir.join("pruned.otg");
    let (code, stdout, stderr) = run(&[
        "build-otg",
        "--input",
        input,
        "--output",
        pruned.to_str().unwrap(),
        "--prune-islands",
        "100",
    ]);
    assert_eq!(
        code, 0,
        "build-otg --prune-islands 100 failed: {stdout}{stderr}"
    );
    let pruned_nodes = parse_node_count(&stdout).expect("pruned build prints node count");
    assert!(
        pruned_nodes < plain_nodes,
        "min_nodes=100 must drop islands: {pruned_nodes} < {plain_nodes}"
    );
    assert!(pruned_nodes > 0, "largest component must survive");

    // The pruned graph still round-trips through inspect-otg.
    let (code, stdout, stderr) = run(&["inspect-otg", "--input", pruned.to_str().unwrap()]);
    assert_eq!(code, 0, "inspect of pruned graph failed: {stdout}{stderr}");
    assert_eq!(
        parse_node_count(&stdout).expect("inspect prints node count"),
        pruned_nodes
    );

    fs::remove_dir_all(&dir).ok();
}

/// Extracts the node count from `build-otg` / `inspect-otg` stdout
/// ("trail graph: N nodes, ..." / "nodes: N").
fn parse_node_count(stdout: &str) -> Option<u32> {
    for line in stdout.lines() {
        if let Some(rest) = line.strip_prefix("trail graph: ") {
            return rest.split_whitespace().next()?.parse().ok();
        }
        if let Some(rest) = line.strip_prefix("nodes: ") {
            return rest.split_whitespace().next()?.parse().ok();
        }
    }
    None
}

#[test]
fn inspect_otg_reports_stats_and_routes() {
    let dir = unique_tmp("inspect");
    let otg_path = dir.join("trails.otg");
    fs::write(&otg_path, fixture_otg_bytes()).unwrap();

    // Stats only.
    let (code, stdout, stderr) = run(&["inspect-otg", "--input", otg_path.to_str().unwrap()]);
    assert_eq!(code, 0, "inspect failed: {stdout}{stderr}");
    assert!(stdout.contains("nodes: 7"));
    assert!(stdout.contains("edges: 6"));

    // Snap + route across the junction.
    let (code, stdout, stderr) = run(&[
        "inspect-otg",
        "--input",
        otg_path.to_str().unwrap(),
        "--from",
        "44.99999,-0.004",
        "--to",
        "45.00199,0.0",
    ]);
    assert_eq!(code, 0, "inspect route failed: {stdout}{stderr}");
    assert!(
        stdout.contains("route:"),
        "expected route output, got: {stdout}"
    );
    assert!(stdout.contains("gain"), "expected gain in route output");

    // Unreachable route fails cleanly.
    let (code, _stdout, stderr) = run(&[
        "inspect-otg",
        "--input",
        otg_path.to_str().unwrap(),
        "--from",
        "46.5,-0.004",
        "--to",
        "45.00199,0.0",
    ]);
    assert_ne!(code, 0, "out-of-range snap must fail");
    assert!(
        stderr.contains("no trail node"),
        "unexpected error: {stderr}"
    );

    // Corrupt graph is rejected.
    let bad_path = dir.join("bad.otg");
    let mut bytes = fixture_otg_bytes();
    bytes[0] = b'X';
    fs::write(&bad_path, bytes).unwrap();
    let (code, _stdout, _stderr) = run(&["inspect-otg", "--input", bad_path.to_str().unwrap()]);
    assert_ne!(code, 0, "corrupt .otg must fail");

    fs::remove_dir_all(&dir).ok();
}

// ---------------------------------------------------------------------------
// build-catalog: OSM PBF → trail catalog SQLite
// ---------------------------------------------------------------------------

use opentrail_pipeline::catalog_build::decode_geometry;
use opentrail_pipeline::pbf_fixture::{FixtureNode, FixtureOsm, FixtureRelation, FixtureWay};

fn fixture_catalog_osm() -> FixtureOsm {
    let n = |id: i64, lat: f64, lon: f64| FixtureNode {
        id,
        lat,
        lon,
        tags: vec![],
    };
    let w = |id: i64, node_ids: Vec<i64>| FixtureWay {
        id,
        node_ids,
        tags: vec![("highway".into(), "path".into())],
    };
    let r = |id: i64, route: &str, name: &str, members: Vec<i64>| FixtureRelation {
        id,
        tags: vec![
            ("type".into(), "route".into()),
            ("route".into(), route.into()),
            ("name".into(), name.into()),
        ],
        way_members: members,
    };
    let mut nodes: Vec<FixtureNode> = Vec::new();
    for (i, lon) in [10.000, 10.002, 10.004, 10.006, 10.008]
        .into_iter()
        .enumerate()
    {
        nodes.push(n(101 + i as i64, 45.000, lon));
    }
    nodes.push(n(106, 45.002, 10.008));
    nodes.push(n(107, 45.004, 10.008));
    // Discontinuous walking route.
    nodes.push(n(110, 45.010, 10.000));
    nodes.push(n(111, 45.010, 10.002));
    nodes.push(n(112, 45.010, 10.004));
    nodes.push(n(113, 45.010, 10.006));
    // Short closed loop.
    nodes.push(n(120, 45.020, 10.000));
    nodes.push(n(121, 45.020, 10.002));
    nodes.push(n(122, 45.021, 10.001));
    // Long footway route.
    for (i, lon) in [10.000, 10.002, 10.004, 10.006, 10.008]
        .into_iter()
        .enumerate()
    {
        nodes.push(n(130 + i as i64, 45.030, lon));
    }

    FixtureOsm {
        nodes,
        ways: vec![
            w(201, vec![101, 102, 103, 104, 105]),
            w(202, vec![105, 106, 107]),
            w(203, vec![110, 111]),
            w(204, vec![112, 113]),
            w(205, vec![120, 121, 122, 120]),
            w(206, vec![130, 131, 132, 133, 134]),
        ],
        relations: vec![
            // Continuous L-shaped route: ~1070 m.
            r(301, "hiking", "Ridge Trail", vec![201, 202]),
            // Discontinuous: must be skipped and counted.
            r(302, "walking", "Gap Trail", vec![203, 204]),
            // ~450 m loop: filtered by the default 500 m minimum.
            r(303, "hiking", "Short Loop", vec![205]),
            // route=footway counts too.
            r(304, "footway", "Boardwalk", vec![206]),
            // Non-hiking route value: never enters the catalog.
            r(305, "bicycle", "Bike Route", vec![201]),
        ],
    }
}

#[test]
fn build_catalog_schema_and_rtree() {
    let dir = unique_tmp("catalog");
    let pbf = dir.join("fixture.osm.pbf");
    opentrail_pipeline::pbf_fixture::write_osm_pbf(&pbf, &fixture_catalog_osm()).unwrap();

    let catalog = dir.join("catalog.sqlite");
    let (code, stdout, stderr) = run(&[
        "build-catalog",
        "--input",
        pbf.to_str().unwrap(),
        "--output",
        catalog.to_str().unwrap(),
    ]);
    assert_eq!(code, 0, "build-catalog failed: {stdout}{stderr}");
    assert!(
        stdout.contains("2 written"),
        "expected 2 routes, got: {stdout}"
    );
    assert!(stdout.contains("1 unassemblable"), "{stdout}");
    assert!(stdout.contains("1 below"), "{stdout}");

    let conn = rusqlite::Connection::open(&catalog).unwrap();

    // meta: contract keys.
    let meta = |key: &str| -> String {
        conn.query_row(
            "SELECT value FROM meta WHERE key = ?1",
            rusqlite::params![key],
            |row| row.get(0),
        )
        .unwrap()
    };
    assert_eq!(meta("schema_version"), "1");
    assert!(
        meta("built_at").contains("T"),
        "built_at: {}",
        meta("built_at")
    );
    assert!(
        meta("source").ends_with("fixture.osm.pbf"),
        "{}",
        meta("source")
    );

    // routes: contents.
    let count: i64 = conn
        .query_row("SELECT count(*) FROM routes", [], |r| r.get(0))
        .unwrap();
    assert_eq!(count, 2, "hiking + footway routes only");

    let (_osm_id, distance, is_loop, name): (i64, f64, i64, String) = conn
        .query_row(
            "SELECT osm_id, distance_m, is_loop, name FROM routes WHERE osm_id = 301",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .unwrap();
    assert_eq!(name, "Ridge Trail");
    assert_eq!(is_loop, 0);
    // 8 segments: 4 x 157.3 m (E-W at lat 45) + 2 x 222.6 m (N-S) ~= 1075 m.
    assert!(
        (1000.0..=1150.0).contains(&distance),
        "unexpected distance {distance}"
    );

    // The index on osm_id exists.
    let idx: i64 = conn
        .query_row(
            "SELECT count(*) FROM sqlite_master WHERE type = 'index' AND name = 'idx_routes_osm_id'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(idx, 1);

    // Bounding-box query through the R-Tree finds the Ridge Trail.
    let hit: i64 = conn
        .query_row(
            "SELECT r.id FROM route_rtree t JOIN routes r ON r.id = t.id
             WHERE t.min_lat <= 45.001 AND t.max_lat >= 45.001
               AND t.min_lon <= 10.005 AND t.max_lon >= 10.005",
            [],
            |row| {
                row.get::<_, i64>(0).map(|id| {
                    conn.query_row("SELECT osm_id FROM routes WHERE id = ?1", [id], |r| {
                        r.get(0)
                    })
                    .unwrap()
                })
            },
        )
        .unwrap();
    assert_eq!(hit, 301);
    // A bbox query far away finds nothing.
    let misses: i64 = conn
        .query_row(
            "SELECT count(*) FROM route_rtree WHERE min_lat > 45.5",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(misses, 0);

    // Geometry blob round trip.
    let blob: Vec<u8> = conn
        .query_row("SELECT geometry FROM routes WHERE osm_id = 301", [], |r| {
            r.get(0)
        })
        .unwrap();
    let points = decode_geometry(&blob).expect("geometry decodes");
    // Way A (5 points) + way B (3 points) sharing node 105.
    assert_eq!(points.len(), 7);
    assert_eq!(points[0], (45.000, 10.000));
    let (lat, lon) = *points.last().unwrap();
    assert!((lat - 45.004).abs() < 1e-9 && (lon - 10.008).abs() < 1e-9);

    // --min-distance-m 0 keeps the short loop and flags it as a loop.
    let catalog0 = dir.join("catalog0.sqlite");
    let (code, stdout, stderr) = run(&[
        "build-catalog",
        "--input",
        pbf.to_str().unwrap(),
        "--output",
        catalog0.to_str().unwrap(),
        "--min-distance-m",
        "0",
    ]);
    assert_eq!(code, 0, "{stdout}{stderr}");
    let conn0 = rusqlite::Connection::open(&catalog0).unwrap();
    let loops: i64 = conn0
        .query_row("SELECT is_loop FROM routes WHERE osm_id = 303", [], |r| {
            r.get(0)
        })
        .unwrap();
    assert_eq!(loops, 1, "closed triangle must be flagged as a loop");
    let count0: i64 = conn0
        .query_row("SELECT count(*) FROM routes", [], |r| r.get(0))
        .unwrap();
    assert_eq!(count0, 3);

    fs::remove_dir_all(&dir).ok();
}

// ---------------------------------------------------------------------------
// build-dem: GeoTIFF → Terrarium DEM PMTiles
// ---------------------------------------------------------------------------

use std::io::Cursor;

use pmtiles::TileCoord;
use tiff::tags::Tag;

/// Writes a small synthetic single-band float32 GeoTIFF covering
/// lat [44.99, 45.00] x lon [10.00, 10.01] (32x32 cells, 0.01°/32 each) with
/// elevation = 100 + row meters (row 0 = north edge).
fn fixture_geotiff(path: &std::path::Path) {
    use tiff::encoder::TiffEncoder;

    const CELLS: u32 = 32;
    let file = fs::File::create(path).unwrap();
    let mut enc = TiffEncoder::new(file).unwrap();
    let mut data = Vec::with_capacity((CELLS * CELLS) as usize);
    for row in 0..CELLS {
        for _col in 0..CELLS {
            data.push(100.0f32 + row as f32);
        }
    }
    let step = 0.01 / CELLS as f64;
    // Written via image_directory (DirectoryEncoder) because GeoTIFF tags are
    // not part of the ImageEncoder convenience API.
    let mut img = enc.image_directory().unwrap();
    img.write_tag(Tag::ImageWidth, CELLS).unwrap();
    img.write_tag(Tag::ImageLength, CELLS).unwrap();
    img.write_tag(Tag::BitsPerSample, [32u16]).unwrap();
    img.write_tag(Tag::SampleFormat, [3u16]).unwrap(); // 3 = IEEE float
    img.write_tag(Tag::Compression, 1u16).unwrap(); // uncompressed
    img.write_tag(Tag::PhotometricInterpretation, 1u16).unwrap(); // BlackIsZero
    img.write_tag(Tag::RowsPerStrip, CELLS).unwrap();
    // GeoTIFF geotransform: tiepoint raster (0,0) -> model (lon 10.0, lat 45.0).
    img.write_tag(Tag::ModelPixelScaleTag, [step, step, 0.0f64])
        .unwrap();
    img.write_tag(Tag::ModelTiepointTag, [0.0, 0.0, 0.0, 10.0, 45.0, 0.0f64])
        .unwrap();
    // GeoKeyDirectoryTag: [version, revision, minor, numKeys, (key, loc, cnt, val)*]
    let keys: [u16; 16] = [
        1, 1, 0, 3, 1024, 0, 1, 2, // GTModelTypeGeoKey = 2 (geographic)
        1025, 0, 1, 1, // GTRasterTypeGeoKey = 1 (pixel is area)
        2048, 0, 1, 4326, // GeographicTypeGeoKey = EPSG:4326
    ];
    img.write_tag(Tag::GeoKeyDirectoryTag, keys).unwrap();
    let offset = img.write_data(&data[..]).unwrap();
    img.write_tag(Tag::StripOffsets, [offset as u32]).unwrap();
    img.write_tag(Tag::StripByteCounts, [(data.len() * 4) as u32])
        .unwrap();
    img.finish().unwrap();
}

/// Latitude for a Web-Mercator Y tile fraction (0 = north edge of the world).
/// Mirror of the documented XYZ formulas; written here independently of
/// `dem_build` so the test checks the pipeline's mapping, not itself.
fn lat_of_y_frac(frac: f64) -> f64 {
    (std::f64::consts::PI * (1.0 - 2.0 * frac))
        .sinh()
        .atan()
        .to_degrees()
}

#[test]
fn build_dem_round_trip_and_nodata() {
    let dir = unique_tmp("dem");
    let tif = dir.join("fixture.tif");
    fixture_geotiff(&tif);

    let pmtiles_path = dir.join("dem.pmtiles");
    let (code, stdout, stderr) = run(&[
        "build-dem",
        "--input",
        tif.to_str().unwrap(),
        "--output",
        pmtiles_path.to_str().unwrap(),
        "--min-zoom",
        "0",
        "--max-zoom",
        "12",
    ]);
    assert_eq!(code, 0, "build-dem failed: {stdout}{stderr}");
    assert!(stdout.contains("tile(s)"), "{stdout}");

    let reader = pmtiles::PmTilesReader::new_with_path(&pmtiles_path).unwrap();
    let header = reader.get_header();
    assert_eq!(header.min_zoom, 0);
    assert_eq!(header.max_zoom, 12);
    assert_eq!(header.tile_type.content_type(), "image/png");

    // Metadata advertises the Terrarium encoding.
    let meta = reader.get_metadata().unwrap();
    assert!(meta.contains("terrarium"), "{meta}");

    // Zoom 12 tile containing the raster: x = floor((10+180)/360*4096) = 2161,
    // y = floor(y_frac(45) * 4096) = 1473.
    let coord = TileCoord::new(12, 2161, 1473).unwrap();
    let tile = reader
        .get_tile(coord)
        .unwrap()
        .expect("z12 tile must exist");
    let decoder = png::Decoder::new(Cursor::new(&tile[..]));
    let mut png_reader = decoder.read_info().unwrap();
    let size = png_reader.output_buffer_size().unwrap();
    let mut buf = vec![0u8; size];
    let info = png_reader.next_frame(&mut buf).unwrap();
    assert_eq!(info.width, 256);
    assert_eq!(png_reader.output_color_type().0, png::ColorType::Rgb);

    let pixel = |px: u32, py: u32| -> f64 {
        let i = ((py * 256 + px) * 3) as usize;
        opentrail_core::dem::decode_terrarium_rgb(buf[i], buf[i + 1], buf[i + 2])
    };

    // Expected source cell for tile pixel (px, py): map its center through the
    // XYZ formulas back to lon/lat, then to the 32x32 source grid.
    let n = 4096.0f64;
    let step = 0.01 / 32.0;
    let expected_cell = |px: u32, py: u32| -> Option<(usize, usize)> {
        let lon = (2161.0 + (px as f64 + 0.5) / 256.0) / n * 360.0 - 180.0;
        let lat = lat_of_y_frac((1473.0 + (py as f64 + 0.5) / 256.0) / n);
        let col = (lon - 10.0) / step;
        let row = (45.0 - lat) / step;
        if (0.0..32.0).contains(&col) && (0.0..32.0).contains(&row) {
            Some((col as usize, row as usize))
        } else {
            None
        }
    };

    // A pixel over the raster decodes to exactly one source elevation
    // (nearest-neighbor sampling: no resampling error).
    let (col, row) = expected_cell(210, 140).expect("pixel (210,140) must fall inside the raster");
    let expected = 100.0 + row as f64;
    assert_eq!(pixel(210, 140), expected, "cell ({col},{row})");

    // A pixel over the raster's void area (same tile, different corner) is nodata.
    assert!(
        expected_cell(50, 140).is_none(),
        "pixel (50,140) must fall outside the raster"
    );
    assert_eq!(
        pixel(50, 140),
        -32_768.0,
        "pixels outside the raster decode to the Terrarium nodata value"
    );

    // A pixel over another row decodes to that row's elevation (gradient works).
    if let Some((_c, row2)) = expected_cell(210, 150) {
        assert_eq!(pixel(210, 150), 100.0 + row2 as f64);
    }

    // Zoom 0 tile exists (whole world) and compresses small: the raster is far
    // too small for any z0 pixel center to land inside it, so it is all nodata.
    let t0 = reader
        .get_tile(TileCoord::new(0, 0, 0).unwrap())
        .unwrap()
        .expect("z0 tile");
    assert!(!t0.is_empty());
    assert!(
        t0.len() < 32 * 1024,
        "z0 mostly-nodata tile should compress small, {} bytes",
        t0.len()
    );
    let t0_pixel = {
        let d = png::Decoder::new(Cursor::new(&t0[..]));
        let mut r = d.read_info().unwrap();
        let mut b = vec![0u8; r.output_buffer_size().unwrap()];
        r.next_frame(&mut b).unwrap();
        opentrail_core::dem::decode_terrarium_rgb(b[3], b[4], b[5])
    };
    assert_eq!(
        t0_pixel, -32_768.0,
        "z0 tile pixel centers are all outside the tiny raster"
    );

    fs::remove_dir_all(&dir).ok();
}

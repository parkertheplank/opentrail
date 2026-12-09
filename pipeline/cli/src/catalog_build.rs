//! Offline trail catalog: OSM PBF → SQLite database for the Flutter app.
//!
//! One `*.osm.pbf` region extract becomes a `catalog.sqlite` with every named
//! hiking route relation (OSM `route=hiking|footway|walking`), its assembled
//! continuous geometry, computed haversine distance, bbox, and full tags.
//! The app queries routes by bounding box through the `route_rtree` table and
//! decodes the `geometry` blob with [`decode_geometry`].
//!
//! Schema contract (the Flutter side is written against it — do not change
//! without bumping `schema_version`):
//!
//! ```sql
//! CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);
//! -- 'schema_version' = "1", 'built_at' = RFC 3339, 'source' = input file path
//!
//! CREATE TABLE routes (
//!   id INTEGER PRIMARY KEY,
//!   osm_id INTEGER NOT NULL, name TEXT, ref TEXT,
//!   distance_m REAL NOT NULL, is_loop INTEGER NOT NULL,
//!   min_lat REAL NOT NULL, max_lat REAL NOT NULL, min_lon REAL NOT NULL, max_lon REAL NOT NULL,
//!   tags_json TEXT NOT NULL,
//!   geometry BLOB NOT NULL
//! );
//! CREATE VIRTUAL TABLE route_rtree USING rtree(id, min_lat, max_lat, min_lon, max_lon);
//! ```
//!
//! `geometry` is a little-endian blob: `u32` point count followed by that many
//! `f64 lat, f64 lon` pairs.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

use geo::{Distance, Haversine, Point};
use rusqlite::Connection;

/// Version stored in `meta.schema_version`. Bump when the schema changes.
pub const CATALOG_SCHEMA_VERSION: &str = "1";

/// OSM `route=*` values that describe a hiking/walking route relation.
pub const HIKING_ROUTE_VALUES: &[&str] = &["hiking", "footway", "walking"];

/// One assembled hiking route, ready for insertion.
#[derive(Debug, Clone)]
pub struct CatalogRoute {
    pub osm_id: i64,
    pub name: Option<String>,
    pub ref_: Option<String>,
    pub distance_m: f64,
    pub is_loop: bool,
    pub points: Vec<(f64, f64)>, // (lat, lon)
    pub tags: Vec<(String, String)>,
}

/// Counts reported by [`build_catalog`].
#[derive(Debug, Default, Clone, Copy, PartialEq)]
pub struct CatalogStats {
    /// Relations with a hiking `route` value found in the extract.
    pub relations_total: usize,
    /// Relations written to the catalog.
    pub routes_written: usize,
    /// Relations whose member ways could not be assembled into one continuous line.
    pub skipped_unassemblable: usize,
    /// Relations shorter than the configured minimum distance.
    pub skipped_too_short: usize,
}

/// Error type so the CLI can report failures with context.
pub type CatalogResult<T> = Result<T, Box<dyn std::error::Error>>;

/// Encodes `(lat, lon)` points as the catalog `geometry` blob:
/// little-endian `u32` count followed by little-endian `f64 lat, f64 lon` pairs.
pub fn encode_geometry(points: &[(f64, f64)]) -> Vec<u8> {
    let mut blob = Vec::with_capacity(4 + points.len() * 16);
    blob.extend_from_slice(&(points.len() as u32).to_le_bytes());
    for &(lat, lon) in points {
        blob.extend_from_slice(&lat.to_le_bytes());
        blob.extend_from_slice(&lon.to_le_bytes());
    }
    blob
}

/// Decodes a catalog `geometry` blob into `(lat, lon)` points.
/// Returns `None` if the blob is truncated or malformed.
pub fn decode_geometry(blob: &[u8]) -> Option<Vec<(f64, f64)>> {
    if blob.len() < 4 {
        return None;
    }
    let count = u32::from_le_bytes(blob[..4].try_into().ok()?) as usize;
    if blob.len() != 4 + count * 16 {
        return None;
    }
    let mut points = Vec::with_capacity(count);
    for i in 0..count {
        let lat = f64::from_le_bytes(blob[4 + i * 16..4 + i * 16 + 8].try_into().ok()?);
        let lon = f64::from_le_bytes(blob[4 + i * 16 + 8..4 + (i + 1) * 16].try_into().ok()?);
        points.push((lat, lon));
    }
    Some(points)
}

/// Sum of haversine segment lengths in meters.
pub fn haversine_length(points: &[(f64, f64)]) -> f64 {
    let mut total = 0.0;
    for pair in points.windows(2) {
        let a = Point::new(pair[0].1, pair[0].0); // Point::new(lon, lat)
        let b = Point::new(pair[1].1, pair[1].0);
        total += Haversine.distance(a, b);
    }
    total
}

/// A hiking route relation collected from the PBF (pass 1).
struct RawRelation {
    osm_id: i64,
    tags: Vec<(String, String)>,
    member_way_ids: Vec<i64>,
}

/// Streams an OSM PBF extract into a trail-catalog SQLite file.
///
/// Three passes keep memory bounded (mirroring `otg_build::build_otg_from_pbf`):
/// relations, then member ways, then node coordinates. The database is written
/// to a temp file next to `output` and renamed atomically on success.
pub fn build_catalog(
    input: &Path,
    output: &Path,
    min_distance_m: f64,
) -> CatalogResult<CatalogStats> {
    let relations = collect_relations(input)?;
    let stats_start = CatalogStats {
        relations_total: relations.len(),
        ..CatalogStats::default()
    };

    // Pass 2: member ways of every route relation, plus the node ids they use.
    let wanted_ways: HashSet<i64> = relations
        .iter()
        .flat_map(|r| r.member_way_ids.iter().copied())
        .collect();
    let mut way_nodes: HashMap<i64, Vec<i64>> = HashMap::new();
    let mut needed_nodes: HashSet<i64> = HashSet::new();
    let reader = osmpbf::ElementReader::from_path(input)?;
    reader.for_each(|element| {
        if let osmpbf::Element::Way(way) = element {
            let id = way.id();
            if wanted_ways.contains(&id) {
                let refs: Vec<i64> = way.refs().collect();
                needed_nodes.extend(refs.iter().copied());
                way_nodes.insert(id, refs);
            }
        }
    })?;

    // Pass 3: coordinates for referenced nodes only.
    let reader = osmpbf::ElementReader::from_path(input)?;
    let mut coords: HashMap<i64, (f64, f64)> = HashMap::with_capacity(needed_nodes.len());
    reader.for_each(|element| match element {
        osmpbf::Element::Node(node) => {
            let id = node.id();
            if needed_nodes.contains(&id) {
                coords.insert(id, (node.lat(), node.lon()));
            }
        }
        osmpbf::Element::DenseNode(node) => {
            let id = node.id();
            if needed_nodes.contains(&id) {
                coords.insert(id, (node.lat(), node.lon()));
            }
        }
        _ => {}
    })?;

    let mut stats = stats_start;
    let mut routes: Vec<CatalogRoute> = Vec::new();
    for relation in &relations {
        let ways: Vec<Vec<i64>> = relation
            .member_way_ids
            .iter()
            .filter_map(|id| way_nodes.get(id).cloned())
            .collect();
        if ways.len() < relation.member_way_ids.len() {
            // A member way is missing from the extract (or the relation has
            // non-way members it depends on): treat as unassemblable.
            stats.skipped_unassemblable += 1;
            continue;
        }
        let Some(points) = assemble_line(&ways, &coords) else {
            stats.skipped_unassemblable += 1;
            continue;
        };
        let distance_m = haversine_length(&points);
        if distance_m < min_distance_m {
            stats.skipped_too_short += 1;
            continue;
        }
        let name = tag(&relation.tags, "name").map(str::to_owned);
        let ref_ = tag(&relation.tags, "ref").map(str::to_owned);
        routes.push(CatalogRoute {
            osm_id: relation.osm_id,
            name,
            ref_,
            distance_m,
            is_loop: is_loop(&points),
            points,
            tags: relation.tags.clone(),
        });
    }
    stats.routes_written = routes.len();

    write_database(output, input, &routes)?;
    Ok(stats)
}

fn tag<'a>(tags: &'a [(String, String)], key: &str) -> Option<&'a str> {
    tags.iter().find(|(k, _)| k == key).map(|(_, v)| v.as_str())
}

/// Collects hiking route relations (pass 1).
fn collect_relations(input: &Path) -> CatalogResult<Vec<RawRelation>> {
    let reader = osmpbf::ElementReader::from_path(input)?;
    let mut relations = Vec::new();
    reader.for_each(|element| {
        if let osmpbf::Element::Relation(relation) = element {
            let tags: Vec<(String, String)> = relation
                .tags()
                .map(|(k, v)| (k.to_owned(), v.to_owned()))
                .collect();
            let route_value = tag(&tags, "route").unwrap_or("");
            if !HIKING_ROUTE_VALUES.contains(&route_value) {
                return;
            }
            let member_way_ids: Vec<i64> = relation
                .members()
                .filter(|m| m.member_type == osmpbf::elements::RelMemberType::Way)
                .map(|m| m.member_id)
                .collect();
            relations.push(RawRelation {
                osm_id: relation.id(),
                tags,
                member_way_ids,
            });
        }
    })?;
    Ok(relations)
}

/// Assembles member ways into one continuous point chain.
///
/// Greedy chain building: start from the longest way, then repeatedly extend
/// either end of the line with an unused way whose endpoint matches the
/// line's head or tail (reversing it when needed). Returns `None` when the
/// ways cannot form a single continuous line (leftover ways, missing
/// coordinates, or no shared endpoints).
fn assemble_line(ways: &[Vec<i64>], coords: &HashMap<i64, (f64, f64)>) -> Option<Vec<(f64, f64)>> {
    // Resolve each way to its points; ways with missing coordinates are unusable.
    let way_points: Option<Vec<Vec<(f64, f64)>>> = ways
        .iter()
        .map(|refs| {
            refs.iter()
                .map(|id| coords.get(id).copied())
                .collect::<Option<Vec<_>>>()
        })
        .collect();
    let way_points = way_points?;
    if way_points.is_empty() {
        return None;
    }
    let usable: Vec<&Vec<(f64, f64)>> = way_points.iter().filter(|w| w.len() >= 2).collect();
    if usable.len() != way_points.len() {
        return None;
    }

    let mut remaining: Vec<bool> = vec![true; way_points.len()];
    let anchor = (0..way_points.len())
        .max_by_key(|&i| way_points[i].len())
        .unwrap_or(0);
    if way_points[anchor].len() < 2 {
        return None;
    }
    remaining[anchor] = false;
    let mut line: Vec<(f64, f64)> = way_points[anchor].clone();

    loop {
        let head = line[0];
        let tail = *line.last().expect("anchor has at least two points");
        // (way, reversed, matched at head) — the orientation is chosen so the
        // candidate's matched end touches the line end it extends.
        let mut pick: Option<(usize, bool, bool)> = None;
        for (i, w) in way_points.iter().enumerate() {
            if !remaining[i] {
                continue;
            }
            if w[0] == head {
                pick = Some((i, true, true)); // reversed ends at head
                break;
            }
            if *w.last().unwrap() == head {
                pick = Some((i, false, true)); // already ends at head
                break;
            }
            if w[0] == tail {
                pick = Some((i, false, false)); // starts at tail
                break;
            }
            if *w.last().unwrap() == tail {
                pick = Some((i, true, false)); // reversed starts at tail
                break;
            }
        }
        match pick {
            None => break,
            Some((i, reversed, at_head)) => {
                remaining[i] = false;
                let mut w = way_points[i].clone();
                if reversed {
                    w.reverse();
                }
                if at_head {
                    // w ends at head == line[0]: prepend without duplicating.
                    let mut new_line = w[..w.len() - 1].to_vec();
                    new_line.extend_from_slice(&line);
                    line = new_line;
                } else {
                    // w starts at tail == line.last: append without duplicating.
                    line.extend_from_slice(&w[1..]);
                }
            }
        }
    }

    if remaining.iter().any(|r| *r) {
        return None; // leftover ways: not one continuous line
    }
    Some(line)
}

/// A route is a loop when the assembled line's first and last points are the
/// same node (within half a meter, to absorb float noise).
fn is_loop(points: &[(f64, f64)]) -> bool {
    if points.len() < 2 {
        return false;
    }
    let a = Point::new(points[0].1, points[0].0);
    let b = Point::new(points.last().unwrap().1, points.last().unwrap().0);
    Haversine.distance(a, b) < 0.5
}

/// Writes the SQLite catalog to `output` (via a temp file in the same
/// directory, renamed atomically on success).
fn write_database(output: &Path, input: &Path, routes: &[CatalogRoute]) -> CatalogResult<()> {
    let out_dir = output.parent().unwrap_or_else(|| Path::new("."));
    std::fs::create_dir_all(out_dir)?;
    let tmp: PathBuf = out_dir.join(format!(
        ".{}.tmp-{}",
        output
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("catalog.sqlite"),
        std::process::id()
    ));
    // Any failure removes the partial temp file.
    let result = write_database_at(&tmp, input, routes);
    match result {
        Ok(()) => {
            std::fs::rename(&tmp, output)?;
            Ok(())
        }
        Err(e) => {
            let _ = std::fs::remove_file(&tmp);
            Err(e)
        }
    }
}

fn write_database_at(path: &Path, input: &Path, routes: &[CatalogRoute]) -> CatalogResult<()> {
    let conn = Connection::open(path)?;
    let tx = conn.unchecked_transaction()?;

    conn.execute_batch(
        "CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);
         CREATE TABLE routes (
           id INTEGER PRIMARY KEY,
           osm_id INTEGER NOT NULL, name TEXT, ref TEXT,
           distance_m REAL NOT NULL, is_loop INTEGER NOT NULL,
           min_lat REAL NOT NULL, max_lat REAL NOT NULL, min_lon REAL NOT NULL, max_lon REAL NOT NULL,
           tags_json TEXT NOT NULL,
           geometry BLOB NOT NULL
         );
         CREATE INDEX idx_routes_osm_id ON routes (osm_id);
         CREATE VIRTUAL TABLE route_rtree USING rtree(id, min_lat, max_lat, min_lon, max_lon);",
    )?;

    let built_at = chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Secs, true);
    let source = input.display().to_string();
    conn.execute(
        "INSERT INTO meta (key, value) VALUES ('schema_version', ?1), ('built_at', ?2), ('source', ?3)",
        rusqlite::params![CATALOG_SCHEMA_VERSION, built_at, source],
    )?;

    let mut insert_route = conn.prepare_cached(
        "INSERT INTO routes (
            osm_id, name, ref, distance_m, is_loop,
            min_lat, max_lat, min_lon, max_lon, tags_json, geometry
         ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
    )?;
    let mut insert_rtree = conn.prepare_cached(
        "INSERT INTO route_rtree (id, min_lat, max_lat, min_lon, max_lon) VALUES (?1, ?2, ?3, ?4, ?5)",
    )?;

    for route in routes {
        let tags_json = tags_to_json(&route.tags)?;
        let geometry = encode_geometry(&route.points);
        let (min_lat, max_lat, min_lon, max_lon) = bbox(&route.points);
        let id = insert_route.insert(rusqlite::params![
            route.osm_id,
            route.name,
            route.ref_,
            route.distance_m,
            route.is_loop as i64,
            min_lat,
            max_lat,
            min_lon,
            max_lon,
            tags_json,
            geometry,
        ])?;
        insert_rtree.execute(rusqlite::params![id, min_lat, max_lat, min_lon, max_lon])?;
    }

    tx.commit()?;
    conn.execute_batch("VACUUM")?;
    Ok(())
}

/// Serializes relation tags to a JSON object (the app reads these for the
/// trail detail screen).
fn tags_to_json(tags: &[(String, String)]) -> CatalogResult<String> {
    let mut map = serde_json::Map::new();
    for (k, v) in tags {
        map.insert(k.clone(), serde_json::Value::String(v.clone()));
    }
    Ok(serde_json::Value::Object(map).to_string())
}

fn bbox(points: &[(f64, f64)]) -> (f64, f64, f64, f64) {
    let mut min_lat = f64::INFINITY;
    let mut max_lat = f64::NEG_INFINITY;
    let mut min_lon = f64::INFINITY;
    let mut max_lon = f64::NEG_INFINITY;
    for &(lat, lon) in points {
        min_lat = min_lat.min(lat);
        max_lat = max_lat.max(lat);
        min_lon = min_lon.min(lon);
        max_lon = max_lon.max(lon);
    }
    (min_lat, max_lat, min_lon, max_lon)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn geometry_round_trip() {
        let points = vec![(45.5, 10.25), (45.51, 10.26), (45.52, 10.24)];
        let blob = encode_geometry(&points);
        assert_eq!(blob.len(), 4 + 3 * 16);
        assert_eq!(decode_geometry(&blob).unwrap(), points);
        assert_eq!(decode_geometry(&blob[..10]), None);
        assert_eq!(decode_geometry(&[]), None);
        assert_eq!(
            decode_geometry(&[0, 0, 0, 0]).unwrap(),
            Vec::<(f64, f64)>::new()
        );
    }

    #[test]
    fn haversine_length_known_distance() {
        // One degree of latitude at the equator is about 111.2 km.
        let pts = vec![(0.0, 0.0), (1.0, 0.0)];
        let d = haversine_length(&pts);
        assert!((111_195.0..=111_200.0).contains(&d), "got {d}");
    }

    #[test]
    fn loop_detection() {
        let closed = vec![(45.0, 10.0), (45.01, 10.0), (45.0, 10.0)];
        assert!(is_loop(&closed));
        let open = vec![(45.0, 10.0), (45.01, 10.0), (45.02, 10.0)];
        assert!(!is_loop(&open));
    }
}

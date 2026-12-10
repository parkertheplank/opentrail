//! Offline trail catalog: OSM PBF → SQLite database for the Flutter app.
//!
//! One `*.osm.pbf` region extract becomes a `catalog.sqlite` with every named
//! hiking route relation (OSM `route=hiking|footway|walking`), its geometry,
//! computed haversine distance, bbox, and full tags. The app queries routes by
//! bounding box through the `route_rtree` table and decodes the `geometry`
//! blob with [`decode_geometry`].
//!
//! Each route relation is treated as an **undirected graph** of its member
//! ways, joined at shared endpoint nodes. Ways missing from the extract are
//! simply absent (the route is no longer rejected as a whole), and a way with
//! a node that has no coordinates is split at that node. The graph is split at
//! every node whose degree is not 2, so the result is a set of non-branching
//! polylines. Each polyline is emitted as its own row, longest first, and rows
//! of the same route share one `osm_id` and carry a `segment_no`
//! (`0` = longest polyline, `1`, `2`, ...). `is_loop` is per polyline, so a
//! route with alternates or side trails yields several rows. Relation members
//! that are themselves hiking route relations (super-routes) are resolved
//! recursively, up to a bounded nesting depth.
//!
//! Schema contract (the Flutter side is written against it — do not change
//! without bumping `schema_version`):
//!
//! ```sql
//! CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);
//! -- 'schema_version' = "2", 'built_at' = RFC 3339, 'source' = input file path
//!
//! CREATE TABLE routes (
//!   id INTEGER PRIMARY KEY,
//!   osm_id INTEGER NOT NULL,
//!   segment_no INTEGER NOT NULL,          -- 0 for the longest polyline of a route
//!   name TEXT, ref TEXT,
//!   distance_m REAL NOT NULL, is_loop INTEGER NOT NULL,
//!   min_lat REAL NOT NULL, max_lat REAL NOT NULL, min_lon REAL NOT NULL, max_lon REAL NOT NULL,
//!   tags_json TEXT NOT NULL,
//!   geometry BLOB NOT NULL
//! );
//! CREATE INDEX idx_routes_osm_id ON routes (osm_id);
//! CREATE VIRTUAL TABLE route_rtree USING rtree(id, min_lat, max_lat, min_lon, max_lon);
//! ```
//!
//! A polyline that crosses the antimeridian has `min_lon > max_lon` in
//! `routes` (the true wrapped bounds). Its R-tree entry needs special care:
//! SQLite R-tree tables enforce a **unique** `id`, so the review's "two
//! R-tree rows for the same id" is not expressible with the contract's
//! `USING rtree` table (and a second row under a different id would be
//! dropped by the app's `routes.id = route_rtree.id` join). Instead the
//! crossing polyline gets **one** R-tree row spanning the full longitude
//! range, `(min_lat, max_lat, -180.0, 180.0)`, so a bounding-box query on
//! either side of the antimeridian finds it; the exact wrapped bounds stay in
//! `routes`, where `min_lon > max_lon` signals the crossing.
//!
//! `geometry` is a little-endian blob: `u32` point count followed by that many
//! `f64 lat, f64 lon` pairs (raw OSM coordinates; longitudes stay wrapped to
//! [-180, 180] even across the antimeridian).

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

use geo::{Distance, Haversine, Point};
use rusqlite::Connection;

/// Version stored in `meta.schema_version`. Bump when the schema changes.
pub const CATALOG_SCHEMA_VERSION: &str = "2";

/// OSM `route=*` values that describe a hiking/walking route relation.
pub const HIKING_ROUTE_VALUES: &[&str] = &["hiking", "footway", "walking"];

/// Maximum nesting depth when resolving super-routes (a route relation that
/// includes another route relation as a member). Guards against cyclic or
/// pathologically nested relation membership.
pub const MAX_ROUTE_NESTING: usize = 8;

/// One assembled route polyline, ready for insertion.
#[derive(Debug, Clone)]
pub struct CatalogRoute {
    pub osm_id: i64,
    /// `0` for the longest polyline of the route, then `1`, `2`, ... by
    /// decreasing length.
    pub segment_no: u32,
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
    /// Rows (polylines) written to the catalog.
    pub routes_written: usize,
    /// Relations for which no geometry could be assembled at all (every
    /// member way missing from the extract, or no coordinates at all).
    pub skipped_unassemblable: usize,
    /// Polylines shorter than the configured minimum distance.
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
    if points.len() < 2 {
        return 0.0;
    }
    let mut total = 0.0;
    for pair in points.windows(2) {
        let a = Point::new(pair[0].1, pair[0].0);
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
    member_relation_ids: Vec<i64>,
}

/// Streams an OSM PBF extract into a trail-catalog SQLite file.
///
/// Three passes keep memory bounded (mirroring `otg_build::build_otg_from_pbf`):
/// relations, then member ways, then node coordinates. The passes cannot be
/// merged: which ways and nodes are needed is only known once the relations
/// have been read, and PBF files store nodes before ways, so a two-pass design
/// would have to buffer every way's node refs or every node coordinate of the
/// whole extract. The database is written to a temp file next to `output` and
/// renamed atomically on success.
pub fn build_catalog(
    input: &Path,
    output: &Path,
    min_distance_m: f64,
    bbox: Option<opentrail_core::BoundingBox>,
) -> CatalogResult<CatalogStats> {
    let relations = collect_relations(input)?;
    let stats_start = CatalogStats {
        relations_total: relations.len(),
        ..CatalogStats::default()
    };

    // Resolve super-routes: expand relation members (recursively, bounded
    // depth) into a flat, de-duplicated list of member way ids per route.
    let by_id: HashMap<i64, usize> = relations
        .iter()
        .enumerate()
        .map(|(i, r)| (r.osm_id, i))
        .collect();
    let resolved: Vec<Vec<i64>> = relations
        .iter()
        .enumerate()
        .map(|(i, _)| resolved_way_ids(&relations, &by_id, i))
        .collect();

    // Pass 2: member ways of every route, plus the node ids they use.
    let wanted_ways: HashSet<i64> = resolved.iter().flatten().copied().collect();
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
    for (i, relation) in relations.iter().enumerate() {
        // Ways missing from the extract are simply absent; what remains is
        // split into non-branching polylines.
        let way_refs: Vec<Vec<i64>> = resolved[i]
            .iter()
            .filter_map(|id| way_nodes.get(id).cloned())
            .collect();
        let mut polylines = split_into_polylines(&way_refs, &coords);
        if polylines.is_empty() {
            stats.skipped_unassemblable += 1;
            continue;
        }
        // Keep only polylines that pass the minimum distance, longest first.
        polylines.sort_by(|a, b| {
            haversine_length(b)
                .partial_cmp(&haversine_length(a))
                .unwrap_or(std::cmp::Ordering::Equal)
        });
        let mut segment_no = 0u32;
        for points in polylines {
            let distance_m = haversine_length(&points);
            if distance_m < min_distance_m {
                stats.skipped_too_short += 1;
                continue;
            }
            if let Some(bbox) = bbox {
                let intersects = points
                    .iter()
                    .any(|&(lat, lon)| bbox.contains(opentrail_core::Coord { lat, lon }))
                    || polyline_crosses_bbox(&points, bbox);
                if !intersects {
                    continue;
                }
            }
            let name = tag(&relation.tags, "name").map(str::to_owned);
            let ref_ = tag(&relation.tags, "ref").map(str::to_owned);
            routes.push(CatalogRoute {
                osm_id: relation.osm_id,
                segment_no,
                name,
                ref_,
                distance_m,
                is_loop: is_loop(&points),
                points,
                tags: relation.tags.clone(),
            });
            segment_no += 1;
        }
    }
    stats.routes_written = routes.len();

    write_database(output, input, &routes)?;
    Ok(stats)
}

fn tag<'a>(tags: &'a [(String, String)], key: &str) -> Option<&'a str> {
    tags.iter().find(|(k, _)| k == key).map(|(_, v)| v.as_str())
}

/// Collects hiking route relations (pass 1), including their relation members
/// so super-routes can be resolved later.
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
            let mut member_way_ids = Vec::new();
            let mut member_relation_ids = Vec::new();
            for member in relation.members() {
                match member.member_type {
                    osmpbf::elements::RelMemberType::Way => member_way_ids.push(member.member_id),
                    osmpbf::elements::RelMemberType::Relation => {
                        member_relation_ids.push(member.member_id)
                    }
                    _ => {}
                }
            }
            relations.push(RawRelation {
                osm_id: relation.id(),
                tags,
                member_way_ids,
                member_relation_ids,
            });
        }
    })?;
    Ok(relations)
}

/// Flattens one route relation's membership into a de-duplicated list of way
/// ids, expanding relation members that are themselves hiking route relations
/// (super-routes) recursively up to [`MAX_ROUTE_NESTING`].
///
/// Relation members that are not hiking routes themselves (or are missing
/// from the extract) contribute nothing. Cycles and repeated membership are
/// guarded by visited sets.
fn resolved_way_ids(
    relations: &[RawRelation],
    by_id: &HashMap<i64, usize>,
    root: usize,
) -> Vec<i64> {
    let mut out = Vec::new();
    let mut seen_ways: HashSet<i64> = HashSet::new();
    let mut visited_relations: HashSet<i64> = HashSet::new();
    expand_relation_members(
        relations,
        by_id,
        root,
        0,
        &mut seen_ways,
        &mut visited_relations,
        &mut out,
    );
    out
}

fn expand_relation_members(
    relations: &[RawRelation],
    by_id: &HashMap<i64, usize>,
    index: usize,
    depth: usize,
    seen_ways: &mut HashSet<i64>,
    visited_relations: &mut HashSet<i64>,
    out: &mut Vec<i64>,
) {
    if depth > MAX_ROUTE_NESTING || !visited_relations.insert(relations[index].osm_id) {
        return;
    }
    for &way in &relations[index].member_way_ids {
        if seen_ways.insert(way) {
            out.push(way);
        }
    }
    for &relation in &relations[index].member_relation_ids {
        if let Some(&child) = by_id.get(&relation) {
            expand_relation_members(
                relations,
                by_id,
                child,
                depth + 1,
                seen_ways,
                visited_relations,
                out,
            );
        }
    }
}

/// Splits a route's member ways into non-branching polylines.
///
/// The member ways form an undirected graph joined at shared nodes: every
/// consecutive node pair within a way is an edge (counted with multiplicity,
/// so parallel ways both contribute). Ways missing from the extract are
/// already absent from `way_refs`; a way whose node has no coordinates is
/// simply split at that node (edges touching it are dropped). The graph is
/// then split at every node whose degree is not 2, yielding one polyline per
/// chain between junctions/dead-ends plus one closed polyline per pure cycle.
fn split_into_polylines(
    way_refs: &[Vec<i64>],
    coords: &HashMap<i64, (f64, f64)>,
) -> Vec<Vec<(f64, f64)>> {
    // Intern node ids that have coordinates; collect edges.
    let mut node_index: HashMap<i64, u32> = HashMap::new();
    let mut node_points: Vec<(f64, f64)> = Vec::new();
    let mut edges: Vec<(u32, u32)> = Vec::new();
    for refs in way_refs {
        let mut prev: Option<u32> = None;
        for &id in refs {
            let Some(&(lat, lon)) = coords.get(&id) else {
                // No coordinates for this node: split the way here.
                prev = None;
                continue;
            };
            let next = node_points.len() as u32;
            let cur = match node_index.entry(id) {
                std::collections::hash_map::Entry::Vacant(entry) => {
                    node_points.push((lat, lon));
                    entry.insert(next);
                    next
                }
                std::collections::hash_map::Entry::Occupied(entry) => *entry.get(),
            };
            if let Some(p) = prev {
                if p != cur {
                    edges.push((p, cur));
                }
            }
            prev = Some(cur);
        }
    }
    if edges.is_empty() {
        return Vec::new();
    }

    // Node degrees (a self-loop edge contributes 2 to its node) and adjacency
    // lists of (edge index, other endpoint).
    let n = node_points.len();
    let mut degree = vec![0u32; n];
    let mut adj: Vec<Vec<(u32, u32)>> = vec![Vec::new(); n];
    for (i, &(a, b)) in edges.iter().enumerate() {
        degree[a as usize] += 1;
        degree[b as usize] += 1;
        adj[a as usize].push((i as u32, b));
        adj[b as usize].push((i as u32, a));
    }

    let mut visited_edges = vec![false; edges.len()];
    let mut chains: Vec<(Vec<u32>, bool)> = Vec::new(); // (node indices, closed cycle)

    // Phase 1: start a chain at every node with degree != 2, once per incident
    // edge, and follow it through degree-2 nodes until a junction, a dead end,
    // or an already-consumed edge.
    for start in 0..n {
        if degree[start] == 2 {
            continue;
        }
        for &(first_edge, first) in &adj[start] {
            if visited_edges[first_edge as usize] {
                continue;
            }
            visited_edges[first_edge as usize] = true;
            let mut chain = vec![start as u32, first];
            let mut prev_edge = first_edge;
            let mut cur = first;
            while degree[cur as usize] == 2 {
                let next = adj[cur as usize]
                    .iter()
                    .copied()
                    .find(|&(edge, _)| edge != prev_edge && !visited_edges[edge as usize]);
                match next {
                    Some((edge, node)) => {
                        visited_edges[edge as usize] = true;
                        chain.push(node);
                        prev_edge = edge;
                        cur = node;
                    }
                    None => break,
                }
            }
            chains.push((chain, false));
        }
    }

    // Phase 2: everything left is a pure cycle of degree-2 nodes (e.g. a
    // closed loop way or a ring route without junctions).
    for (i, &(start, first)) in edges.iter().enumerate() {
        if visited_edges[i] {
            continue;
        }
        visited_edges[i] = true;
        let mut chain = vec![start, first];
        let mut prev_edge = i as u32;
        let mut cur = first;
        while cur != start {
            let next = adj[cur as usize]
                .iter()
                .copied()
                .find(|&(edge, _)| edge != prev_edge && !visited_edges[edge as usize]);
            match next {
                Some((edge, node)) => {
                    visited_edges[edge as usize] = true;
                    chain.push(node);
                    prev_edge = edge;
                    cur = node;
                }
                None => break, // defensive: malformed graph; emit what we have
            }
        }
        chains.push((chain, true));
    }

    chains
        .into_iter()
        .map(|(chain, _)| chain.into_iter().map(|i| node_points[i as usize]).collect())
        .collect()
}

/// A polyline is a loop when its first and last points are the same node
/// (within half a meter, to absorb float noise).
/// Conservative bbox intersection: true if any segment's bounding box intersects `bbox`.
/// Used alongside point-in-bbox to keep whole polylines that cross the box.
fn polyline_crosses_bbox(points: &[(f64, f64)], bbox: opentrail_core::BoundingBox) -> bool {
    for pair in points.windows(2) {
        let (a_lat, a_lon) = pair[0];
        let (b_lat, b_lon) = pair[1];
        let min_lat = a_lat.min(b_lat);
        let max_lat = a_lat.max(b_lat);
        let min_lon = a_lon.min(b_lon);
        let max_lon = a_lon.max(b_lon);
        let intersects = !(max_lat < bbox.min_lat
            || min_lat > bbox.max_lat
            || max_lon < bbox.min_lon
            || min_lon > bbox.max_lon);
        if intersects {
            return true;
        }
    }
    false
}

fn is_loop(points: &[(f64, f64)]) -> bool {
    if points.len() < 2 {
        return false;
    }
    let a = Point::new(points[0].1, points[0].0);
    let b = Point::new(points.last().unwrap().1, points.last().unwrap().0);
    Haversine.distance(a, b) < 0.5
}

/// Wraps a longitude into `[-180, 180)`.
fn wrap_lon(lon: f64) -> f64 {
    let mut v = (lon + 180.0) % 360.0;
    if v < 0.0 {
        v += 360.0;
    }
    v - 180.0
}

/// Bounding box of a polyline, plus whether it crosses the antimeridian.
///
/// Returns `(min_lat, max_lat, min_lon, max_lon, crosses)`. For a crossing
/// polyline the longitude bounds are computed on the unwrapped (continuous)
/// coordinates and then wrapped back, so `min_lon > max_lon` signals the
/// crossing; the R-tree side is handled by writing two rows (see the module
/// docs).
fn polyline_bounds(points: &[(f64, f64)]) -> (f64, f64, f64, f64, bool) {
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
    // Detect an antimeridian crossing: a longitude step larger than half the
    // globe between consecutive points.
    let mut crosses = false;
    if points.len() >= 2 {
        let mut unwrapped_min = f64::INFINITY;
        let mut unwrapped_max = f64::NEG_INFINITY;
        let mut acc = points[0].1;
        unwrapped_min = unwrapped_min.min(acc);
        unwrapped_max = unwrapped_max.max(acc);
        for pair in points.windows(2) {
            let mut d = pair[1].1 - pair[0].1;
            if d > 180.0 {
                d -= 360.0;
                crosses = true;
            } else if d < -180.0 {
                d += 360.0;
                crosses = true;
            }
            acc += d;
            unwrapped_min = unwrapped_min.min(acc);
            unwrapped_max = unwrapped_max.max(acc);
        }
        if crosses {
            min_lon = wrap_lon(unwrapped_min);
            max_lon = wrap_lon(unwrapped_max);
        }
    }
    (min_lat, max_lat, min_lon, max_lon, crosses)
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
           osm_id INTEGER NOT NULL,
           segment_no INTEGER NOT NULL,
           name TEXT, ref TEXT,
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
            osm_id, segment_no, name, ref, distance_m, is_loop,
            min_lat, max_lat, min_lon, max_lon, tags_json, geometry
         ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)",
    )?;
    let mut insert_rtree = conn.prepare_cached(
        "INSERT INTO route_rtree (id, min_lat, max_lat, min_lon, max_lon) VALUES (?1, ?2, ?3, ?4, ?5)",
    )?;

    for route in routes {
        let tags_json = tags_to_json(&route.tags)?;
        let geometry = encode_geometry(&route.points);
        let (min_lat, max_lat, min_lon, max_lon, crosses) = polyline_bounds(&route.points);
        let id = insert_route.insert(rusqlite::params![
            route.osm_id,
            route.segment_no,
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
        // A polyline that crosses the antimeridian cannot be represented by a
        // single wrapped rectangle (and the R-tree forbids two rows with the
        // same id): span the full longitude range so bbox queries on either
        // side of the antimeridian still find the route.
        if crosses {
            insert_rtree.execute(rusqlite::params![id, min_lat, max_lat, -180.0, 180.0])?;
        } else {
            insert_rtree.execute(rusqlite::params![id, min_lat, max_lat, min_lon, max_lon])?;
        }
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

    /// A (lat, lon) map literal, keyed by node id.
    fn coords(pairs: &[(i64, f64, f64)]) -> HashMap<i64, (f64, f64)> {
        pairs
            .iter()
            .map(|&(id, lat, lon)| (id, (lat, lon)))
            .collect()
    }

    #[test]
    fn splitting_simple_chain() {
        // Two ways sharing node 2: one continuous line.
        let c = coords(&[(1, 45.0, 10.0), (2, 45.0, 10.01), (3, 45.0, 10.02)]);
        let ways = vec![vec![1, 2], vec![2, 3]];
        let lines = split_into_polylines(&ways, &c);
        assert_eq!(lines.len(), 1);
        assert_eq!(lines[0], vec![(45.0, 10.0), (45.0, 10.01), (45.0, 10.02)]);
    }

    #[test]
    fn splitting_at_branch_node() {
        // A T junction at node 2: chains are separated at the junction, so
        // every incident branch becomes its own polyline.
        let c = coords(&[
            (1, 45.0, 10.0),
            (2, 45.0, 10.01),
            (3, 45.0, 10.02),
            (4, 45.01, 10.01),
        ]);
        let ways = vec![vec![1, 2, 3], vec![2, 4]];
        let lines = split_into_polylines(&ways, &c);
        assert_eq!(lines.len(), 3, "one polyline per branch of the junction");
        assert!(lines.iter().all(|l| l.len() == 2));
    }

    #[test]
    fn splitting_missing_way_and_missing_node() {
        // Way 999 is missing from the extract; way [2,50,3] has a node (50)
        // with no coordinates and contributes nothing (the split leaves no
        // two consecutive coordinate-bearing nodes).
        let c = coords(&[(1, 45.0, 10.0), (2, 45.0, 10.01), (3, 45.0, 10.02)]);
        let ways = vec![vec![1, 2], vec![999, 4], vec![2, 50, 3]];
        let lines = split_into_polylines(&ways, &c);
        assert_eq!(lines, vec![vec![(45.0, 10.0), (45.0, 10.01)]]);
    }

    #[test]
    fn splitting_closed_ring() {
        // A triangle way closes on itself: one loop polyline.
        let c = coords(&[(1, 45.0, 10.0), (2, 45.001, 10.0), (3, 45.0, 10.001)]);
        let ways = vec![vec![1, 2, 3, 1]];
        let lines = split_into_polylines(&ways, &c);
        assert_eq!(lines.len(), 1);
        assert_eq!(lines[0].first(), lines[0].last());
        assert!(is_loop(&lines[0]));
    }

    #[test]
    fn antimeridian_bounds_wrap() {
        // Eastbound crossing: 179.5 -> 180 -> -179.5 (unwrapped 180.5).
        let pts = vec![(45.0, 179.5), (45.0, 180.0), (45.001, -179.5)];
        let (min_lat, max_lat, min_lon, max_lon, crosses) = polyline_bounds(&pts);
        assert!(crosses);
        assert_eq!((min_lat, max_lat), (45.0, 45.001));
        assert!(min_lon > max_lon, "wrapped bounds: {min_lon} > {max_lon}");
        assert!((min_lon - 179.5).abs() < 1e-9);
        assert!((max_lon + 179.5).abs() < 1e-9);
    }

    #[test]
    fn antimeridian_bounds_westbound() {
        // Westbound crossing: -179.5 -> -180 -> 179.5.
        let pts = vec![(45.0, -179.5), (45.0, -180.0), (45.001, 179.5)];
        let (min_lon, max_lon, crosses) = {
            let (_, _, mn, mx, c) = polyline_bounds(&pts);
            (mn, mx, c)
        };
        assert!(crosses);
        assert!(min_lon > max_lon);
        assert!((min_lon - 179.5).abs() < 1e-9);
        assert!((max_lon + 179.5).abs() < 1e-9);
    }

    #[test]
    fn normal_bounds_no_cross() {
        let pts = vec![(45.0, 10.0), (45.001, 10.5), (45.002, 11.0)];
        let (_, _, min_lon, max_lon, crosses) = polyline_bounds(&pts);
        assert!(!crosses);
        assert!(min_lon < max_lon);
        assert!((min_lon - 10.0).abs() < 1e-9);
        assert!((max_lon - 11.0).abs() < 1e-9);
    }
}

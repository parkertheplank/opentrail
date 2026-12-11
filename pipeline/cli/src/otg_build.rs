//! Building `.otg` trail graphs from OpenStreetMap PBF extracts.

use std::collections::{HashMap, HashSet};
use std::path::Path;

use opentrail_core::{SacScale, Surface, TrailEdge, TrailGraph, TrailNode};

/// OSM `highway` values treated as walkable trail network for the offline
/// router. (Excludes `foot=no`/`access=private|no` ways via [`is_walkable_way`].)
pub const WALKABLE_HIGHWAYS: &[&str] = &[
    "path",
    "footway",
    "track",
    "bridleway",
    "cycleway",
    "steps",
    "pedestrian",
    "service",
];

/// One walkable OSM way, reduced to what the trail graph needs.
#[derive(Debug, Clone, PartialEq)]
pub struct WayInfo {
    pub refs: Vec<i64>,
    pub surface: Surface,
    pub sac_scale: SacScale,
}

/// Decides whether an OSM way belongs in the walkable trail graph.
///
/// Rules: `highway` must be one of [`WALKABLE_HIGHWAYS`] and the way must not
/// be `access=private|no` or `foot=no|private`.
pub fn is_walkable_way<'a, I>(tags: I) -> bool
where
    I: IntoIterator<Item = (&'a str, &'a str)>,
{
    let mut highway: Option<&str> = None;
    let mut blocked = false;
    for (key, value) in tags {
        match key {
            "highway" => highway = Some(value),
            "access" if value == "private" || value == "no" => blocked = true,
            "foot" if value == "no" || value == "private" => blocked = true,
            _ => {}
        }
    }
    matches!(highway, Some(h) if WALKABLE_HIGHWAYS.contains(&h)) && !blocked
}

/// Maps an OSM `surface` tag value to a [`Surface`] class.
pub fn map_surface(surface: Option<&str>) -> Surface {
    match surface {
        Some("paved")
        | Some("asphalt")
        | Some("concrete")
        | Some("concrete:plates")
        | Some("paving_stones") => Surface::Paved,
        Some("gravel") | Some("fine_gravel") | Some("compacted") | Some("pebblestone") => {
            Surface::Gravel
        }
        Some("ground") | Some("dirt") | Some("earth") | Some("mud") | Some("grass")
        | Some("unpaved") => Surface::Dirt,
        Some("rock") | Some("scree") | Some("boulder") | Some("rocky") => Surface::Rocky,
        _ => Surface::Unknown,
    }
}

/// Maps an OSM `sac_scale` tag value (`1`..`6`) to a [`SacScale`].
pub fn map_sac_scale(sac: Option<&str>) -> SacScale {
    match sac {
        Some("1") | Some("hiking") => SacScale::T1Hiking,
        Some("2") | Some("mountain_hiking") => SacScale::T2MountainHiking,
        Some("3") | Some("demanding_mountain_hiking") => SacScale::T3Demanding,
        Some("4") | Some("alpine_hiking") => SacScale::T4Alpine,
        Some("5") | Some("demanding_alpine_hiking") => SacScale::T5DemandingAlpine,
        Some("6") | Some("difficult_alpine_hiking") => SacScale::T6DifficultAlpine,
        _ => SacScale::Unknown,
    }
}

/// Streams an OSM PBF extract into a routing-ready [`TrailGraph`].
///
/// Two passes over the file keep memory bounded: pass 1 collects walkable
/// ways and the node ids they reference; pass 2 collects coordinates for only
/// those nodes.
///
/// Elevation is NOT populated yet: graph nodes carry `ele_m = NaN` and edge
/// gain/loss stays 0 until the DEM stage of the pipeline is wired in (see the
/// note on `TrailNode.id` below for the other pending format change).
pub fn build_otg_from_pbf(
    path: &Path,
    bbox: Option<opentrail_core::BoundingBox>,
) -> Result<TrailGraph, Box<dyn std::error::Error>> {
    use osmpbf::{Element, ElementReader};

    // Pass 1: walkable ways + referenced node ids.
    let reader = ElementReader::from_path(path)?;
    let mut ways: Vec<WayInfo> = Vec::new();
    let mut needed: HashSet<i64> = HashSet::new();
    reader.for_each(|element| {
        if let Element::Way(way) = element {
            let tags: Vec<(&str, &str)> = way.tags().collect();
            if is_walkable_way(tags.iter().copied()) {
                let refs: Vec<i64> = way.refs().collect();
                if refs.len() >= 2 {
                    let surface =
                        map_surface(tags.iter().find(|(k, _)| *k == "surface").map(|(_, v)| *v));
                    let sac_scale = map_sac_scale(
                        tags.iter()
                            .find(|(k, _)| *k == "sac_scale")
                            .map(|(_, v)| *v),
                    );
                    needed.extend(refs.iter().copied());
                    ways.push(WayInfo {
                        refs,
                        surface,
                        sac_scale,
                    });
                }
            }
        }
    })?;

    // Pass 2: coordinates for referenced nodes only.
    let reader = ElementReader::from_path(path)?;
    let mut coords: HashMap<i64, (f64, f64)> = HashMap::with_capacity(needed.len());
    reader.for_each(|element| match element {
        Element::Node(node) => {
            let id = node.id();
            if needed.contains(&id) {
                coords.insert(id, (node.lat(), node.lon()));
            }
        }
        Element::DenseNode(node) => {
            let id = node.id();
            if needed.contains(&id) {
                coords.insert(id, (node.lat(), node.lon()));
            }
        }
        _ => {}
    })?;

    let way_intersects_bbox = |way: &WayInfo, bbox: opentrail_core::BoundingBox| -> bool {
        let mut min_lat = f64::INFINITY;
        let mut max_lat = f64::NEG_INFINITY;
        let mut min_lon = f64::INFINITY;
        let mut max_lon = f64::NEG_INFINITY;
        let mut any = false;
        for &r in &way.refs {
            if let Some(&(lat, lon)) = coords.get(&r) {
                any = true;
                min_lat = min_lat.min(lat);
                max_lat = max_lat.max(lat);
                min_lon = min_lon.min(lon);
                max_lon = max_lon.max(lon);
                // Fast path: a node inside bbox means the way intersects.
                if bbox.contains(opentrail_core::Coord { lat, lon }) {
                    return true;
                }
            }
        }
        if !any {
            return false;
        }
        // Conservative: keep whole way when its node-bounds intersect the bbox.
        // This also catches segments crossing the box without a node inside.
        !(max_lat < bbox.min_lat
            || min_lat > bbox.max_lat
            || max_lon < bbox.min_lon
            || min_lon > bbox.max_lon)
    };

    // Assemble edges from consecutive way-node pairs with known coordinates.
    struct RawEdge {
        a: i64,
        b: i64,
        distance_m: f32,
        surface: Surface,
        sac_scale: SacScale,
    }
    let mut raw_edges: Vec<RawEdge> = Vec::new();
    let mut used: HashSet<i64> = HashSet::new();
    for way in &ways {
        if let Some(bbox) = bbox {
            if !way_intersects_bbox(way, bbox) {
                continue;
            }
        }
        for pair in way.refs.windows(2) {
            let (a, b) = (pair[0], pair[1]);
            if a == b {
                continue; // degenerate self-pair (e.g. closed-loop ways)
            }
            let (Some(&(lat_a, lon_a)), Some(&(lat_b, lon_b))) = (coords.get(&a), coords.get(&b))
            else {
                continue; // node missing from extract or unindexed
            };
            let distance = opentrail_core::Coord {
                lat: lat_a,
                lon: lon_a,
            }
            .distance_m(opentrail_core::Coord {
                lat: lat_b,
                lon: lon_b,
            });
            used.insert(a);
            used.insert(b);
            raw_edges.push(RawEdge {
                a,
                b,
                distance_m: (distance.max(0.01)) as f32,
                surface: way.surface,
                sac_scale: way.sac_scale,
            });
        }
    }

    // Index only nodes that participate in at least one edge.
    let mut osm_ids: Vec<i64> = used.into_iter().collect();
    osm_ids.sort_unstable();
    let mut id_to_index: HashMap<i64, u32> = HashMap::with_capacity(osm_ids.len());
    let mut nodes: Vec<TrailNode> = Vec::with_capacity(osm_ids.len());
    for (index, osm_id) in osm_ids.iter().enumerate() {
        id_to_index.insert(*osm_id, index as u32);
        let (lat, lon) = coords[osm_id];
        nodes.push(TrailNode {
            // NOTE: TrailNode.id is u32; modern OSM ids exceed that range, so
            // Phase 0 uses the graph index as the stable id. Widen the field
            // (or add an osm_id table) when device-side graph updates land.
            // Elevation (ele_m) is left NaN; gain/loss stay 0 — elevation is
            // not populated yet (see the build_otg_from_pbf doc comment).
            id: index as u32,
            lat,
            lon,
            ele_m: f32::NAN,
        });
    }

    let edges: Vec<TrailEdge> = raw_edges
        .into_iter()
        .map(|e| TrailEdge {
            from: id_to_index[&e.a],
            to: id_to_index[&e.b],
            distance_m: e.distance_m,
            gain_m: 0.0,
            loss_m: 0.0,
            surface: e.surface,
            sac_scale: e.sac_scale,
        })
        .collect();

    TrailGraph::new(nodes, edges).map_err(Into::into)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tags<'a>(pairs: &[(&'a str, &'a str)]) -> Vec<(&'a str, &'a str)> {
        pairs.to_vec()
    }
    #[test]
    fn walkable_highway_tag_matching() {
        assert!(is_walkable_way(tags(&[("highway", "path")])));
        assert!(is_walkable_way(tags(&[
            ("highway", "footway"),
            ("name", "Ridge Trail")
        ])));
        assert!(is_walkable_way(tags(&[("highway", "steps")])));
        assert!(is_walkable_way(tags(&[
            ("highway", "service"),
            ("service", "trail")
        ])));
        assert!(!is_walkable_way(tags(&[("highway", "motorway")])));
        assert!(!is_walkable_way(tags(&[("name", "Ridge Trail")])));
    }

    #[test]
    fn access_restrictions_exclude_ways() {
        assert!(!is_walkable_way(tags(&[
            ("highway", "path"),
            ("access", "private")
        ])));
        assert!(!is_walkable_way(tags(&[
            ("highway", "footway"),
            ("access", "no")
        ])));
        // Other access values stay walkable.
        assert!(is_walkable_way(tags(&[
            ("highway", "path"),
            ("access", "permissive")
        ])));
        assert!(is_walkable_way(tags(&[
            ("highway", "track"),
            ("motor_vehicle", "private")
        ])));
    }

    #[test]
    fn foot_restrictions_exclude_ways() {
        assert!(!is_walkable_way(tags(&[
            ("highway", "footway"),
            ("foot", "no")
        ])));
        assert!(!is_walkable_way(tags(&[
            ("highway", "path"),
            ("foot", "private")
        ])));
        // Explicit foot=yes overrides nothing else but stays walkable.
        assert!(is_walkable_way(tags(&[
            ("highway", "path"),
            ("foot", "yes")
        ])));
    }

    #[test]
    fn surface_mapping() {
        assert_eq!(map_surface(Some("asphalt")), Surface::Paved);
        assert_eq!(map_surface(Some("paving_stones")), Surface::Paved);
        assert_eq!(map_surface(Some("fine_gravel")), Surface::Gravel);
        assert_eq!(map_surface(Some("ground")), Surface::Dirt);
        assert_eq!(map_surface(Some("scree")), Surface::Rocky);
        assert_eq!(map_surface(Some("woodchips")), Surface::Unknown);
        assert_eq!(map_surface(None), Surface::Unknown);
    }

    #[test]
    fn sac_scale_mapping() {
        assert_eq!(map_sac_scale(Some("1")), SacScale::T1Hiking);
        assert_eq!(
            map_sac_scale(Some("mountain_hiking")),
            SacScale::T2MountainHiking
        );
        assert_eq!(map_sac_scale(Some("4")), SacScale::T4Alpine);
        assert_eq!(map_sac_scale(Some("7")), SacScale::Unknown);
        assert_eq!(map_sac_scale(None), SacScale::Unknown);
    }
}

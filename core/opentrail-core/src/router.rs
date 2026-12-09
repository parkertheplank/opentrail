//! Offline trail-graph snapping and routing.
//!
//! The user-facing entry point is the [`TrailRouter`] trait, which is
//! deliberately narrow so a future [`FastPathsRouter`] replacement (e.g. a
//! Valhalla-backed router if multi-modal routing is ever needed) can drop in
//! without touching the app layer.
//!
//! The trail graph itself is stored in the `.otg` ("OpenTrail Graph") binary
//! format: a self-describing, little-endian, length-framed container holding
//! nodes `(id, lat, lon, ele_m)` and undirected edges
//! `(from, to, distance_m, gain_m, loss_m, surface, sac_scale)`.
//!
//! [`FastPathsRouter`] snaps arbitrary coordinates to the nearest graph node
//! with an R*-tree (`rstar`) and computes shortest paths with contraction
//! hierarchies (`fast_paths`), weighting edges by the requested
//! [`RoutingProfile`] (hiking / backpacking / trail running).

use std::collections::HashMap;
use std::io::Read;
use std::sync::Mutex;

use fast_paths::FastGraph;
use rstar::{PointDistance, RTree, RTreeObject, AABB};
use serde::{Deserialize, Serialize};
use thiserror::Error;

/// A geographic coordinate in WGS84 degrees.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct Coord {
    pub lat: f64,
    pub lon: f64,
}

impl Coord {
    /// Great-circle distance to `other` in meters (haversine).
    pub fn distance_m(self, other: Coord) -> f64 {
        use geo::{Distance, Haversine, Point};
        Haversine.distance(
            Point::new(self.lon, self.lat),
            Point::new(other.lon, other.lat),
        )
    }

    /// True for finite, in-range coordinates.
    pub fn is_valid(self) -> bool {
        self.lat.is_finite()
            && self.lon.is_finite()
            && self.lat.abs() <= 90.0
            && self.lon.abs() <= 180.0
    }
}

impl From<(f64, f64)> for Coord {
    fn from(v: (f64, f64)) -> Self {
        Coord { lat: v.0, lon: v.1 }
    }
}

/// A closed geographic bounding box in degrees.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct BoundingBox {
    pub min_lat: f64,
    pub min_lon: f64,
    pub max_lat: f64,
    pub max_lon: f64,
}

impl BoundingBox {
    /// Smallest box covering every coordinate in `coords`. Returns `None` when
    /// the slice is empty.
    pub fn from_coords(coords: &[Coord]) -> Option<BoundingBox> {
        let mut iter = coords.iter().copied();
        let first = iter.next()?;
        let mut bbox = BoundingBox {
            min_lat: first.lat,
            min_lon: first.lon,
            max_lat: first.lat,
            max_lon: first.lon,
        };
        for c in iter {
            bbox.min_lat = bbox.min_lat.min(c.lat);
            bbox.min_lon = bbox.min_lon.min(c.lon);
            bbox.max_lat = bbox.max_lat.max(c.lat);
            bbox.max_lon = bbox.max_lon.max(c.lon);
        }
        Some(bbox)
    }

    pub fn contains(&self, c: Coord) -> bool {
        c.lat >= self.min_lat
            && c.lat <= self.max_lat
            && c.lon >= self.min_lon
            && c.lon <= self.max_lon
    }
}

/// Trail surface class, encoded as one byte in `.otg`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[repr(u8)]
pub enum Surface {
    Unknown = 0,
    Paved = 1,
    Gravel = 2,
    Dirt = 3,
    Rocky = 4,
}

impl Surface {
    pub fn from_u8(v: u8) -> Surface {
        match v {
            1 => Surface::Paved,
            2 => Surface::Gravel,
            3 => Surface::Dirt,
            4 => Surface::Rocky,
            _ => Surface::Unknown,
        }
    }
}

/// SAC (Swiss Alpine Club) hiking scale, encoded as one byte in `.otg`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[repr(u8)]
pub enum SacScale {
    Unknown = 0,
    /// T1: well-marked hiking trails.
    T1Hiking = 1,
    /// T2: mountain hiking, may require sure footing.
    T2MountainHiking = 2,
    /// T3: demanding mountain hiking, hands may be needed.
    T3Demanding = 3,
    /// T4: alpine terrain hiking, hands required.
    T4Alpine = 4,
    /// T5: demanding alpine terrain.
    T5DemandingAlpine = 5,
    /// T6: difficult alpine terrain.
    T6DifficultAlpine = 6,
}

impl SacScale {
    pub fn from_u8(v: u8) -> SacScale {
        match v {
            1 => SacScale::T1Hiking,
            2 => SacScale::T2MountainHiking,
            3 => SacScale::T3Demanding,
            4 => SacScale::T4Alpine,
            5 => SacScale::T5DemandingAlpine,
            6 => SacScale::T6DifficultAlpine,
            _ => SacScale::Unknown,
        }
    }
}

/// Routing style used to weight trail edges.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum RoutingProfile {
    /// Day hiking: moderate penalties for rough surfaces, exposure and grade.
    Hiking,
    /// Overnight travel with a load: strong penalties for high SAC scale and
    /// sustained steep grades.
    Backpacking,
    /// Trail running: tolerates grade, dislikes rough surfaces less than
    /// backpacking but more than hiking.
    TrailRunning,
}

impl RoutingProfile {
    /// Relative cost multiplier for a surface under this profile.
    pub fn surface_factor(self, s: Surface) -> f64 {
        match (self, s) {
            (_, Surface::Paved) => 1.0,
            (_, Surface::Gravel) => 1.1,
            (RoutingProfile::Hiking, Surface::Dirt) => 1.2,
            (RoutingProfile::Hiking, Surface::Rocky) => 1.5,
            (RoutingProfile::Backpacking, Surface::Dirt) => 1.2,
            (RoutingProfile::Backpacking, Surface::Rocky) => 1.6,
            (RoutingProfile::TrailRunning, Surface::Dirt) => 1.1,
            (RoutingProfile::TrailRunning, Surface::Rocky) => 1.3,
            _ => 1.3,
        }
    }

    /// Relative cost multiplier for a SAC scale under this profile.
    pub fn sac_factor(self, s: SacScale) -> f64 {
        let level = match s {
            // Untagged ways carry no SAC information; treating them as
            // neutral (1.0) keeps them comparable to tagged T1 trails
            // instead of silently penalizing every unmapped path.
            SacScale::Unknown => 1.0,
            SacScale::T1Hiking => 1.0,
            SacScale::T2MountainHiking => 1.3,
            SacScale::T3Demanding => 1.8,
            SacScale::T4Alpine => 3.0,
            SacScale::T5DemandingAlpine => 6.0,
            SacScale::T6DifficultAlpine => 12.0,
        };
        let sensitivity = match self {
            RoutingProfile::Hiking => 1.0,
            RoutingProfile::Backpacking => 1.7,
            RoutingProfile::TrailRunning => 0.8,
        };
        // Blend toward 1.0 so that low sensitivity still penalizes T4+.
        1.0 + sensitivity * (level - 1.0)
    }

    /// Extra multiplier per unit of uphill grade (rise/run).
    pub fn grade_sensitivity(self) -> f64 {
        match self {
            RoutingProfile::Hiking => 0.4,
            RoutingProfile::Backpacking => 0.6,
            RoutingProfile::TrailRunning => 0.25,
        }
    }
}

/// A node in the trail graph.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct TrailNode {
    /// Stable node id (OSM node id, when the graph was built from OSM).
    pub id: u32,
    pub lat: f64,
    pub lon: f64,
    /// Elevation in meters; `f32::NAN` when unknown (no DEM applied yet).
    pub ele_m: f32,
}

impl TrailNode {
    pub fn coord(&self) -> Coord {
        Coord {
            lat: self.lat,
            lon: self.lon,
        }
    }
}

/// A directed representation of an undirected trail segment.
///
/// Edges in a [`TrailGraph`] are undirected: routers expand both directions.
/// `gain_m`/`loss_m` are the elevation change traveling `from` -> `to`.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct TrailEdge {
    pub from: u32,
    pub to: u32,
    pub distance_m: f32,
    pub gain_m: f32,
    pub loss_m: f32,
    pub surface: Surface,
    pub sac_scale: SacScale,
}

/// A routing-ready trail graph with a bounding box.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TrailGraph {
    nodes: Vec<TrailNode>,
    edges: Vec<TrailEdge>,
    bbox: BoundingBox,
}

/// Errors returned by graph handling and routing.
#[derive(Debug, Error)]
pub enum RouterError {
    #[error("no trail node within {max_distance_m:.1} m of ({lat:.5}, {lon:.5})")]
    SnapFailed {
        lat: f64,
        lon: f64,
        max_distance_m: f64,
    },
    #[error("no connected route between nodes {from} and {to}")]
    NoRoute { from: u32, to: u32 },
    #[error("invalid trail graph: {0}")]
    InvalidGraph(String),
    #[error("corrupt .otg data: {0}")]
    CorruptOtg(String),
}

impl TrailGraph {
    /// Builds a graph, validating that edge indices are in range, no node is
    /// isolated, and no edge is self-referential. This is a required invariant
    /// for contraction-hierarchy routing.
    pub fn new(nodes: Vec<TrailNode>, edges: Vec<TrailEdge>) -> Result<TrailGraph, RouterError> {
        let mut has_edge = vec![false; nodes.len()];
        for e in &edges {
            if e.from as usize >= nodes.len() || e.to as usize >= nodes.len() {
                return Err(RouterError::InvalidGraph(format!(
                    "edge {}->{} references node outside 0..{}",
                    e.from,
                    e.to,
                    nodes.len()
                )));
            }
            if e.from == e.to {
                return Err(RouterError::InvalidGraph(format!(
                    "self-edge at node {}",
                    e.from
                )));
            }
            if e.distance_m <= 0.0 || !e.distance_m.is_finite() {
                return Err(RouterError::InvalidGraph(format!(
                    "edge {}->{} has non-positive distance",
                    e.from, e.to
                )));
            }
            has_edge[e.from as usize] = true;
            has_edge[e.to as usize] = true;
        }
        if let Some(idx) = has_edge.iter().position(|used| !used) {
            return Err(RouterError::InvalidGraph(format!(
                "node {idx} is not part of any edge (isolated nodes are rejected)"
            )));
        }
        let coords: Vec<Coord> = nodes.iter().map(|n| n.coord()).collect();
        let bbox = BoundingBox::from_coords(&coords)
            .ok_or_else(|| RouterError::InvalidGraph("graph has no nodes".into()))?;
        Ok(TrailGraph { nodes, edges, bbox })
    }

    pub fn nodes(&self) -> &[TrailNode] {
        &self.nodes
    }

    pub fn edges(&self) -> &[TrailEdge] {
        &self.edges
    }

    /// Node count.
    pub fn node_count(&self) -> usize {
        self.nodes.len()
    }

    /// Edge count.
    pub fn edge_count(&self) -> usize {
        self.edges.len()
    }

    /// Geographic bounding box of the graph.
    pub fn bbox(&self) -> BoundingBox {
        self.bbox
    }

    /// Labels every node with the identifier of its undirected connected
    /// component, found by iterative depth-first search.
    ///
    /// Returns one label per node; node `i` belongs to component
    /// `labels[i]`. Labels are assigned `0..` in order of first discovery and
    /// are only meaningful relative to this graph. Runs in O(nodes + edges)
    /// and stays iterative, so it is safe on graphs with several hundred
    /// thousand nodes.
    pub fn component_labels(&self) -> Vec<u32> {
        let n = self.nodes.len();
        let mut adjacency: Vec<Vec<u32>> = vec![Vec::new(); n];
        for e in &self.edges {
            adjacency[e.from as usize].push(e.to);
            adjacency[e.to as usize].push(e.from);
        }
        let mut labels = vec![u32::MAX; n];
        let mut next_label: u32 = 0;
        for start in 0..n {
            if labels[start] != u32::MAX {
                continue;
            }
            let label = next_label;
            next_label += 1;
            labels[start] = label;
            let mut stack: Vec<usize> = vec![start];
            while let Some(node) = stack.pop() {
                for &neighbor in &adjacency[node] {
                    let neighbor = neighbor as usize;
                    if labels[neighbor] == u32::MAX {
                        labels[neighbor] = label;
                        stack.push(neighbor);
                    }
                }
            }
        }
        labels
    }

    /// Removes undirected connected components with fewer than `min_nodes`
    /// from the graph and returns the pruned copy.
    ///
    /// This is deliberately a copy rather than an in-place operation: a
    /// `TrailGraph` is freely shared (serialized to `.otg`, wrapped in
    /// routers, cloned for different profiles), and an in-place version would
    /// silently invalidate R-trees and contraction caches built over the old
    /// node indexing. Callers reassign:
    /// `let graph = graph.prune_small_islands(16);`.
    ///
    /// The largest component is always kept, even when it is smaller than
    /// `min_nodes`, so the result is never empty and a heavily fragmented
    /// graph degrades to its biggest component instead of to nothing. Runs in
    /// O(nodes + edges) with two depth-first passes, safe for graphs of
    /// several hundred thousand nodes.
    ///
    /// Note that kept nodes retain their original [`TrailNode::id`] (the
    /// stable OSM id): after pruning, `node.id` is deliberately *not* the
    /// node's index in the pruned graph — the index is the position in
    /// `nodes()`, while `id` preserves provenance.
    pub fn prune_small_islands(&self, min_nodes: usize) -> TrailGraph {
        let labels = self.component_labels();
        let component_count = labels.iter().copied().max().map_or(0, |m| m + 1) as usize;
        let mut sizes = vec![0usize; component_count];
        for &label in &labels {
            sizes[label as usize] += 1;
        }
        // Largest component (lowest label wins a tie) is never pruned.
        let main_component = (0..component_count)
            .max_by_key(|&c| (sizes[c], std::cmp::Reverse(c)))
            .unwrap_or(0);

        let mut index_map: Vec<Option<u32>> = Vec::with_capacity(self.nodes.len());
        let mut kept_nodes: Vec<TrailNode> = Vec::new();
        for (idx, &label) in labels.iter().enumerate() {
            if sizes[label as usize] >= min_nodes || label as usize == main_component {
                index_map.push(Some(kept_nodes.len() as u32));
                kept_nodes.push(self.nodes[idx]);
            } else {
                index_map.push(None);
            }
        }
        let kept_edges: Vec<TrailEdge> = self
            .edges
            .iter()
            .filter_map(|e| {
                let from = index_map[e.from as usize]?;
                let to = index_map[e.to as usize]?;
                Some(TrailEdge { from, to, ..*e })
            })
            .collect();
        // Cannot fail: every kept component has at least two nodes joined by
        // an edge (single-node components are already rejected by
        // `TrailGraph::new`), so no kept node is isolated.
        TrailGraph::new(kept_nodes, kept_edges).expect("pruned graph is still valid")
    }

    /// Serializes the graph in the `.otg` binary format.
    ///
    /// Layout (all integers little-endian):
    /// `b"OTG1"` | u32 version | u32 node_count | nodes... | u32 edge_count | edges...
    /// node  = u32 id, f64 lat, f64 lon, f32 ele_m
    /// edge  = u32 from, u32 to, f32 distance_m, f32 gain_m, f32 loss_m,
    ///         u8 surface, u8 sac_scale, 2 bytes padding
    pub fn serialize_otg(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(12 + self.nodes.len() * 24 + self.edges.len() * 24);
        out.extend_from_slice(OTG_MAGIC);
        out.extend_from_slice(&OTG_VERSION.to_le_bytes());
        out.extend_from_slice(&(self.nodes.len() as u32).to_le_bytes());
        for n in &self.nodes {
            out.extend_from_slice(&n.id.to_le_bytes());
            out.extend_from_slice(&n.lat.to_le_bytes());
            out.extend_from_slice(&n.lon.to_le_bytes());
            out.extend_from_slice(&n.ele_m.to_le_bytes());
        }
        out.extend_from_slice(&(self.edges.len() as u32).to_le_bytes());
        for e in &self.edges {
            out.extend_from_slice(&e.from.to_le_bytes());
            out.extend_from_slice(&e.to.to_le_bytes());
            out.extend_from_slice(&e.distance_m.to_le_bytes());
            out.extend_from_slice(&e.gain_m.to_le_bytes());
            out.extend_from_slice(&e.loss_m.to_le_bytes());
            out.push(e.surface as u8);
            out.push(e.sac_scale as u8);
            out.push(0);
            out.push(0);
        }
        out
    }

    /// Parses `.otg` bytes produced by [`TrailGraph::serialize_otg`].
    /// Rejects bad magic, unknown versions, truncated data, and trailing bytes.
    pub fn deserialize_otg(bytes: &[u8]) -> Result<TrailGraph, RouterError> {
        let mut cur = std::io::Cursor::new(bytes);
        let mut magic = [0u8; 4];
        cur.read_exact(&mut magic)
            .map_err(|_| RouterError::CorruptOtg("truncated magic".into()))?;
        if &magic != OTG_MAGIC {
            return Err(RouterError::CorruptOtg("bad magic, expected OTG1".into()));
        }
        let version = read_u32(&mut cur)?;
        if version != OTG_VERSION {
            return Err(RouterError::CorruptOtg(format!(
                "unsupported .otg version {version}"
            )));
        }
        let node_count = read_u32(&mut cur)? as usize;
        if node_count == 0 {
            return Err(RouterError::CorruptOtg("zero nodes".into()));
        }
        // A node record is 24 bytes (u32 id, f64 lat, f64 lon, f32 ele_m).
        // Refuse counts whose records cannot possibly fit in the remaining
        // bytes before allocating, so a corrupt count cannot request an
        // enormous (aborting) allocation.
        let remaining = bytes.len() - cur.position() as usize;
        if u64::from(node_count as u32) * NODE_RECORD_SIZE > remaining as u64 {
            return Err(RouterError::CorruptOtg(
                "node count exceeds the bytes available".into(),
            ));
        }
        let mut nodes = Vec::with_capacity(node_count);
        for i in 0..node_count {
            let id = read_u32(&mut cur)?;
            let lat = read_f64(&mut cur)?;
            let lon = read_f64(&mut cur)?;
            let ele = read_f32(&mut cur)?;
            if !lat.is_finite() || !lon.is_finite() {
                return Err(RouterError::CorruptOtg(format!(
                    "node {i} has non-finite position"
                )));
            }
            nodes.push(TrailNode {
                id,
                lat,
                lon,
                ele_m: ele,
            });
        }
        let edge_count = read_u32(&mut cur)? as usize;
        // An edge record is 24 bytes (u32 from, u32 to, 3 x f32, u8 surface,
        // u8 sac_scale, 2 padding). Same pre-allocation check as for nodes.
        let remaining = bytes.len() - cur.position() as usize;
        if u64::from(edge_count as u32) * EDGE_RECORD_SIZE > remaining as u64 {
            return Err(RouterError::CorruptOtg(
                "edge count exceeds the bytes available".into(),
            ));
        }
        let mut edges = Vec::with_capacity(edge_count);
        for _ in 0..edge_count {
            let from = read_u32(&mut cur)?;
            let to = read_u32(&mut cur)?;
            let distance = read_f32(&mut cur)?;
            let gain = read_f32(&mut cur)?;
            let loss = read_f32(&mut cur)?;
            let mut tail = [0u8; 4]; // surface, sac_scale, 2 padding bytes
            cur.read_exact(&mut tail)
                .map_err(|_| RouterError::CorruptOtg("truncated edge".into()))?;
            let surface = Surface::from_u8(tail[0]);
            let sac = SacScale::from_u8(tail[1]);
            edges.push(TrailEdge {
                from,
                to,
                distance_m: distance,
                gain_m: gain,
                loss_m: loss,
                surface,
                sac_scale: sac,
            });
        }
        if (cur.position() as usize) != bytes.len() {
            return Err(RouterError::CorruptOtg(
                "trailing bytes after edge table".into(),
            ));
        }
        TrailGraph::new(nodes, edges)
    }
}

fn read_u32(cur: &mut std::io::Cursor<&[u8]>) -> Result<u32, RouterError> {
    let mut b = [0u8; 4];
    cur.read_exact(&mut b)
        .map_err(|_| RouterError::CorruptOtg("truncated integer".into()))?;
    Ok(u32::from_le_bytes(b))
}

fn read_f32(cur: &mut std::io::Cursor<&[u8]>) -> Result<f32, RouterError> {
    let mut b = [0u8; 4];
    cur.read_exact(&mut b)
        .map_err(|_| RouterError::CorruptOtg("truncated float".into()))?;
    Ok(f32::from_le_bytes(b))
}

fn read_f64(cur: &mut std::io::Cursor<&[u8]>) -> Result<f64, RouterError> {
    let mut b = [0u8; 8];
    cur.read_exact(&mut b)
        .map_err(|_| RouterError::CorruptOtg("truncated float".into()))?;
    Ok(f64::from_le_bytes(b))
}

/// Magic bytes of the `.otg` container.
pub const OTG_MAGIC: &[u8; 4] = b"OTG1";
/// Current `.otg` format version.
pub const OTG_VERSION: u32 = 1;

/// Size of one node record in the `.otg` binary layout.
const NODE_RECORD_SIZE: u64 = 24;
/// Size of one edge record in the `.otg` binary layout.
const EDGE_RECORD_SIZE: u64 = 24;

/// A coordinate snapped onto the trail graph.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct SnappedPoint {
    /// Graph node the coordinate was snapped to.
    pub node: u32,
    /// Position of that node.
    pub coord: Coord,
    /// Original query coordinate.
    pub original: Coord,
    /// Distance from the original coordinate to the snapped node, in meters.
    pub distance_m: f64,
}

/// A computed route over the trail graph.
///
/// Elevation accounting: per-leg and total gain/loss are `NaN` when they are
/// **unknown** — that is, when the node elevations along a leg are missing
/// (`ele_m = NaN`, as in Phase 1 `.otg` files that have not had a DEM fused
/// in) and the traversed edge declares no gain/loss of its own. `NaN` is used
/// rather than `0.0` so a genuinely unknown total is never confused with a
/// verified-flat route; the value passes through flat FFI structs unchanged.
#[derive(Debug, Clone, PartialEq)]
pub struct SnappedRoute {
    pub from: SnappedPoint,
    pub to: SnappedPoint,
    /// Node indices along the route, including endpoints.
    pub nodes: Vec<u32>,
    /// Coordinates of [`SnappedRoute::nodes`].
    pub coords: Vec<Coord>,
    /// Per-leg distance in meters; entry `i` covers
    /// `nodes[i] -> nodes[i + 1]`, so this has `nodes.len() - 1` entries.
    pub leg_distance_m: Vec<f64>,
    /// Per-leg uphill gain in meters (parallel to
    /// [`SnappedRoute::leg_distance_m`]). `NaN` when unknown.
    pub leg_gain_m: Vec<f64>,
    /// Per-leg downhill loss in meters (parallel to
    /// [`SnappedRoute::leg_distance_m`]). `NaN` when unknown.
    pub leg_loss_m: Vec<f64>,
    /// Total route length in meters (haversine over consecutive nodes).
    pub distance_m: f64,
    /// Total uphill gain in meters; `NaN` when any leg's gain is unknown.
    pub gain_m: f64,
    /// Total downhill loss in meters; `NaN` when any leg's loss is unknown.
    pub loss_m: f64,
    pub profile: RoutingProfile,
}

/// Swappable routing interface.
///
/// Implemented today by [`FastPathsRouter`]; the interface is intentionally
/// small so a future `ValhallaRouter` (or any other engine) can be dropped in
/// without touching callers.
pub trait TrailRouter {
    /// Snaps `coord` to a trail-graph node within `max_distance_m`.
    ///
    /// Snapping is connectivity-aware: candidates are considered from nearest
    /// to farthest, and the first candidate that lies in the largest connected
    /// component of the graph wins, so isolated trail fragments do not
    /// swallow snaps that a connected trail could serve. When no
    /// main-component node is within range, the nearest in-range candidate is
    /// used as a fallback; when nothing is in range, this fails with
    /// [`RouterError::SnapFailed`].
    fn snap_point(&self, coord: Coord, max_distance_m: f64) -> Result<SnappedPoint, RouterError>;

    /// Routes between two arbitrary coordinates using `profile` to weight
    /// trail segments. Endpoints are snapped with a generous internal limit
    /// (see the implementation's documented snap distance).
    fn route_between(
        &self,
        from: Coord,
        to: Coord,
        profile: RoutingProfile,
    ) -> Result<SnappedRoute, RouterError>;

    /// Geographic bounds covered by the underlying graph.
    fn bounds(&self) -> BoundingBox;
}

/// R*-tree object wrapping a trail node for nearest-neighbor snapping.
struct SnapNode {
    index: u32,
    coord: Coord,
}

impl RTreeObject for SnapNode {
    type Envelope = AABB<[f64; 2]>;

    fn envelope(&self) -> Self::Envelope {
        AABB::from_corners(
            [self.coord.lon, self.coord.lat],
            [self.coord.lon, self.coord.lat],
        )
    }
}

impl PointDistance for SnapNode {
    fn distance_2(&self, point: &[f64; 2]) -> f64 {
        let dlon = point[0] - self.coord.lon;
        let dlat = point[1] - self.coord.lat;
        dlon * dlon + dlat * dlat
    }
}

/// Trail router backed by `rstar` (snapping) and `fast_paths`
/// (contraction hierarchies).
///
/// Contraction hierarchies are prepared lazily per [`RoutingProfile`] the
/// first time a route is computed with that profile, then cached. The cache
/// is a mutex-guarded map so [`TrailRouter`] can be implemented on `&self`;
/// routing runs against the *borrowed* prepared graph, never a clone.
pub struct FastPathsRouter {
    graph: TrailGraph,
    rtree: RTree<SnapNode>,
    /// Maps each ordered node pair `(from, to)` to the indices of every
    /// graph edge that can be traversed `from -> to`: edges stored
    /// `from -> to` (forward) and edges stored `to -> from` (reverse). Used
    /// for gain/loss lookup along routed legs; see [`SnappedRoute`].
    edge_lookup: HashMap<(u32, u32), Vec<usize>>,
    /// Connected-component label per node index (see
    /// [`TrailGraph::component_labels`]).
    component_of: Vec<u32>,
    /// Label of the largest connected component.
    main_component: u32,
    /// Contraction hierarchies, prepared lazily per [`RoutingProfile`] and
    /// cached. Routing runs against the *borrowed* prepared graph inside
    /// this mutex — no clone per call.
    prepared: Mutex<HashMap<RoutingProfile, FastGraph>>,
}

impl FastPathsRouter {
    /// Largest distance allowed when snapping route endpoints, in meters.
    pub const ROUTE_SNAP_MAX_M: f64 = 500.0;

    /// Builds a router over `graph` and prepares the R*-tree.
    ///
    /// Connected components are labeled once here (O(nodes + edges)) so that
    /// snapping can avoid tiny disconnected trail fragments; see
    /// [`FastPathsRouter::snap_point`].
    pub fn new(graph: TrailGraph) -> FastPathsRouter {
        let mut edge_lookup: HashMap<(u32, u32), Vec<usize>> =
            HashMap::with_capacity(graph.edges().len() * 2);
        for (i, e) in graph.edges().iter().enumerate() {
            // Both traversal directions of every edge are candidates for the
            // ordered pair, so parallel edges stay distinguishable and the
            // gain/loss lookup can pick the edge the hierarchy actually
            // routes over.
            edge_lookup.entry((e.from, e.to)).or_default().push(i);
            edge_lookup.entry((e.to, e.from)).or_default().push(i);
        }
        let rtree = RTree::bulk_load(
            graph
                .nodes()
                .iter()
                .enumerate()
                .map(|(index, n)| SnapNode {
                    index: index as u32,
                    coord: n.coord(),
                })
                .collect(),
        );
        let component_of = graph.component_labels();
        let component_count = component_of.iter().copied().max().map_or(0, |m| m + 1) as usize;
        let mut sizes = vec![0usize; component_count];
        for &label in &component_of {
            sizes[label as usize] += 1;
        }
        let main_component = (0..component_count)
            .max_by_key(|&c| (sizes[c], std::cmp::Reverse(c)))
            .unwrap_or(0) as u32;
        FastPathsRouter {
            component_of,
            main_component,
            graph,
            rtree,
            edge_lookup,
            prepared: Mutex::new(HashMap::new()),
        }
    }

    /// Builds and prepares a contraction hierarchy for `profile`.
    ///
    /// Parallel edges between the same node pair are deduplicated, keeping the
    /// cheapest weight, because `fast_paths` requires a simple graph.
    fn prepare_fast_graph(&self, profile: RoutingProfile) -> FastGraph {
        let mut input = fast_paths::InputGraph::new();
        let mut seen: HashMap<(u32, u32), u32> = HashMap::new();
        for e in self.graph.edges() {
            let weight = profile_edge_weight(profile, e);
            for (a, b) in [(e.from, e.to), (e.to, e.from)] {
                let key = (a, b);
                let best = seen.entry(key).or_insert(weight);
                if weight < *best {
                    *best = weight;
                }
            }
        }
        // Second pass: insert only edges that are the recorded cheapest for
        // their (from, to) pair, in graph order (deterministic).
        let mut inserted: HashMap<(u32, u32), ()> = HashMap::new();
        for e in self.graph.edges() {
            for (a, b) in [(e.from, e.to), (e.to, e.from)] {
                let key = (a, b);
                if inserted.contains_key(&key) {
                    continue;
                }
                let weight = profile_edge_weight(profile, e);
                if seen[&key] == weight {
                    input.add_edge(a as usize, b as usize, weight as usize);
                    inserted.insert(key, ());
                }
            }
        }
        input.freeze();
        fast_paths::prepare(&input)
    }

    /// Runs `f` against the prepared (and cached) contraction hierarchy for
    /// `profile`, without cloning the graph.
    ///
    /// The hierarchy is prepared on first use for the profile; preparation
    /// can take seconds on large graphs, so callers that must not block a
    /// shared lock (for example the FFI resource registry) acquire the
    /// resource handle first and release the registry before calling here.
    fn with_hierarchy<R>(&self, profile: RoutingProfile, f: impl FnOnce(&FastGraph) -> R) -> R {
        let mut cache = self.prepared.lock().unwrap_or_else(|e| e.into_inner());
        let hierarchy = cache
            .entry(profile)
            .or_insert_with(|| self.prepare_fast_graph(profile));
        f(hierarchy)
    }

    /// Declared gain/loss (in the traversal direction `a -> b`) of the graph
    /// edge the prepared hierarchy routes over between `a` and `b`, or
    /// `None` when the used edge declares no elevation change (its gain and
    /// loss are both zero, which is what Phase 1 `.otg` files carry when no
    /// DEM has been fused).
    ///
    /// `prepare_fast_graph` deduplicates parallel edges to one input edge per
    /// ordered pair, keeping the smallest [`profile_edge_weight`]; the same
    /// selection (first edge with the strictly smallest weight, in graph
    /// order) is repeated here so gain/loss come from the edge actually used.
    /// Traversing an edge against its stored direction swaps gain and loss.
    fn edge_gain_loss(&self, a: u32, b: u32, profile: RoutingProfile) -> Option<(f64, f64)> {
        let candidates = self.edge_lookup.get(&(a, b))?;
        let mut best: Option<(u32, usize)> = None;
        for &idx in candidates {
            let weight = profile_edge_weight(profile, &self.graph.edges()[idx]);
            if best.is_none_or(|(best_weight, _)| weight < best_weight) {
                best = Some((weight, idx));
            }
        }
        let (_, idx) = best?;
        let edge = &self.graph.edges()[idx];
        let (gain, loss) = (
            f64::from(edge.gain_m.max(0.0)),
            f64::from(edge.loss_m.max(0.0)),
        );
        if gain == 0.0 && loss == 0.0 {
            // The used edge declares no elevation change; with node
            // elevations unknown too, the leg's elevation change is unknown
            // rather than a verified flat 0/0.
            return None;
        }
        if edge.from == a {
            Some((gain, loss))
        } else {
            // The edge is stored `b -> a`; traversing it in reverse swaps
            // uphill and downhill.
            Some((loss, gain))
        }
    }
}

/// Edge weight (u32, `fast_paths` weight domain) for `edge` under `profile`.
///
/// `weight = distance_m * surface_factor * sac_factor * (1 + grade_sensitivity * grade)`
fn profile_edge_weight(profile: RoutingProfile, edge: &TrailEdge) -> u32 {
    let grade = if edge.distance_m > 0.0 {
        (edge.gain_m.max(0.0) as f64) / edge.distance_m as f64
    } else {
        0.0
    };
    let w = edge.distance_m as f64
        * profile.surface_factor(edge.surface)
        * profile.sac_factor(edge.sac_scale)
        * (1.0 + profile.grade_sensitivity() * grade);
    (w.max(1.0).min(f64::from(u32::MAX) - 1.0)) as u32
}

impl TrailRouter for FastPathsRouter {
    fn snap_point(&self, coord: Coord, max_distance_m: f64) -> Result<SnappedPoint, RouterError> {
        self.snap_point_with(coord, max_distance_m, SnapMode::PreferMainComponent)
    }

    fn route_between(
        &self,
        from: Coord,
        to: Coord,
        profile: RoutingProfile,
    ) -> Result<SnappedRoute, RouterError> {
        // First attempt: snap both endpoints to their genuinely nearest
        // nodes and route between them. This serves users standing on a
        // smaller (but still connected) trail network, which the
        // main-component preference below would steal from them.
        if let (Ok(start), Ok(end)) = (
            self.snap_point_with(from, Self::ROUTE_SNAP_MAX_M, SnapMode::Nearest),
            self.snap_point_with(to, Self::ROUTE_SNAP_MAX_M, SnapMode::Nearest),
        ) {
            match self.build_route(start, end, profile) {
                Ok(route) => return Ok(route),
                // The nearest-node endpoints are not connected (or one is an
                // orphaned fragment): retry with the main-component
                // preference so a tap near a tiny isolated fragment still
                // finds the connected network within range.
                Err(RouterError::NoRoute { .. }) => {}
                Err(e) => return Err(e),
            }
        }

        // Second attempt: prefer the largest connected component, falling
        // back to the nearest in-range candidate when no main-component node
        // is within range (regional graphs may contain more than one
        // disconnected network, and local endpoint-to-endpoint snapping
        // still works there).
        let start =
            self.snap_point_with(from, Self::ROUTE_SNAP_MAX_M, SnapMode::PreferMainComponent)?;
        let end =
            self.snap_point_with(to, Self::ROUTE_SNAP_MAX_M, SnapMode::PreferMainComponent)?;
        self.build_route(start, end, profile)
    }

    fn bounds(&self) -> BoundingBox {
        self.graph.bbox
    }
}

/// Snapping preference for [`FastPathsRouter::snap_point_with`].
#[derive(Debug, Clone, Copy, PartialEq)]
enum SnapMode {
    /// Snap to the nearest node in range, regardless of connectivity.
    Nearest,
    /// Snap to the nearest node of the largest connected component in range;
    /// fall back to the nearest node of any component when none qualifies.
    PreferMainComponent,
}

/// Approximate meters per degree of latitude (mean WGS84 meridian degree).
const M_PER_DEG_LAT: f64 = 111_320.0;

impl FastPathsRouter {
    /// Builds and routes over the path between two already-snapped endpoints.
    fn build_route(
        &self,
        start: SnappedPoint,
        end: SnappedPoint,
        profile: RoutingProfile,
    ) -> Result<SnappedRoute, RouterError> {
        if start.node == end.node {
            return Ok(SnappedRoute {
                from: start,
                to: end,
                nodes: vec![start.node],
                coords: vec![start.coord],
                leg_distance_m: Vec::new(),
                leg_gain_m: Vec::new(),
                leg_loss_m: Vec::new(),
                distance_m: 0.0,
                gain_m: 0.0,
                loss_m: 0.0,
                profile,
            });
        }

        // The path is computed against the borrowed prepared graph; nothing
        // is cloned per call (preparation itself happens once per profile).
        let path_nodes: Vec<u32> = self
            .with_hierarchy(profile, |hierarchy| {
                fast_paths::calc_path(hierarchy, start.node as usize, end.node as usize).map(
                    |path| {
                        path.get_nodes()
                            .iter()
                            .map(|&n| u32::try_from(n).unwrap_or(u32::MAX))
                            .collect()
                    },
                )
            })
            .ok_or(RouterError::NoRoute {
                from: start.node,
                to: end.node,
            })?;
        let nodes = self.graph.nodes();
        let mut coords: Vec<Coord> = Vec::with_capacity(path_nodes.len());
        let mut leg_distance_m: Vec<f64> = Vec::with_capacity(path_nodes.len().saturating_sub(1));
        let mut leg_gain_m: Vec<f64> = leg_distance_m.clone();
        let mut leg_loss_m: Vec<f64> = leg_distance_m.clone();
        let mut distance = 0.0;
        for (i, &idx) in path_nodes.iter().enumerate() {
            let coord = nodes[idx as usize].coord();
            if i > 0 {
                let leg = coords[i - 1].distance_m(coord);
                distance += leg;
                leg_distance_m.push(leg);
                let (leg_gain, leg_loss) =
                    elevation_change_for_leg(self, path_nodes[i - 1], idx, profile);
                leg_gain_m.push(leg_gain);
                leg_loss_m.push(leg_loss);
            }
            coords.push(coord);
        }
        // f64 addition propagates NaN: a single unknown leg makes the total
        // unknown, which is the intended fail-loud behavior.
        let gain = leg_gain_m.iter().copied().sum::<f64>();
        let loss = leg_loss_m.iter().copied().sum::<f64>();
        Ok(SnappedRoute {
            from: start,
            to: end,
            nodes: path_nodes,
            coords,
            leg_distance_m,
            leg_gain_m,
            leg_loss_m,
            distance_m: distance,
            gain_m: gain,
            loss_m: loss,
            profile,
        })
    }

    /// Conservative degree-space search window around `coord` that contains
    /// every node within `max_distance_m` great-circle meters.
    ///
    /// Latitude degrees shrink only toward the poles, so the latitude bound
    /// is simply `max_distance_m / M_PER_DEG_LAT`; longitude degrees shrink
    /// by `cos(lat)`, so the bound divides by the (clamped, hence never
    /// underestimated) cosine. Candidates in this window can still be
    /// farther than `max_distance_m` in metric distance (the window corner),
    /// so each candidate is re-checked in meters before acceptance; but no
    /// in-range candidate can lie outside the window.
    fn snap_window(coord: Coord, max_distance_m: f64) -> AABB<[f64; 2]> {
        let dlat = max_distance_m / M_PER_DEG_LAT;
        let cos = coord.lat.to_radians().cos().abs().max(0.01);
        let dlon = max_distance_m / (M_PER_DEG_LAT * cos);
        AABB::from_corners(
            [
                (coord.lon - dlon).max(-180.0),
                (coord.lat - dlat).max(-90.0),
            ],
            [(coord.lon + dlon).min(180.0), (coord.lat + dlat).min(90.0)],
        )
    }

    /// Snaps `coord` to the trail-graph node within `max_distance_m`,
    /// applying `mode`.
    ///
    /// The search is bounded in degrees (see
    /// [`FastPathsRouter::snap_window`]) and every candidate inside the
    /// window is compared in metric meters — the R*-tree orders candidates
    /// by *squared degrees*, which is not a metric ordering, so the earlier
    /// early-exit-on-metric-distance loop was unsound at high latitudes.
    fn snap_point_with(
        &self,
        coord: Coord,
        max_distance_m: f64,
        mode: SnapMode,
    ) -> Result<SnappedPoint, RouterError> {
        if !coord.is_valid() {
            return Err(RouterError::SnapFailed {
                lat: coord.lat,
                lon: coord.lon,
                max_distance_m,
            });
        }
        let window = Self::snap_window(coord, max_distance_m);
        let mut nearest: Option<SnappedPoint> = None;
        let mut nearest_main: Option<SnappedPoint> = None;
        for candidate in self.rtree.locate_in_envelope_intersecting(window) {
            let distance = candidate.coord.distance_m(coord);
            if distance > max_distance_m {
                continue;
            }
            let snapped = SnappedPoint {
                node: candidate.index,
                coord: candidate.coord,
                original: coord,
                distance_m: distance,
            };
            if nearest
                .as_ref()
                .is_none_or(|best| distance < best.distance_m)
            {
                nearest = Some(snapped);
            }
            if self.component_of[candidate.index as usize] == self.main_component
                && nearest_main
                    .as_ref()
                    .is_none_or(|best| distance < best.distance_m)
            {
                nearest_main = Some(snapped);
            }
        }
        match mode {
            SnapMode::Nearest => nearest.ok_or(RouterError::SnapFailed {
                lat: coord.lat,
                lon: coord.lon,
                max_distance_m,
            }),
            SnapMode::PreferMainComponent => {
                nearest_main.or(nearest).ok_or(RouterError::SnapFailed {
                    lat: coord.lat,
                    lon: coord.lon,
                    max_distance_m,
                })
            }
        }
    }
}

/// Gain/loss in meters for the leg `a -> b` of a routed path.
///
/// Node elevations are used when both endpoints of the leg have a finite
/// `ele_m`; otherwise the elevation-declared values of the edge the routing
/// hierarchy used are taken (swapped when the edge is traversed against its
/// stored direction). When neither source knows the elevation change, the
/// leg is reported as unknown (`NaN`) instead of a fake 0/0.
fn elevation_change_for_leg(
    router: &FastPathsRouter,
    a: u32,
    b: u32,
    profile: RoutingProfile,
) -> (f64, f64) {
    let nodes = router.graph.nodes();
    let ele_a = f64::from(nodes[a as usize].ele_m);
    let ele_b = f64::from(nodes[b as usize].ele_m);
    if ele_a.is_finite() && ele_b.is_finite() {
        let delta = ele_b - ele_a;
        if delta >= 0.0 {
            (delta, 0.0)
        } else {
            (0.0, -delta)
        }
    } else {
        router
            .edge_gain_loss(a, b, profile)
            .unwrap_or((f64::NAN, f64::NAN))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Synthetic multi-trail junction graph:
    ///
    /// Trail A (E-W):  0 -- 1 -- 2 -- 3 -- 4
    ///                              |
    /// Trail B (N-S):               5 -- 6
    ///
    /// Node 2 is the junction. Node indices equal trail-node ids.
    fn junction_graph() -> TrailGraph {
        let at = |lon: f64, lat: f64| TrailNode {
            id: 0,
            lat,
            lon,
            ele_m: f32::NAN,
        };
        let lat = 45.0;
        let nodes = vec![
            at(-0.004, lat), // 0
            at(-0.002, lat), // 1
            at(0.0, lat),    // 2 (junction)
            at(0.002, lat),  // 3
            at(0.004, lat),  // 4
            at(0.0, 44.998), // 5
            at(0.0, 45.002), // 6
        ];
        let edges = vec![
            edge(0, 1),
            edge(1, 2),
            edge(2, 3),
            edge(3, 4),
            edge(2, 5),
            edge(2, 6),
        ];
        TrailGraph::new(nodes, edges).expect("valid graph")
    }

    fn edge(from: u32, to: u32) -> TrailEdge {
        TrailEdge {
            from,
            to,
            distance_m: 150.0,
            gain_m: 0.0,
            loss_m: 0.0,
            surface: Surface::Dirt,
            sac_scale: SacScale::T1Hiking,
        }
    }

    fn coord(x: f64, y: f64) -> Coord {
        Coord { lat: y, lon: x }
    }

    #[test]
    fn serializes_and_round_trips_otg() {
        let graph = junction_graph();
        let bytes = graph.serialize_otg();
        assert_eq!(&bytes[..4], b"OTG1");
        let loaded = TrailGraph::deserialize_otg(&bytes).expect("deserialize");
        // Compare via re-serialization so NaN elevations compare bytewise.
        assert_eq!(loaded.serialize_otg(), bytes);
    }

    #[test]
    fn rejects_corrupt_otg() {
        let graph = junction_graph();
        let bytes = graph.serialize_otg();

        // Bad magic.
        let mut bad = bytes.clone();
        bad[0] = b'X';
        assert!(matches!(
            TrailGraph::deserialize_otg(&bad),
            Err(RouterError::CorruptOtg(_))
        ));

        // Truncated.
        assert!(TrailGraph::deserialize_otg(&bytes[..bytes.len() - 3]).is_err());

        // Trailing garbage.
        let mut extra = bytes.clone();
        extra.push(0xFF);
        assert!(TrailGraph::deserialize_otg(&extra).is_err());
    }

    #[test]
    fn rejects_isolated_nodes_and_bad_edges() {
        let nodes = vec![
            TrailNode {
                id: 0,
                lat: 45.0,
                lon: 0.0,
                ele_m: f32::NAN,
            },
            TrailNode {
                id: 1,
                lat: 45.001,
                lon: 0.0,
                ele_m: f32::NAN,
            },
            TrailNode {
                id: 2,
                lat: 45.002,
                lon: 0.0,
                ele_m: f32::NAN,
            },
        ];
        let edges = vec![edge(0, 1)];
        assert!(matches!(
            TrailGraph::new(nodes.clone(), edges),
            Err(RouterError::InvalidGraph(_))
        ));
        let edges = vec![edge(0, 7)];
        assert!(matches!(
            TrailGraph::new(nodes, edges),
            Err(RouterError::InvalidGraph(_))
        ));
    }

    #[test]
    fn snaps_within_limit_and_fails_outside() {
        let router = FastPathsRouter::new(junction_graph());
        // 20 m east of node 3.
        let snapped = router.snap_point(coord(0.0022, 45.0), 100.0).expect("snap");
        assert_eq!(snapped.node, 3);
        assert!(snapped.distance_m < 100.0);

        // 5 km away: no node within 100 m.
        assert!(matches!(
            router.snap_point(coord(0.04, 45.0), 100.0),
            Err(RouterError::SnapFailed { .. })
        ));
        assert!(router
            .snap_point(
                Coord {
                    lat: f64::NAN,
                    lon: 0.0
                },
                100.0
            )
            .is_err());
    }

    /// Junction graph plus a tiny disconnected island trail placed closer to
    /// the junction area than the main trail's northern arm:
    ///
    /// ```text
    /// Trail A (E-W):  0 -- 1 -- 2 -- 3 -- 4        (main component)
    ///                              |
    /// Trail B (N-S):               5 -- 6
    /// Island:              7 -- 8 -- 9              (3-node fragment)
    /// ```
    fn graph_with_island() -> TrailGraph {
        let at = |lon: f64, lat: f64| TrailNode {
            id: 0,
            lat,
            lon,
            ele_m: f32::NAN,
        };
        let lat = 45.0;
        let nodes = vec![
            at(-0.004, lat),      // 0
            at(-0.002, lat),      // 1
            at(0.0, lat),         // 2 (junction)
            at(0.002, lat),       // 3
            at(0.004, lat),       // 4
            at(0.0, 44.998),      // 5
            at(0.0, 45.002),      // 6
            at(-0.003, 44.9996),  // 7 (island, near trail A)
            at(-0.0025, 44.9996), // 8 (island)
            at(-0.002, 44.9996),  // 9 (island)
        ];
        let edges = vec![
            edge(0, 1),
            edge(1, 2),
            edge(2, 3),
            edge(3, 4),
            edge(2, 5),
            edge(2, 6),
            edge(7, 8),
            edge(8, 9),
        ];
        TrailGraph::new(nodes, edges).expect("valid graph")
    }

    #[test]
    fn prune_small_islands_removes_small_components() {
        let graph = graph_with_island();
        assert_eq!(graph.node_count(), 10);
        let pruned = graph.prune_small_islands(4);
        assert_eq!(pruned.node_count(), 7, "island nodes removed");
        assert_eq!(pruned.edge_count(), 6, "island edges removed");
        // Main component survives intact and still round-trips. Compared via
        // re-serialization so NaN elevations compare bytewise.
        let pruned_bytes = pruned.serialize_otg();
        assert_eq!(
            TrailGraph::deserialize_otg(&pruned_bytes)
                .expect("load")
                .serialize_otg(),
            pruned_bytes
        );
        // Largest component is never pruned, even with an absurd threshold.
        assert_eq!(graph.prune_small_islands(1_000_000).node_count(), 7);
    }

    #[test]
    fn snapping_avoids_island_in_favor_of_main_component() {
        let router = FastPathsRouter::new(graph_with_island());
        // The query point is nearest to island node 9 (about 8 m) and much
        // farther from trail A (about 55 m to node 1), yet it must snap onto
        // the main component so routing can continue from there.
        let snapped = router
            .snap_point(coord(-0.0021, 44.9995), 500.0)
            .expect("snap");
        assert!(
            snapped.node < 7,
            "island node {} used instead of main component",
            snapped.node
        );
        // A query right on top of the island is still snapped to the main
        // component when the main component is in range.
        let near_island = router
            .snap_point(coord(-0.0025, 44.9996), 500.0)
            .expect("snap");
        assert!(near_island.node < 7);
    }

    #[test]
    fn snapping_falls_back_to_non_main_component_when_alone_in_range() {
        // Two disconnected 2-node trails, far apart: no component dominates
        // locally, so each side must still snap locally instead of failing.
        let nodes = vec![
            TrailNode {
                id: 0,
                lat: 45.0,
                lon: 0.0,
                ele_m: f32::NAN,
            },
            TrailNode {
                id: 1,
                lat: 45.0,
                lon: 0.002,
                ele_m: f32::NAN,
            },
            TrailNode {
                id: 2,
                lat: 44.9,
                lon: 0.0,
                ele_m: f32::NAN,
            },
            TrailNode {
                id: 3,
                lat: 44.9,
                lon: 0.002,
                ele_m: f32::NAN,
            },
        ];
        let edges = vec![edge(0, 1), edge(2, 3)];
        let router = FastPathsRouter::new(TrailGraph::new(nodes, edges).unwrap());
        let snapped = router.snap_point(coord(0.001, 44.9), 500.0).expect("snap");
        assert!(snapped.node == 2 || snapped.node == 3);
    }

    #[test]
    fn out_of_range_snap_still_fails() {
        let router = FastPathsRouter::new(graph_with_island());
        // Far from every node in the graph.
        assert!(matches!(
            router.snap_point(coord(0.04, 45.0), 100.0),
            Err(RouterError::SnapFailed { .. })
        ));
        // Also fails with an empty in-range window even though candidates exist.
        assert!(matches!(
            router.snap_point(coord(0.04, 45.0), 1.0),
            Err(RouterError::SnapFailed { .. })
        ));
    }

    #[test]
    fn routes_between_snapped_points_and_round_trips() {
        let graph = junction_graph();
        let bytes = graph.serialize_otg();
        let loaded = TrailGraph::deserialize_otg(&bytes).expect("load");
        let router = FastPathsRouter::new(loaded);

        // Trail A end to Trail B end passes through junction node 2.
        let route = router
            .route_between(
                coord(-0.004, 45.0),
                coord(0.0, 45.002),
                RoutingProfile::Hiking,
            )
            .expect("route");
        assert!(
            route.nodes.contains(&2),
            "junction in path: {:?}",
            route.nodes
        );
        assert_eq!(route.nodes.first(), Some(&0));
        assert_eq!(route.nodes.last(), Some(&6));
        assert!(route.distance_m > 100.0);

        // Same trail, reverse direction yields same length.
        let back = router
            .route_between(
                coord(0.004, 45.0),
                coord(-0.004, 45.0),
                RoutingProfile::Hiking,
            )
            .expect("route back");
        assert!(
            (back.distance_m - route_between_len(&router, coord(-0.004, 45.0), coord(0.004, 45.0)))
                .abs()
                < 1.0
        );
    }

    fn route_between_len(router: &FastPathsRouter, a: Coord, b: Coord) -> f64 {
        router
            .route_between(a, b, RoutingProfile::Hiking)
            .expect("route")
            .distance_m
    }

    #[test]
    fn reports_disconnected_subgraph_as_no_route() {
        // Two separate trails, no shared node: 0-1 and 2-3.
        let nodes = vec![
            TrailNode {
                id: 0,
                lat: 45.0,
                lon: 0.0,
                ele_m: f32::NAN,
            },
            TrailNode {
                id: 1,
                lat: 45.0,
                lon: 0.002,
                ele_m: f32::NAN,
            },
            TrailNode {
                id: 2,
                lat: 44.9,
                lon: 0.0,
                ele_m: f32::NAN,
            },
            TrailNode {
                id: 3,
                lat: 44.9,
                lon: 0.002,
                ele_m: f32::NAN,
            },
        ];
        let edges = vec![edge(0, 1), edge(2, 3)];
        let router = FastPathsRouter::new(TrailGraph::new(nodes, edges).unwrap());
        assert!(matches!(
            router.route_between(coord(0.0, 45.0), coord(0.0, 44.9), RoutingProfile::Hiking),
            Err(RouterError::NoRoute { .. })
        ));
    }

    #[test]
    fn profiles_weight_edges_differently() {
        let steep_rocky = TrailEdge {
            from: 0,
            to: 1,
            distance_m: 1000.0,
            gain_m: 300.0,
            loss_m: 0.0,
            surface: Surface::Rocky,
            sac_scale: SacScale::T4Alpine,
        };
        let backpacking = profile_edge_weight(RoutingProfile::Backpacking, &steep_rocky);
        let running = profile_edge_weight(RoutingProfile::TrailRunning, &steep_rocky);
        assert!(
            backpacking > running,
            "backpacking should penalize steep rocky T4 more"
        );
        assert!(
            backpacking > 5_000,
            "T4 + 30% grade + rocky must be very expensive"
        );
    }

    #[test]
    fn bounds_reflect_graph_extent() {
        let graph = junction_graph();
        let bbox = FastPathsRouter::new(graph).bounds();
        assert!(bbox.contains(coord(0.0, 45.0)));
        assert!(!bbox.contains(coord(1.0, 45.0)));
    }

    #[test]
    fn rejects_impossible_counts_before_allocating() {
        // Header for one node, then edge_count = u32::MAX with no edge
        // records: must be rejected on the remaining-bytes check instead of
        // attempting a ~100 GB allocation.
        let mut bytes = Vec::new();
        bytes.extend_from_slice(OTG_MAGIC);
        bytes.extend_from_slice(&OTG_VERSION.to_le_bytes());
        bytes.extend_from_slice(&1u32.to_le_bytes()); // node_count = 1
        bytes.extend_from_slice(&1u32.to_le_bytes()); // node id
        bytes.extend_from_slice(&45.0f64.to_le_bytes());
        bytes.extend_from_slice(&0.0f64.to_le_bytes());
        bytes.extend_from_slice(&0.0f32.to_le_bytes());
        bytes.extend_from_slice(&u32::MAX.to_le_bytes()); // edge_count
        let err = TrailGraph::deserialize_otg(&bytes).unwrap_err();
        assert!(
            matches!(err, RouterError::CorruptOtg(ref m) if m.contains("edge count")),
            "got {err:?}"
        );

        // node_count = u32::MAX with no node records at all.
        let mut bytes = Vec::new();
        bytes.extend_from_slice(OTG_MAGIC);
        bytes.extend_from_slice(&OTG_VERSION.to_le_bytes());
        bytes.extend_from_slice(&u32::MAX.to_le_bytes()); // node_count
        let err = TrailGraph::deserialize_otg(&bytes).unwrap_err();
        assert!(
            matches!(err, RouterError::CorruptOtg(ref m) if m.contains("node count")),
            "got {err:?}"
        );
    }

    #[test]
    fn same_point_route_is_trivial() {
        let router = FastPathsRouter::new(junction_graph());
        let route = router
            .route_between(
                coord(0.0001, 45.0),
                coord(0.0001, 45.0),
                RoutingProfile::Hiking,
            )
            .expect("trivial route");
        assert_eq!(route.distance_m, 0.0);
        assert_eq!(route.nodes.len(), 1);
    }

    #[test]
    fn reverse_traversal_swaps_declared_gain_and_loss() {
        // Two parallel edges between the same node pair; the second is
        // cheaper, so the hierarchy routes over it — gain/loss must come
        // from that edge, and traversing it backwards swaps them.
        let at = |lat: f64, lon: f64| TrailNode {
            id: 0,
            lat,
            lon,
            ele_m: f32::NAN,
        };
        // 1000 m apart in longitude at 60°N.
        let nodes = vec![at(60.0, 0.0), at(60.0, 1000.0 / (111_320.0 * 0.5))];
        let mk = |gain: f32, loss: f32| TrailEdge {
            from: 0,
            to: 1,
            distance_m: 1000.0,
            gain_m: gain,
            loss_m: loss,
            surface: Surface::Paved,
            sac_scale: SacScale::T1Hiking,
        };
        // The last-inserted (and more expensive) edge declares 100 m of
        // gain; the cheaper edge that is actually used declares 30 m of
        // loss.
        let edges = vec![mk(100.0, 0.0), mk(0.0, 30.0)];
        let router = FastPathsRouter::new(TrailGraph::new(nodes, edges).expect("valid graph"));

        let forward = router
            .route_between(
                Coord {
                    lat: 60.0,
                    lon: 0.0,
                },
                router_node1_coord(&router),
                RoutingProfile::Hiking,
            )
            .expect("forward route");
        assert_eq!(forward.leg_gain_m[0], 0.0, "gain from the used edge");
        assert_eq!(forward.leg_loss_m[0], 30.0, "loss from the used edge");

        let reverse = router
            .route_between(
                router_node1_coord(&router),
                Coord {
                    lat: 60.0,
                    lon: 0.0,
                },
                RoutingProfile::Hiking,
            )
            .expect("reverse route");
        assert_eq!(
            reverse.leg_gain_m[0], 30.0,
            "reverse gain is the edge's loss"
        );
        assert_eq!(
            reverse.leg_loss_m[0], 0.0,
            "reverse loss is the edge's gain"
        );
    }

    fn router_node1_coord(router: &FastPathsRouter) -> Coord {
        router.graph.nodes()[1].coord()
    }

    #[test]
    fn unknown_elevation_is_nan_not_zero() {
        // junction_graph carries ele_m = NaN and edge gain/loss of 0 —
        // exactly a Phase 1 `.otg`. Gain/loss must come back NaN so the app
        // can show "unknown" instead of a fake flat 0/0.
        let router = FastPathsRouter::new(junction_graph());
        let route = router
            .route_between(
                coord(-0.004, 45.0),
                coord(0.004, 45.0),
                RoutingProfile::Hiking,
            )
            .expect("route");
        assert!(route.gain_m.is_nan(), "total gain must be unknown");
        assert!(route.loss_m.is_nan(), "total loss must be unknown");
        assert!(route.leg_gain_m.iter().all(|g| g.is_nan()));
        assert!(route.leg_loss_m.iter().all(|l| l.is_nan()));
        // Distances are still real.
        assert!(route.distance_m > 100.0);
    }

    #[test]
    fn known_elevation_still_reports_real_gain_and_loss() {
        let graph = junction_graph();
        // Give the nodes a rising elevation profile.
        let nodes: Vec<TrailNode> = graph
            .nodes()
            .iter()
            .enumerate()
            .map(|(i, n)| TrailNode {
                ele_m: i as f32 * 10.0,
                ..*n
            })
            .collect();
        let edges: Vec<TrailEdge> = graph.edges().to_vec();
        let graph = TrailGraph::new(nodes, edges).expect("valid graph");
        let router = FastPathsRouter::new(graph);
        let route = router
            .route_between(
                coord(-0.004, 45.0),
                coord(0.004, 45.0),
                RoutingProfile::Hiking,
            )
            .expect("route");
        assert!(route.gain_m.is_finite() && route.gain_m > 0.0);
        assert!(route.loss_m.is_finite());
    }

    /// At 60°N one degree of longitude spans ~55.7 km while one degree of
    /// latitude spans ~111.3 km, so squared-degree ordering and metric
    /// ordering disagree: 250 m east is 0.00449° of longitude (larger in
    /// squared degrees) while 445 m north is 0.00399° of latitude.
    ///
    /// Trail A:  E(0) -- E2(1)      (E is 250 m east of the query point)
    /// Trail B:  N(2) -- N2(3)      (N is 445 m north of the query point)
    fn high_latitude_two_trails() -> TrailGraph {
        let at = |lat: f64, lon: f64| TrailNode {
            id: 0,
            lat,
            lon,
            ele_m: f32::NAN,
        };
        let lat = 60.0;
        let east_of_query = 250.0 / (111_320.0 * 60f64.to_radians().cos());
        let north_of_query = 445.0 / 111_320.0;
        let nodes = vec![
            at(lat, east_of_query),                // 0: E, 250 m east
            at(lat, east_of_query + 0.004),        // 1: E2
            at(lat + north_of_query, 0.0),         // 2: N, 445 m north
            at(lat + north_of_query + 0.002, 0.0), // 3: N2
        ];
        let mk = |from: u32, to: u32| TrailEdge {
            from,
            to,
            distance_m: 300.0,
            gain_m: 0.0,
            loss_m: 0.0,
            surface: Surface::Dirt,
            sac_scale: SacScale::T1Hiking,
        };
        TrailGraph::new(nodes, vec![mk(0, 1), mk(2, 3)]).expect("valid graph")
    }

    #[test]
    fn snapping_compares_candidates_in_meters_not_squared_degrees() {
        let router = FastPathsRouter::new(high_latitude_two_trails());
        let query = Coord {
            lat: 60.0,
            lon: 0.0,
        };

        // 250 m east is in range; the 445 m north node is not. The old
        // squared-degree-ordered loop broke on the metric distance as soon
        // as it met the (earlier-in-degree-order) northern node and failed
        // entirely.
        let snapped = router.snap_point(query, 300.0).expect("snap");
        assert_eq!(snapped.node, 0, "must snap to the 250 m east node");
        assert!(snapped.distance_m < 260.0, "{}", snapped.distance_m);

        // With a 500 m limit both are in range and the *metric* nearest
        // (east, 250 m) must win over the squared-degree-nearest (north).
        let snapped = router.snap_point(query, 500.0).expect("snap");
        assert_eq!(snapped.node, 0, "metric nearest must win");
    }

    #[test]
    fn route_between_prefers_nearest_snapping_on_a_smaller_component() {
        // Main network (nodes 0..6, the junction graph) plus a small
        // two-node component (7 -- 8) whose first node the user is standing
        // on (0 m away).
        let at = |lon: f64, lat: f64| TrailNode {
            id: 0,
            lat,
            lon,
            ele_m: f32::NAN,
        };
        let lat = 45.0;
        let nodes = vec![
            at(-0.004, lat),      // 0
            at(-0.002, lat),      // 1
            at(0.0, lat),         // 2 (junction)
            at(0.002, lat),       // 3
            at(0.004, lat),       // 4
            at(0.0, 44.998),      // 5
            at(0.0, 45.002),      // 6
            at(-0.0045, 44.9995), // 7 (small component)
            at(-0.0045, 44.9990), // 8
        ];
        let edges = vec![
            edge(0, 1),
            edge(1, 2),
            edge(2, 3),
            edge(3, 4),
            edge(2, 5),
            edge(2, 6),
            edge(7, 8),
        ];
        let router = FastPathsRouter::new(TrailGraph::new(nodes, edges).expect("valid graph"));

        // Both endpoints on the small component: the route exists there and
        // must not be stolen by the larger component ("NoRoute" was the old
        // failure).
        let route = router
            .route_between(
                Coord {
                    lat: 44.9995,
                    lon: -0.0045,
                },
                Coord {
                    lat: 44.9990,
                    lon: -0.0045,
                },
                RoutingProfile::Hiking,
            )
            .expect("route on the small component");
        assert!(
            route.nodes.iter().all(|&n| n == 7 || n == 8),
            "route stayed on the small component: {:?}",
            route.nodes
        );

        // The original fragment problem stays fixed: a query near the small
        // fragment with a main-component destination still routes, via the
        // main component.
        let route = router
            .route_between(
                Coord {
                    lat: 44.9995,
                    lon: -0.0045,
                },
                Coord {
                    lat: 45.002,
                    lon: 0.0,
                },
                RoutingProfile::Hiking,
            )
            .expect("route via main component");
        assert!(
            route.nodes.contains(&6),
            "reached the main component: {:?}",
            route.nodes
        );
    }
}

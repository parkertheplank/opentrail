//! Minimal OSM PBF writer for test and CI fixtures.
//!
//! Writes hand-encoded protobuf in the OSM PBF container format
//! (`BlobHeader`/`Blob` framing, one `PrimitiveBlock` with dense nodes, ways,
//! and relations). No compression — fixtures are a few hundred bytes. Only the
//! features the pipeline needs are supported: tagged nodes, ways, and
//! relations with way members.
//!
//! Wire-format reference: the `osmformat.proto` / `fileformat.proto` files
//! vendored in the `osmpbf` crate.

use std::collections::HashMap;
use std::fs;
use std::path::Path;

/// A node for a fixture PBF.
#[derive(Debug, Clone)]
pub struct FixtureNode {
    pub id: i64,
    pub lat: f64,
    pub lon: f64,
    pub tags: Vec<(String, String)>,
}

/// A way for a fixture PBF.
#[derive(Debug, Clone)]
pub struct FixtureWay {
    pub id: i64,
    pub node_ids: Vec<i64>,
    pub tags: Vec<(String, String)>,
}

/// A relation for a fixture PBF (way and relation members, no roles).
#[derive(Debug, Clone)]
pub struct FixtureRelation {
    pub id: i64,
    pub tags: Vec<(String, String)>,
    pub way_members: Vec<i64>,
    /// Member relation ids (appended after the way members).
    pub relation_members: Vec<i64>,
}

/// Everything that goes into one fixture PBF.
#[derive(Debug, Default)]
pub struct FixtureOsm {
    pub nodes: Vec<FixtureNode>,
    pub ways: Vec<FixtureWay>,
    pub relations: Vec<FixtureRelation>,
}

/// Writes `osm` as an uncompressed OSM PBF file at `path`.
pub fn write_osm_pbf(path: &Path, osm: &FixtureOsm) -> Result<(), String> {
    let block = primitive_block(osm);
    // HeaderBlock { writingprogram = 16 }: non-empty so the `raw` blob field
    // is never a zero-length protobuf field.
    let mut header_block = Vec::new();
    pb_bytes_field(&mut header_block, 16, b"opentrail-pipeline fixture writer");
    let mut out = Vec::new();
    write_blob(&mut out, "OSMHeader", &header_block)?;
    write_blob(&mut out, "OSMData", &block)?;
    fs::write(path, out).map_err(|e| e.to_string())
}

fn write_blob(out: &mut Vec<u8>, type_name: &str, payload: &[u8]) -> Result<(), String> {
    // Blob { raw = 1, raw_size = 2 }
    let mut blob = Vec::new();
    pb_bytes_field(&mut blob, 1, payload);
    pb_varint(&mut blob, 2 << 3, payload.len() as u64);
    // BlobHeader { type = 1, datasize = 3 } — datasize is the length of the
    // whole Blob message above.
    let mut header = Vec::new();
    pb_bytes_field(&mut header, 1, type_name.as_bytes());
    pb_varint(&mut header, 3 << 3, blob.len() as u64);
    out.extend_from_slice(&(header.len() as u32).to_be_bytes());
    out.extend_from_slice(&header);
    out.extend_from_slice(&blob);
    Ok(())
}

/// StringTable built alongside tag serialization: index 0 is always "".
struct StringTable {
    entries: Vec<Vec<u8>>,
    lookup: HashMap<String, u32>,
}

impl StringTable {
    fn new() -> Self {
        Self {
            entries: vec![Vec::new()],
            lookup: HashMap::new(),
        }
    }
    fn index(&mut self, s: &str) -> u32 {
        if let Some(&i) = self.lookup.get(s) {
            return i;
        }
        let i = self.entries.len() as u32;
        self.entries.push(s.as_bytes().to_vec());
        self.lookup.insert(s.to_owned(), i);
        i
    }
    fn serialize(&self) -> Vec<u8> {
        let mut out = Vec::new();
        for e in &self.entries {
            pb_bytes_field(&mut out, 1, e);
        }
        out
    }
}

/// Encodes lat/lon in degrees to a PBF value with the default granularity 100
/// (`lat = value * granularity * 1e-9`, so 100 nanodegrees per unit).
fn encode_angle(deg: f64) -> i64 {
    (deg / (100.0 * 1e-9)).round() as i64
}

fn zigzag(v: i64) -> u64 {
    ((v << 1) ^ (v >> 63)) as u64
}

fn primitive_block(osm: &FixtureOsm) -> Vec<u8> {
    let mut st = StringTable::new();

    // PrimitiveGroup: dense nodes (field 2), ways (field 3), relations (field 4).
    let mut group = Vec::new();

    if !osm.nodes.is_empty() {
        let mut ids: Vec<u64> = Vec::new();
        let mut lats: Vec<u64> = Vec::new();
        let mut lons: Vec<u64> = Vec::new();
        let mut keys_vals: Vec<u64> = Vec::new();
        let mut prev_id = 0i64;
        let mut prev_lat = 0i64;
        let mut prev_lon = 0i64;
        for node in &osm.nodes {
            ids.push(zigzag(node.id - prev_id));
            prev_id = node.id;
            let lat = encode_angle(node.lat);
            let lon = encode_angle(node.lon);
            lats.push(zigzag(lat - prev_lat));
            prev_lat = lat;
            lons.push(zigzag(lon - prev_lon));
            prev_lon = lon;
            if node.tags.is_empty() {
                keys_vals.push(0);
            } else {
                for (k, v) in &node.tags {
                    keys_vals.push(st.index(k) as u64);
                    keys_vals.push(st.index(v) as u64);
                }
                keys_vals.push(0);
            }
        }
        let mut dense = Vec::new();
        pb_packed(&mut dense, 1, &ids); // sint64 id, delta coded
        pb_packed(&mut dense, 8, &lats); // sint64 lat, delta coded
        pb_packed(&mut dense, 9, &lons); // sint64 lon, delta coded
        pb_packed(&mut dense, 10, &keys_vals); // int32 keys_vals
        pb_embedded(&mut group, 2, &dense); // PrimitiveGroup.dense
    }

    for way in &osm.ways {
        let mut w = Vec::new();
        pb_varint(&mut w, 1 << 3, way.id as u64); // int64 id (not zigzag)
        let keys: Vec<u64> = way.tags.iter().map(|(k, _)| st.index(k) as u64).collect();
        let vals: Vec<u64> = way.tags.iter().map(|(_, v)| st.index(v) as u64).collect();
        pb_packed(&mut w, 2, &keys);
        pb_packed(&mut w, 3, &vals);
        let refs: Vec<u64> = way
            .node_ids
            .iter()
            .scan(0i64, |prev, &id| {
                let delta = id - *prev;
                *prev = id;
                Some(zigzag(delta))
            })
            .collect();
        pb_packed(&mut w, 8, &refs); // sint64 refs, delta coded
        pb_embedded(&mut group, 3, &w);
    }

    for relation in &osm.relations {
        let mut r = Vec::new();
        pb_varint(&mut r, 1 << 3, relation.id as u64); // int64 id (not zigzag)
        let keys: Vec<u64> = relation
            .tags
            .iter()
            .map(|(k, _)| st.index(k) as u64)
            .collect();
        let vals: Vec<u64> = relation
            .tags
            .iter()
            .map(|(_, v)| st.index(v) as u64)
            .collect();
        pb_packed(&mut r, 2, &keys);
        pb_packed(&mut r, 3, &vals);
        // roles_sid: all "" (string table index 0), plain int32s. Way members
        // come first, then relation members.
        let roles: Vec<u64> = vec![0; relation.way_members.len() + relation.relation_members.len()];
        pb_packed(&mut r, 8, &roles);
        let memids: Vec<u64> = relation
            .way_members
            .iter()
            .chain(relation.relation_members.iter())
            .scan(0i64, |prev, &id| {
                let delta = id - *prev;
                *prev = id;
                Some(zigzag(delta))
            })
            .collect();
        pb_packed(&mut r, 9, &memids); // sint64 memids, delta coded
                                       // types: 0=node, 1=way, 2=relation
        let types: Vec<u64> = relation
            .way_members
            .iter()
            .map(|_| 1u64)
            .chain(relation.relation_members.iter().map(|_| 2u64))
            .collect();
        pb_packed(&mut r, 10, &types);
        pb_embedded(&mut group, 4, &r);
    }

    // PrimitiveBlock { stringtable = 1, primitivegroup = 2 }
    let mut block = Vec::new();
    pb_embedded(&mut block, 1, &st.serialize());
    pb_embedded(&mut block, 2, &group);
    block
}

// --- protobuf wire-format helpers ---

/// Writes a raw varint value (no tag).
fn pb_write_varint(out: &mut Vec<u8>, value: u64) {
    let mut v = value;
    loop {
        let byte = (v & 0x7f) as u8;
        v >>= 7;
        if v == 0 {
            out.push(byte);
            break;
        }
        out.push(byte | 0x80);
    }
}

fn pb_varint(out: &mut Vec<u8>, tag: u64, value: u64) {
    pb_write_varint(out, tag);
    pb_write_varint(out, value);
}

fn pb_bytes_field(out: &mut Vec<u8>, field: u32, payload: &[u8]) {
    pb_varint(out, ((field as u64) << 3) | 2, payload.len() as u64);
    out.extend_from_slice(payload);
}

fn pb_embedded(out: &mut Vec<u8>, field: u32, payload: &[u8]) {
    pb_bytes_field(out, field, payload);
}

fn pb_packed(out: &mut Vec<u8>, field: u32, values: &[u64]) {
    let mut buf = Vec::new();
    for &v in values {
        pb_write_varint(&mut buf, v);
    }
    pb_bytes_field(out, field, &buf);
}

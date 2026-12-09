//! Regenerates the tiny OSM PBF fixture used by CI and pipeline tests:
//!
//! ```sh
//! cargo run -p opentrail-pipeline --example make_mini_osm_pbf -- \
//!     pipeline/test-fixtures/mini.osm.pbf
//! ```
//!
//! The fixture (~1 KB) contains a handful of hiking route relations
//! (continuous, discontinuous, and too-short), trails, a water polygon, a
//! park polygon, an administrative boundary line, a peak, and a village —
//! enough to exercise `build-otg`, `build-catalog`, and the Planetiler
//! hiking profile in `build_base.sh`.

use opentrail_pipeline::pbf_fixture::{FixtureNode, FixtureOsm, FixtureRelation, FixtureWay};

fn main() {
    let path = std::env::args().nth(1).expect("usage: <output.osm.pbf>");

    let mut nodes = Vec::new();
    let node = |id: i64, lat: f64, lon: f64, tags: Vec<(&str, &str)>| FixtureNode {
        id,
        lat,
        lon,
        tags: tags
            .into_iter()
            .map(|(k, v)| (k.to_owned(), v.to_owned()))
            .collect(),
    };

    // Trail A: west-to-east ridge path (4 segments of ~157 m).
    for (i, lon) in [10.000, 10.002, 10.004, 10.006, 10.008]
        .into_iter()
        .enumerate()
    {
        nodes.push(node(101 + i as i64, 45.000, lon, vec![]));
    }
    // Trail B: south-to-north leg sharing trail A's east end (node 105).
    nodes.push(node(106, 45.002, 10.008, vec![]));
    nodes.push(node(107, 45.004, 10.008, vec![]));
    // Discontinuous walking-route legs (a gap in the middle).
    nodes.push(node(110, 45.010, 10.000, vec![]));
    nodes.push(node(111, 45.010, 10.002, vec![]));
    nodes.push(node(112, 45.010, 10.004, vec![]));
    nodes.push(node(113, 45.010, 10.006, vec![]));
    // Short closed loop (triangle, ~450 m).
    nodes.push(node(120, 45.020, 10.000, vec![]));
    nodes.push(node(121, 45.020, 10.002, vec![]));
    nodes.push(node(122, 45.021, 10.001, vec![]));
    // Long footway route.
    nodes.push(node(130, 45.030, 10.000, vec![]));
    nodes.push(node(131, 45.030, 10.002, vec![]));
    nodes.push(node(132, 45.030, 10.004, vec![]));
    nodes.push(node(133, 45.030, 10.006, vec![]));
    nodes.push(node(134, 45.030, 10.008, vec![]));

    // Map features for the vector basemap build (build_base.sh in CI):
    // water polygon, park polygon, boundary line, peak, village label.
    for (i, (lat, lon)) in [
        (45.050, 10.000),
        (45.050, 10.010),
        (45.055, 10.010),
        (45.055, 10.000),
        (45.050, 10.000),
    ]
    .into_iter()
    .enumerate()
    {
        nodes.push(node(501 + i as i64, lat, lon, vec![]));
    }
    for (i, (lat, lon)) in [
        (45.060, 10.000),
        (45.060, 10.012),
        (45.065, 10.012),
        (45.065, 10.000),
        (45.060, 10.000),
    ]
    .into_iter()
    .enumerate()
    {
        nodes.push(node(511 + i as i64, lat, lon, vec![]));
    }
    nodes.push(node(521, 45.070, 10.000, vec![]));
    nodes.push(node(522, 45.070, 10.006, vec![]));
    nodes.push(node(523, 45.070, 10.012, vec![]));
    nodes.push(node(
        530,
        45.080,
        10.005,
        vec![
            ("natural", "peak"),
            ("name", "Fixture Peak"),
            ("ele", "1234"),
        ],
    ));
    nodes.push(node(
        531,
        45.090,
        10.005,
        vec![("place", "village"), ("name", "Fixtureville")],
    ));

    let way = |id: i64, node_ids: Vec<i64>, tags: Vec<(&str, &str)>| FixtureWay {
        id,
        node_ids,
        tags: tags
            .into_iter()
            .map(|(k, v)| (k.to_owned(), v.to_owned()))
            .collect(),
    };

    let ways = vec![
        way(
            201,
            vec![101, 102, 103, 104, 105],
            vec![("highway", "path")],
        ),
        way(202, vec![105, 106, 107], vec![("highway", "path")]),
        way(203, vec![110, 111], vec![("highway", "path")]),
        way(204, vec![112, 113], vec![("highway", "path")]),
        way(205, vec![120, 121, 122, 120], vec![("highway", "path")]),
        way(
            206,
            vec![130, 131, 132, 133, 134],
            vec![("highway", "footway")],
        ),
        // Map features.
        way(
            251,
            vec![501, 502, 503, 504, 501],
            vec![("natural", "water")],
        ),
        way(
            252,
            vec![511, 512, 513, 514, 511],
            vec![("leisure", "park")],
        ),
        way(
            253,
            vec![521, 522, 523],
            vec![("boundary", "administrative"), ("admin_level", "4")],
        ),
    ];

    let rel = |id: i64, tags: Vec<(&str, &str)>, members: Vec<i64>| FixtureRelation {
        id,
        tags: tags
            .into_iter()
            .map(|(k, v)| (k.to_owned(), v.to_owned()))
            .collect(),
        way_members: members,
        relation_members: Vec::new(),
    };

    let relations = vec![
        // Continuous L-shaped route: ~1070 m, loop = false.
        rel(
            301,
            vec![
                ("type", "route"),
                ("route", "hiking"),
                ("name", "Fixture Ridge Trail"),
                ("ref", "RT-1"),
            ],
            vec![201, 202],
        ),
        // Discontinuous walking route: must be skipped.
        rel(
            302,
            vec![
                ("type", "route"),
                ("route", "walking"),
                ("name", "Fixture Gap Trail"),
            ],
            vec![203, 204],
        ),
        // Short closed loop: below the default 500 m minimum.
        rel(
            303,
            vec![
                ("type", "route"),
                ("route", "hiking"),
                ("name", "Fixture Short Loop"),
            ],
            vec![205],
        ),
        // route=footway counts as a hiking route too.
        rel(
            304,
            vec![
                ("type", "route"),
                ("route", "footway"),
                ("name", "Fixture Boardwalk"),
            ],
            vec![206],
        ),
        // Non-hiking route value: excluded from the catalog entirely.
        rel(
            305,
            vec![
                ("type", "route"),
                ("route", "bicycle"),
                ("name", "Fixture Bike Route"),
            ],
            vec![201],
        ),
    ];

    let osm = FixtureOsm {
        nodes,
        ways,
        relations,
    };
    if let Err(e) =
        opentrail_pipeline::pbf_fixture::write_osm_pbf(std::path::Path::new(&path), &osm)
    {
        eprintln!("error: {e}");
        std::process::exit(1);
    }
    println!("wrote {path}");
}

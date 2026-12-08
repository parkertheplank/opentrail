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

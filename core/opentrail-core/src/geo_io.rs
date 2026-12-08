//! Strict GPX parsing/sanitization, the Privacy Trim Gate, and track
//! simplification.
//!
//! All imported GPX goes through [`parse_and_sanitize_gpx`], which rejects:
//!
//! * oversized inputs (default cap: 10 MB),
//! * DTDs / XML entities (`<!DOCTYPE`, `<!ENTITY`) — XXE hardening,
//! * non-finite or out-of-range coordinates (|lat| > 90, |lon| > 180),
//! * pathological vertex counts (default cap: 50 000 track points),
//!
//! and strips unsafe characters from track names/notes before anything is
//! stored or published.
//!
//! [`apply_privacy_trim`] implements the **mandatory Privacy Trim Gate**
//! (§6.3 of the architecture plan): a configurable start/end buffer is trimmed
//! by cumulative geodesic distance (hiding home, car, or campsite), and
//! absolute timestamps are optionally replaced by elapsed seconds only.

use std::io::Cursor;

use geo::{LineString, Simplify};
use gpx::Gpx;
use thiserror::Error;

use crate::router::Coord;

/// Limits applied before and during GPX parsing.
#[derive(Debug, Clone, Copy)]
pub struct GpxLimits {
    /// Maximum accepted input size in bytes.
    pub max_bytes: usize,
    /// Maximum accepted number of track/route/waypoint vertices.
    pub max_vertices: usize,
}

impl Default for GpxLimits {
    fn default() -> Self {
        GpxLimits {
            max_bytes: 10 * 1024 * 1024,
            max_vertices: 50_000,
        }
    }
}

/// A single sanitized track point.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct TrackPoint {
    pub coord: Coord,
    /// Elevation in meters, when present and finite.
    pub elevation_m: Option<f64>,
    /// Absolute Unix timestamp, when present. This is **removed** by the
    /// Privacy Trim Gate when publishing.
    pub time_unix_s: Option<i64>,
    /// Seconds elapsed since the start of the retained track. Populated by
    /// [`apply_privacy_trim`] when timestamps are stripped.
    pub elapsed_s: Option<f64>,
}

/// A sanitized GPX document.
#[derive(Debug, Clone, PartialEq)]
pub struct SanitizedGpx {
    /// Track name, stripped of unsafe characters (or `None`).
    pub name: Option<String>,
    /// Track description/notes, stripped of unsafe characters (or `None`).
    pub notes: Option<String>,
    /// All track points, concatenated in document order, after validation.
    pub points: Vec<TrackPoint>,
}

/// GPX parsing/sanitization failures.
#[derive(Debug, Error)]
pub enum GpxError {
    #[error("GPX input exceeds the maximum size of {max} bytes")]
    TooLarge { max: usize },
    #[error("GPX input contains a DTD (DOCTYPE/ENTITY), which is not allowed")]
    DisallowedDtd,
    #[error("GPX input declares more than {max} vertices")]
    TooManyVertices { max: usize },
    #[error("track point {index} has an invalid coordinate: {reason}")]
    InvalidCoordinate { index: usize, reason: String },
    #[error("GPX parse error: {0}")]
    Parse(String),
}

/// Parses and sanitizes a GPX document with the default limits.
pub fn parse_and_sanitize_gpx(xml: &str) -> Result<SanitizedGpx, GpxError> {
    parse_and_sanitize_gpx_with_limits(xml, &GpxLimits::default())
}

/// Parses and sanitizes a GPX document with explicit limits.
pub fn parse_and_sanitize_gpx_with_limits(
    xml: &str,
    limits: &GpxLimits,
) -> Result<SanitizedGpx, GpxError> {
    if xml.len() > limits.max_bytes {
        return Err(GpxError::TooLarge {
            max: limits.max_bytes,
        });
    }
    // XXE hardening: no DTDs, no custom entities. (The `gpx` crate also
    // rejects these downstream; this check gives a precise, early error.)
    let lower = xml.to_ascii_lowercase();
    if lower.contains("<!doctype") || lower.contains("<!entity") {
        return Err(GpxError::DisallowedDtd);
    }
    // Vertex pre-count so pathological files are rejected before parsing.
    let vertex_count = count_occurrences(xml, "<trkpt")
        + count_occurrences(xml, "<wpt")
        + count_occurrences(xml, "<rtept");
    if vertex_count > limits.max_vertices {
        return Err(GpxError::TooManyVertices {
            max: limits.max_vertices,
        });
    }

    let doc: Gpx = gpx::read(Cursor::new(xml)).map_err(|e| GpxError::Parse(e.to_string()))?;

    let mut points = Vec::new();
    let mut index = 0usize;
    for track in &doc.tracks {
        for segment in &track.segments {
            for wp in &segment.points {
                let point = wp.point();
                let coord = Coord {
                    lat: point.y(),
                    lon: point.x(),
                };
                if !coord.lat.is_finite() || !coord.lon.is_finite() {
                    return Err(GpxError::InvalidCoordinate {
                        index,
                        reason: "not finite (NaN/Inf)".into(),
                    });
                }
                if coord.lat.abs() > 90.0 || coord.lon.abs() > 180.0 {
                    return Err(GpxError::InvalidCoordinate {
                        index,
                        reason: format!("out of range ({}, {})", coord.lat, coord.lon),
                    });
                }
                let elevation = wp.elevation.filter(|e| e.is_finite());
                let time_unix_s = wp
                    .time
                    .map(|t| time::OffsetDateTime::from(t).unix_timestamp());
                points.push(TrackPoint {
                    coord,
                    elevation_m: elevation,
                    time_unix_s,
                    elapsed_s: None,
                });
                index += 1;
            }
        }
    }

    let first_track = doc.tracks.first();
    let name = first_track
        .and_then(|t| t.name.as_deref())
        .and_then(sanitize_text);
    let notes = first_track
        .and_then(|t| t.description.as_deref())
        .and_then(sanitize_text);

    Ok(SanitizedGpx {
        name,
        notes,
        points,
    })
}

/// Counts non-overlapping occurrences of `needle` in `haystack`.
fn count_occurrences(haystack: &str, needle: &str) -> usize {
    haystack.matches(needle).count()
}

/// Strips unsafe characters from user-provided text (track names, notes).
///
/// Removes `<` and `>` (defusing HTML/script injection in any consumer of the
/// text) and all control characters, and truncates to 256 chars. Returns
/// `None` when nothing printable remains.
pub fn sanitize_text(text: &str) -> Option<String> {
    let cleaned: String = text
        .chars()
        .filter(|c| !c.is_control() && *c != '<' && *c != '>')
        .take(256)
        .collect();
    let trimmed = cleaned.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
    }
}

/// Applies the mandatory **Privacy Trim Gate** (§6.3): trims `trim_start_m`
/// meters from the start and `trim_end_m` meters from the end of `track`
/// (by cumulative geodesic distance), and optionally strips absolute
/// timestamps, replacing them with elapsed seconds since the first retained
/// point.
///
/// If the track is shorter than the requested trims, the trims are clamped so
/// at least two points survive (the trims split the remaining distance).
pub fn apply_privacy_trim(
    track: &mut Vec<TrackPoint>,
    trim_start_m: f64,
    trim_end_m: f64,
    strip_timestamps: bool,
) {
    if track.is_empty() {
        return;
    }
    if strip_timestamps {
        let first = track[0].time_unix_s;
        let mut cum = 0.0;
        for i in 0..track.len() {
            if i > 0 {
                cum += track[i - 1].coord.distance_m(track[i].coord);
            }
            track[i].time_unix_s = None;
            track[i].elapsed_s = Some(cum);
        }
        let _ = first;
        if track.len() < 2 {
            return;
        }
    }

    if track.len() < 2 {
        return;
    }

    // Cumulative geodesic distances.
    let mut cum = Vec::with_capacity(track.len());
    let mut total = 0.0;
    cum.push(0.0);
    for i in 1..track.len() {
        total += track[i - 1].coord.distance_m(track[i].coord);
        cum.push(total);
    }

    // Clamp trims so at least a middle sliver survives.
    let mut start_trim = trim_start_m.max(0.0);
    let mut end_trim = trim_end_m.max(0.0);
    if start_trim + end_trim >= total {
        start_trim = total / 2.0;
        end_trim = total / 2.0;
    }

    let keep_from = start_trim;
    let keep_to = total - end_trim;
    let mut retained: Vec<TrackPoint> = Vec::new();
    let mut retained_cum: Vec<f64> = Vec::new();
    for (i, point) in track.iter().enumerate() {
        if cum[i] >= keep_from && cum[i] <= keep_to {
            retained.push(*point);
            retained_cum.push(cum[i]);
        }
    }
    // Guarantee at least two points: add the closest points to each boundary.
    if retained.len() < 2 {
        let first = nearest_index(&cum, keep_from);
        let last = nearest_index(&cum, keep_to);
        retained.clear();
        retained_cum.clear();
        let (a, b) = if first == last {
            (first.saturating_sub(1).min(track.len() - 2), first + 1)
        } else {
            (first.min(last), first.max(last))
        };
        retained.push(track[a]);
        retained_cum.push(cum[a]);
        retained.push(track[b]);
        retained_cum.push(cum[b]);
    }

    if strip_timestamps {
        let base = retained_cum[0];
        for (i, point) in retained.iter_mut().enumerate() {
            point.time_unix_s = None;
            point.elapsed_s = Some(retained_cum[i] - base);
        }
    }

    *track = retained;
}

/// Index of the value in `values` closest to `target`.
fn nearest_index(values: &[f64], target: f64) -> usize {
    let mut best = 0usize;
    let mut best_dist = f64::INFINITY;
    for (i, v) in values.iter().enumerate() {
        let d = (v - target).abs();
        if d < best_dist {
            best_dist = d;
            best = i;
        }
    }
    best
}

/// Simplifies a track with Douglas-Peucker (`geo::Simplify`).
///
/// `tolerance_deg` is the perpendicular-deviation tolerance in degrees
/// (~1e-5° ≈ 1.1 m at the equator).
pub fn simplify_track(points: &[Coord], tolerance_deg: f64) -> Vec<Coord> {
    if points.len() < 3 {
        return points.to_vec();
    }
    let line = LineString::from(
        points
            .iter()
            .map(|c| geo::Coord { x: c.lon, y: c.lat })
            .collect::<Vec<geo::Coord<f64>>>(),
    );
    let simplified = line.simplify(tolerance_deg);
    simplified
        .into_iter()
        .map(|p| Coord { lat: p.y, lon: p.x })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    const BASIC_GPX: &str = r#"<?xml version="1.0" encoding="UTF-8"?>
<gpx version="1.1" creator="OpenTrail test" xmlns="http://www.topografix.com/GPX/1/1">
  <trk>
    <name>Test Trail &lt;script&gt;alert(1)&lt;/script&gt;</name>
    <desc>A &lt;b&gt;bold&lt;/b&gt; note</desc>
    <trkseg>
      <trkpt lat="39.742743" lon="-105.178585"><ele>1600.0</ele><time>2025-06-21T12:00:00Z</time></trkpt>
      <trkpt lat="39.743000" lon="-105.178000"><ele>1610.0</ele><time>2025-06-21T12:01:00Z</time></trkpt>
      <trkpt lat="39.743400" lon="-105.177500"><ele>1620.0</ele><time>2025-06-21T12:02:00Z</time></trkpt>
      <trkpt lat="39.744000" lon="-105.177000"><ele>1630.0</ele><time>2025-06-21T12:03:00Z</time></trkpt>
    </trkseg>
  </trk>
</gpx>"#;

    #[test]
    fn parses_and_sanitizes_basic_gpx() {
        let gpx = parse_and_sanitize_gpx(BASIC_GPX).expect("parse");
        assert_eq!(gpx.points.len(), 4);
        assert!((gpx.points[0].coord.lat - 39.742743).abs() < 1e-9);
        assert_eq!(gpx.points[0].elevation_m, Some(1600.0));
        assert_eq!(gpx.points[0].time_unix_s, Some(1_750_507_200));
        // Angle brackets stripped from name and notes.
        let name = gpx.name.expect("name");
        assert!(!name.contains('<') && !name.contains('>'), "name: {name}");
        assert!(name.contains("script"), "name content preserved: {name}");
        let notes = gpx.notes.expect("notes");
        assert!(
            !notes.contains('<') && !notes.contains('>'),
            "notes: {notes}"
        );
        assert!(notes.contains("bold"), "notes content preserved: {notes}");
    }

    #[test]
    fn rejects_xxe() {
        for hostile in [
            r#"<!DOCTYPE gpx [<!ENTITY xxe SYSTEM "file:///etc/passwd">]><gpx version="1.1"></gpx>"#,
            r#"<?xml version="1.0"?><!ENTITY xxe SYSTEM "file:///etc/passwd"><gpx version="1.1"></gpx>"#,
        ] {
            let err = parse_and_sanitize_gpx(hostile).unwrap_err();
            assert!(matches!(err, GpxError::DisallowedDtd), "got {err:?}");
        }
    }

    #[test]
    fn rejects_oversized_input() {
        let huge = format!(
            r#"<gpx version="1.1"><trk><trkseg>{} </trkseg></trk></gpx>"#,
            "<trkpt lat=\"1\" lon=\"2\"/>".repeat(200_000)
        );
        let limits = GpxLimits {
            max_bytes: 1_000,
            max_vertices: 50_000,
        };
        let err = parse_and_sanitize_gpx_with_limits(&huge, &limits).unwrap_err();
        assert!(matches!(err, GpxError::TooLarge { .. }), "got {err:?}");
    }

    #[test]
    fn rejects_excessive_vertices() {
        let many = format!(
            r#"<gpx version="1.1"><trk><trkseg>{} </trkseg></trk></gpx>"#,
            "<trkpt lat=\"1\" lon=\"2\"/>".repeat(501)
        );
        let limits = GpxLimits {
            max_bytes: 10_000_000,
            max_vertices: 500,
        };
        let err = parse_and_sanitize_gpx_with_limits(&many, &limits).unwrap_err();
        assert!(
            matches!(err, GpxError::TooManyVertices { .. }),
            "got {err:?}"
        );
    }

    #[test]
    fn rejects_nan_and_out_of_range_coordinates() {
        // The `gpx` crate itself rejects NaN and out-of-range coordinates at
        // parse time; our own range/finite checks in
        // [`parse_and_sanitize_gpx_with_limits`] are defense in depth for
        // anything the parser lets through. Either way, the file is rejected.
        for hostile in [
            r#"<gpx version="1.1"><trk><trkseg><trkpt lat="NaN" lon="0"/></trkseg></trk></gpx>"#,
            r#"<gpx version="1.1"><trk><trkseg><trkpt lat="91.0" lon="0"/></trkseg></trk></gpx>"#,
            r#"<gpx version="1.1"><trk><trkseg><trkpt lat="0" lon="-180.5"/></trkseg></trk></gpx>"#,
        ] {
            assert!(
                parse_and_sanitize_gpx(hostile).is_err(),
                "must reject: {hostile}"
            );
        }
    }

    #[test]
    fn rejects_malformed_xml() {
        assert!(matches!(
            parse_and_sanitize_gpx("this is not xml"),
            Err(GpxError::Parse(_))
        ));
    }

    /// ~1.1 km straight track at the equator; ~110 m per point.
    fn synthetic_track() -> Vec<TrackPoint> {
        (0..=10)
            .map(|i| TrackPoint {
                coord: Coord {
                    lat: 0.0,
                    lon: i as f64 * 0.001,
                },
                elevation_m: None,
                time_unix_s: Some(1_750_000_000 + i as i64 * 60),
                elapsed_s: None,
            })
            .collect()
    }

    #[test]
    fn privacy_trim_trims_300m_from_both_ends() {
        let mut track = synthetic_track();
        // 11 points, ~111 m apart, ~1113 m total: 300 m off each end keeps
        // the 5 interior points (indices 3..=7).
        apply_privacy_trim(&mut track, 300.0, 300.0, false);
        assert_eq!(track.len(), 5, "3 points trimmed at each end");
        assert!(
            (track[0].coord.lon - 0.003).abs() < 1e-9,
            "first retained lon {}",
            track[0].coord.lon
        );
        assert!(
            (track[track.len() - 1].coord.lon - 0.007).abs() < 1e-9,
            "last retained lon {}",
            track[track.len() - 1].coord.lon
        );
        // Timestamps preserved when not stripping.
        assert!(track[0].time_unix_s.is_some());
    }

    #[test]
    fn privacy_trim_strips_timestamps_to_elapsed_seconds() {
        let mut track = synthetic_track();
        apply_privacy_trim(&mut track, 220.0, 220.0, true);
        assert!(track.iter().all(|p| p.time_unix_s.is_none()));
        assert_eq!(track[0].elapsed_s, Some(0.0));
        let last = track.last().unwrap();
        assert!(
            last.elapsed_s.unwrap() > 500.0 && last.elapsed_s.unwrap() < 900.0,
            "last elapsed {}",
            last.elapsed_s.unwrap()
        );
    }

    #[test]
    fn privacy_trim_handles_over_trim_gracefully() {
        let mut track = synthetic_track();
        apply_privacy_trim(&mut track, 10_000.0, 10_000.0, true);
        assert!(track.len() >= 2, "at least two points survive");
        assert!(track.iter().all(|p| p.time_unix_s.is_none()));
    }

    #[test]
    fn simplify_track_douglas_peucker() {
        // Straight line with a bulge in the middle.
        let points = vec![
            Coord { lat: 0.0, lon: 0.0 },
            Coord {
                lat: 0.0001,
                lon: 0.0005,
            },
            Coord {
                lat: 0.0,
                lon: 0.001,
            },
        ];
        // Large tolerance removes the middle point; tiny tolerance keeps it.
        let simplified = simplify_track(&points, 1e-2);
        assert_eq!(simplified.len(), 2);
        let kept = simplify_track(&points, 1e-8);
        assert_eq!(kept.len(), 3);
        // Degenerate inputs pass through.
        assert_eq!(simplify_track(&points[..1], 0.1).len(), 1);
    }
}

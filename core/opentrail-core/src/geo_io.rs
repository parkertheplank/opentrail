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
    #[error("privacy trim requires a finite, non-negative trim of at least {min:.0} m")]
    InvalidTrim { min: f64 },
    #[error(
        "track is {total:.0} m long, shorter than the requested trims ({start:.0} m + {end:.0} m); the Privacy Trim Gate never publishes a degraded track"
    )]
    TrimExceedsTrack { total: f64, start: f64, end: f64 },
    #[error(
        "privacy trim left fewer than two retained points; the track is too short or too close to its own endpoints"
    )]
    TrimLeftTooFewPoints,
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

    // The literal-string pre-count above can be bypassed by a namespace
    // prefix (`<a:trkpt>`), so the authoritative cap is the number of
    // vertices actually parsed: track points plus (ignored but still
    // parsed) waypoints and route points.
    let parsed_vertices = points.len()
        + doc.waypoints.len()
        + doc.routes.iter().map(|r| r.points.len()).sum::<usize>();
    if parsed_vertices > limits.max_vertices {
        return Err(GpxError::TooManyVertices {
            max: limits.max_vertices,
        });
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
/// Removes `<` and `>` (defusing HTML/script injection in any consumer of
/// the text), all control characters, Unicode bidi overrides and isolates
/// (U+202A–U+202E, U+2060–U+206F) and zero-width/format characters
/// (U+200B–U+200F, U+FEFF) that could visually reorder or hide content, and
/// truncates to 256 chars. Returns `None` when nothing printable remains.
pub fn sanitize_text(text: &str) -> Option<String> {
    let cleaned: String = text
        .chars()
        .filter(|c| {
            let code = *c as u32;
            !c.is_control()
                && *c != '<'
                && *c != '>'
                && !(0x200B..=0x200F).contains(&code)
                && !(0x202A..=0x202E).contains(&code)
                && !(0x2060..=0x206F).contains(&code)
                && code != 0xFEFF
        })
        .take(256)
        .collect();
    let trimmed = cleaned.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
    }
}

/// The minimum Privacy Trim Gate buffer, in meters. Planned product default
/// is 200–500 m; 200 m is the floor every caller must honor unless it uses
/// [`TrimOverride`] explicitly.
pub const MIN_TRIM_M: f64 = 200.0;

/// Applies the mandatory **Privacy Trim Gate** (§6.3): cuts `trim_start_m`
/// meters from the start and `trim_end_m` meters from the end of `track` by
/// cumulative geodesic distance, cuts the line at *exactly* those distances
/// by interpolating along the track, drops every retained point that lies
/// within the trim radius of the original first or last point, and strips
/// absolute timestamps (replacing them with elapsed seconds since the first
/// retained point).
///
/// Timestamp stripping is unconditional: a published track must never carry
/// absolute times. Trims must be finite and at least [`MIN_TRIM_M`]; the
/// gate never clamps, re-adds neighboring points, or returns an
/// empty/near-empty track — instead it fails with
/// [`GpxError::TrimExceedsTrack`] when the track is shorter than the two
/// trims, or [`GpxError::TrimLeftTooFewPoints`] when nothing usable remains.
pub fn apply_privacy_trim(
    track: &mut Vec<TrackPoint>,
    trim_start_m: f64,
    trim_end_m: f64,
) -> Result<(), GpxError> {
    validate_trim(trim_start_m)?;
    validate_trim(trim_end_m)?;
    *track = privacy_trim(track, trim_start_m, trim_end_m)?;
    Ok(())
}

/// Applies the Privacy Trim Gate with an explicit, named override of the
/// minimum trim, for vetted callers only (for example an import preview that
/// must show the user what would be trimmed).
///
/// Even through the override, a NaN or negative trim is an error; only
/// buffers smaller than [`MIN_TRIM_M`] (but still non-negative and finite)
/// become possible.
pub fn apply_privacy_trim_with_override(
    track: &mut Vec<TrackPoint>,
    reduced: TrimOverride,
) -> Result<(), GpxError> {
    if !reduced.trim_start_m.is_finite() || reduced.trim_start_m < 0.0 {
        return Err(GpxError::InvalidTrim { min: 0.0 });
    }
    if !reduced.trim_end_m.is_finite() || reduced.trim_end_m < 0.0 {
        return Err(GpxError::InvalidTrim { min: 0.0 });
    }
    *track = privacy_trim(track, reduced.trim_start_m, reduced.trim_end_m)?;
    Ok(())
}

/// An explicit, named request to trim less than the default
/// [`MIN_TRIM_M`] minimum. Exists so that reduced trimming is visible and
/// greppable at the call site instead of hiding behind `0`-valued arguments.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct TrimOverride {
    pub trim_start_m: f64,
    pub trim_end_m: f64,
}

fn validate_trim(trim_m: f64) -> Result<(), GpxError> {
    if !trim_m.is_finite() || trim_m < MIN_TRIM_M {
        return Err(GpxError::InvalidTrim { min: MIN_TRIM_M });
    }
    Ok(())
}

/// The trim algorithm proper. Assumes both trims are finite and non-negative.
fn privacy_trim(
    track: &[TrackPoint],
    trim_start_m: f64,
    trim_end_m: f64,
) -> Result<Vec<TrackPoint>, GpxError> {
    if track.len() < 2 {
        return Err(GpxError::TrimExceedsTrack {
            total: 0.0,
            start: trim_start_m,
            end: trim_end_m,
        });
    }

    // Cumulative geodesic distances and the total length.
    let mut cum = Vec::with_capacity(track.len());
    let mut total = 0.0;
    cum.push(0.0);
    for pair in track.windows(2) {
        total += pair[0].coord.distance_m(pair[1].coord);
        cum.push(total);
    }

    if trim_start_m + trim_end_m >= total {
        return Err(GpxError::TrimExceedsTrack {
            total,
            start: trim_start_m,
            end: trim_end_m,
        });
    }

    let keep_from = trim_start_m;
    let keep_to = total - trim_end_m;
    let first_coord = track[0].coord;
    let last_coord = track[track.len() - 1].coord;

    // Timestamp and elevation of the cut points, linearly interpolated
    // along their segment, for elapsed-second and elevation continuity
    // (absolute timestamps themselves are only ever stripped).
    let cut_time = |i: usize, target: f64| -> Option<i64> {
        let seg_len = cum[i + 1] - cum[i];
        if seg_len <= 0.0 {
            return track[i].time_unix_s;
        }
        let frac = (target - cum[i]) / seg_len;
        match (track[i].time_unix_s, track[i + 1].time_unix_s) {
            (Some(a), Some(b)) => Some(a + ((b - a) as f64 * frac).round() as i64),
            _ => None,
        }
    };
    let cut_elevation = |i: usize, target: f64| -> Option<f64> {
        let seg_len = cum[i + 1] - cum[i];
        if seg_len <= 0.0 {
            return track[i].elevation_m;
        }
        let frac = (target - cum[i]) / seg_len;
        match (track[i].elevation_m, track[i + 1].elevation_m) {
            (Some(a), Some(b)) => Some(a + (b - a) * frac),
            _ => None,
        }
    };

    // Find the segment [i, i+1] containing `target` (cum[i] <= target <=
    // cum[i+1]); returns the interpolation fraction along it.
    let cut_segment = |target: f64| -> Option<(usize, f64)> {
        for i in 0..track.len() - 1 {
            if cum[i] <= target && target <= cum[i + 1] {
                let seg_len = cum[i + 1] - cum[i];
                let frac = if seg_len <= 0.0 {
                    0.0
                } else {
                    (target - cum[i]) / seg_len
                };
                return Some((i, frac));
            }
        }
        None
    };

    let interpolate_coord = |a: Coord, b: Coord, frac: f64| Coord {
        lat: a.lat + (b.lat - a.lat) * frac,
        lon: a.lon + (b.lon - a.lon) * frac,
    };

    let mut retained: Vec<TrackPoint> = Vec::new();
    let mut retained_time: Vec<Option<i64>> = Vec::new();
    let mut push = |point: TrackPoint, time: Option<i64>| {
        // Absolute timestamps are always dropped from the output; `time` is
        // only used to compute elapsed seconds (cut points carry none of
        // their own).
        retained.push(TrackPoint {
            time_unix_s: None,
            elapsed_s: None,
            ..point
        });
        retained_time.push(time);
    };

    // Start cut: a new point exactly `trim_start_m` along the track.
    if let Some((i, frac)) = cut_segment(keep_from) {
        push(
            TrackPoint {
                coord: interpolate_coord(track[i].coord, track[i + 1].coord, frac),
                elevation_m: cut_elevation(i, keep_from),
                time_unix_s: None,
                elapsed_s: None,
            },
            cut_time(i, keep_from),
        );
    }
    // Interior points, strictly inside the retained window. Original points
    // are subject to the endpoint-proximity rule below.
    for (i, point) in track.iter().enumerate() {
        if cum[i] <= keep_from || cum[i] >= keep_to {
            continue;
        }
        // A loop track can pass near its own start or end in space long
        // after the distance window has moved on; such points still reveal
        // the trimmed endpoint and are dropped as well.
        let near_start = point.coord.distance_m(first_coord) <= trim_start_m;
        let near_end = point.coord.distance_m(last_coord) <= trim_end_m;
        if near_start || near_end {
            continue;
        }
        push(*point, point.time_unix_s);
    }
    // End cut: a new point exactly `trim_end_m` before the track's end.
    if let Some((i, frac)) = cut_segment(keep_to) {
        push(
            TrackPoint {
                coord: interpolate_coord(track[i].coord, track[i + 1].coord, frac),
                elevation_m: cut_elevation(i, keep_to),
                time_unix_s: None,
                elapsed_s: None,
            },
            cut_time(i, keep_to),
        );
    }

    if retained.len() < 2 {
        return Err(GpxError::TrimLeftTooFewPoints);
    }

    // Elapsed seconds since the first retained point (from the retained
    // timestamps, which are dropped afterwards). This is genuinely
    // time-based: the previous implementation stored cumulative *meters*
    // here, so two points 1.1 km apart reported 1111 "seconds".
    let base = retained_time[0];
    for (i, point) in retained.iter_mut().enumerate() {
        point.elapsed_s = match (base, retained_time[i]) {
            (Some(base_t), Some(t)) => Some((t - base_t) as f64),
            _ => None,
        };
        point.time_unix_s = None;
    }

    Ok(retained)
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

    /// One degree of longitude/latitude at the equator under
    /// `Coord::distance_m` (haversine with R = 6 371 km).
    const M_PER_DEG_EQ: f64 = std::f64::consts::PI * 6_371_000.0 / 180.0;

    #[test]
    fn rejects_namespace_prefixed_vertex_flood() {
        // The literal `<trkpt` pre-count misses namespace-prefixed points;
        // the parsed count must still enforce the cap.
        let points = "<a:trkpt lat=\"45\" lon=\"0\"/>".repeat(60_000);
        let xml = format!(
            r#"<gpx version="1.1" xmlns:a="http://www.topografix.com/GPX/1/1"><trk><trkseg>{points}</trkseg></trk></gpx>"#
        );
        let err = parse_and_sanitize_gpx(&xml).unwrap_err();
        assert!(
            matches!(err, GpxError::TooManyVertices { .. }),
            "got {err:?}"
        );
    }

    #[test]
    fn sanitize_text_strips_bidi_and_zero_width_characters() {
        let sneaky = "trai\u{202E}l\u{200B}name\u{FEFF}";
        let cleaned = sanitize_text(sneaky).expect("printable text remains");
        assert!(!cleaned.contains('\u{202E}'));
        assert!(!cleaned.contains('\u{200B}'));
        assert!(!cleaned.contains('\u{FEFF}'));
        assert_eq!(cleaned, "trailname");

        // Text made entirely of hidden characters is dropped, not kept.
        assert_eq!(sanitize_text("\u{200B}\u{202E}\u{FEFF}"), None);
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
        // the 5 interior points plus the two interpolated cut points.
        apply_privacy_trim(&mut track, 300.0, 300.0).expect("trim");
        assert_eq!(track.len(), 7, "5 interior + 2 cut points");
        // First retained point is the cut 300 m from the original start.
        let start_cut_lon = 300.0 / M_PER_DEG_EQ;
        let end_cut_lon = (10.0 * M_PER_DEG_EQ / 1000.0 - 300.0) / M_PER_DEG_EQ;
        assert!(
            (track[0].coord.lon - start_cut_lon).abs() < 1e-8,
            "first cut lon {}",
            track[0].coord.lon
        );
        assert!(
            (track[track.len() - 1].coord.lon - end_cut_lon).abs() < 1e-8,
            "last cut lon {}",
            track[track.len() - 1].coord.lon
        );
        // Timestamps stripped, elapsed seconds from the first retained point.
        assert!(track[0].time_unix_s.is_none());
        assert_eq!(track[0].elapsed_s, Some(0.0));
    }

    #[test]
    fn privacy_trim_rejects_small_nan_and_negative_trims() {
        let mut track = synthetic_track();
        for (start, end) in [(0.0, 300.0), (100.0, 300.0), (-1.0, 300.0)] {
            let err = apply_privacy_trim(&mut track, start, end).unwrap_err();
            assert!(
                matches!(err, GpxError::InvalidTrim { .. }),
                "got {err:?} for ({start}, {end})"
            );
        }
        let err = apply_privacy_trim(&mut track, f64::NAN, 300.0).unwrap_err();
        assert!(matches!(err, GpxError::InvalidTrim { .. }), "got {err:?}");
    }

    #[test]
    fn privacy_trim_override_allows_smaller_but_not_negative() {
        let mut track = synthetic_track();
        // The named override permits buffers below the 200 m minimum.
        apply_privacy_trim_with_override(
            &mut track,
            TrimOverride {
                trim_start_m: 50.0,
                trim_end_m: 50.0,
            },
        )
        .expect("override trim");
        assert_eq!(track.len(), 11, "points within 50 m survive");
        // But a negative or NaN override value is still an error.
        let mut track = synthetic_track();
        let err = apply_privacy_trim_with_override(
            &mut track,
            TrimOverride {
                trim_start_m: -1.0,
                trim_end_m: 50.0,
            },
        )
        .unwrap_err();
        assert!(matches!(err, GpxError::InvalidTrim { .. }), "got {err:?}");
    }

    #[test]
    fn privacy_trim_cuts_the_line_at_exact_trim_distances() {
        let mut track = synthetic_track();
        // 220 m from each end lands between points (spacing ~111 m): the
        // cut must interpolate new boundary points instead of re-adding the
        // neighbouring original ones.
        apply_privacy_trim(&mut track, 220.0, 220.0).expect("trim");
        assert_eq!(track.len(), 9, "2 interpolated cuts + 7 interior");
        // First retained point sits 220 m from the original start.
        let expected_lon = 220.0 / M_PER_DEG_EQ;
        assert!(
            (track[0].coord.lon - expected_lon).abs() < 1e-8,
            "first cut lon {} expected {expected_lon}",
            track[0].coord.lon
        );
    }

    #[test]
    fn privacy_trim_strips_timestamps_to_elapsed_seconds() {
        let mut track = synthetic_track();
        apply_privacy_trim(&mut track, 220.0, 220.0).expect("trim");
        assert!(track.iter().all(|p| p.time_unix_s.is_none()));
        assert_eq!(track[0].elapsed_s, Some(0.0));
        // Points are 60 s apart; the last retained point (the interpolated
        // end cut) is ~6.04 spacings after the first.
        let last = track.last().unwrap();
        assert!(
            (last.elapsed_s.unwrap() - 360.0).abs() < 5.0,
            "last elapsed {}",
            last.elapsed_s.unwrap()
        );
        // Elapsed seconds must be seconds, not cumulative meters (the two
        // are numerically very different here).
        assert!(last.elapsed_s.unwrap() < 500.0, "elapsed in seconds");
    }

    #[test]
    fn privacy_trim_rejects_over_trim() {
        let mut track = synthetic_track();
        let err = apply_privacy_trim(&mut track, 10_000.0, 10_000.0).unwrap_err();
        assert!(
            matches!(err, GpxError::TrimExceedsTrack { .. }),
            "got {err:?}"
        );
        // The track is left untouched on failure.
        assert_eq!(track.len(), 11);
    }

    #[test]
    fn privacy_trim_drops_endpoints_and_nearby_loop_points() {
        // Three-point track: 0 m, 5.5 km, 11 km. With 500 m trims the first
        // and last points must be gone (the old fallback re-added them).
        let mut track = vec![
            TrackPoint {
                coord: Coord { lat: 0.0, lon: 0.0 },
                elevation_m: None,
                time_unix_s: Some(1_750_000_000),
                elapsed_s: None,
            },
            TrackPoint {
                coord: Coord {
                    lat: 0.0,
                    lon: 0.0495,
                },
                elevation_m: None,
                time_unix_s: Some(1_750_000_600),
                elapsed_s: None,
            },
            TrackPoint {
                coord: Coord {
                    lat: 0.0,
                    lon: 0.099,
                },
                elevation_m: None,
                time_unix_s: Some(1_750_001_200),
                elapsed_s: None,
            },
        ];
        apply_privacy_trim(&mut track, 500.0, 500.0).expect("trim");
        assert_eq!(track.len(), 3, "two cut points plus the middle point");
        for point in &track {
            assert_ne!(point.coord.lon, 0.0, "start point must be gone");
            assert_ne!(point.coord.lon, 0.099, "end point must be gone");
            assert!(point.time_unix_s.is_none());
        }
        assert_eq!(track[0].elapsed_s, Some(0.0));

        // A loop that passes 6.8 m from its start mid-track must lose that
        // point too: it lies within the start trim radius of the original
        // first point, even though it is ~4 km along the track.
        let start = Coord { lat: 0.0, lon: 0.0 };
        let north = |meters: f64| 0.0 + meters / 111_320.0;
        let mut loop_track = vec![
            // Start at home...
            TrackPoint {
                coord: start,
                elevation_m: None,
                time_unix_s: Some(0),
                elapsed_s: None,
            },
            // ...walk 2 km out...
            TrackPoint {
                coord: Coord {
                    lat: north(2_000.0),
                    lon: 0.0,
                },
                elevation_m: None,
                time_unix_s: Some(600),
                elapsed_s: None,
            },
            // ...loop back to within 6.8 m of the start...
            TrackPoint {
                coord: Coord {
                    lat: north(6.8),
                    lon: 0.0,
                },
                elevation_m: None,
                time_unix_s: Some(1_200),
                elapsed_s: None,
            },
            // ...and finish 2 km east.
            TrackPoint {
                coord: Coord {
                    lat: 0.0,
                    lon: 2_000.0 / 111_320.0,
                },
                elevation_m: None,
                time_unix_s: Some(1_800),
                elapsed_s: None,
            },
        ];
        apply_privacy_trim(&mut loop_track, 500.0, 500.0).expect("trim");
        // The point 6.8 m from the start is not in the retained set.
        assert!(loop_track
            .iter()
            .all(|p| (p.coord.lat - north(6.8)).abs() > 1e-9));
    }

    #[test]
    fn privacy_trim_errors_on_single_point_track() {
        let mut track = vec![TrackPoint {
            coord: Coord { lat: 0.0, lon: 0.0 },
            elevation_m: None,
            time_unix_s: Some(0),
            elapsed_s: None,
        }];
        let err = apply_privacy_trim(&mut track, 300.0, 300.0).unwrap_err();
        assert!(
            matches!(err, GpxError::TrimExceedsTrack { .. }),
            "got {err:?}"
        );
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

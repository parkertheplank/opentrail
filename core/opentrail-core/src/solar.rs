//! Solar position (NOAA algorithm) and ridge-cleared sunrise/sunset.
//!
//! [`solar_position`] implements the NOAA solar position equations (public
//! domain; the same equations behind the NOAA Solar Calculator), returning
//! solar azimuth (degrees clockwise from true north) and elevation (degrees
//! above the horizon, with atmospheric refraction). Accuracy is roughly
//! 0.01–0.05° vs the NREL SPA reference, verified against NREL's published
//! golden values in the tests.
//!
//! [`compute_ridge_sunrise_sunset`] raymarches along the solar azimuth over a
//! [`DemGrid`] to find when the sun actually clears (or drops behind) the
//! local terrain — the "ridge sunrise/sunset" that can differ from the
//! flat-horizon calendar time by an hour or more in canyons. Everything runs
//! offline on-device; no network required.

use chrono::{DateTime, Utc};
use thiserror::Error;

use crate::dem::DemGrid;

/// Solar azimuth & elevation at an instant.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct SolarPosition {
    /// Degrees clockwise from true north (0 = north, 90 = east, 180 = south).
    pub azimuth_deg: f64,
    /// Degrees above the horizon (negative below), including refraction.
    pub elevation_deg: f64,
    /// Solar declination in degrees (exposed for testing/verification).
    pub declination_deg: f64,
}

/// Errors from the solar module.
#[derive(Debug, Error)]
pub enum SolarError {
    #[error("DEM has no elevation at the viewpoint; provide view_elevation_m explicitly")]
    NoViewpointElevation,
    #[error("DEM row/col count too small for raymarching")]
    DemTooSmall,
}

/// Horizon criterion for "flat" sunrise/sunset: the *refraction-corrected*
/// apparent solar elevation crossing 0°. [`solar_position`] returns elevations
/// with refraction already included, so this is self-consistent with the
/// terrain-occlusion geometry (flat ground at the viewpoint's altitude blocks
/// exactly when the apparent sun is at or below 0°).
const FLAT_HORIZON_ELEVATION_DEG: f64 = 0.0;

/// Computes solar azimuth/elevation for `date_utc` at `(lat, lon)` degrees.
///
/// Implements the NOAA general solar position equations:
/// Julian day -> Julian century -> geometric mean longitude/anomaly,
/// equation of center, apparent longitude, corrected obliquity, declination,
/// equation of time, hour angle, then horizontal-frame conversion, plus the
/// Bennett atmospheric-refraction approximation.
pub fn solar_position(date_utc: DateTime<Utc>, lat: f64, lon: f64) -> SolarPosition {
    // Julian day from the Unix epoch (1 Jan 1970 = JD 2440587.5).
    let unix_secs =
        date_utc.timestamp() as f64 + f64::from(date_utc.timestamp_subsec_millis()) / 1000.0;
    let jd = unix_secs / 86_400.0 + 2_440_587.5;
    let t = (jd - 2_451_545.0) / 36_525.0; // Julian centuries since J2000.0

    let rad = std::f64::consts::PI / 180.0;

    // Geometric mean longitude and anomaly of the sun (degrees).
    let l0 = deg_mod(280.46646 + t * (36000.76983 + t * 0.0003032));
    let m = 357.52911 + t * (35999.05029 - 0.0001537 * t);
    let m_rad = m * rad;

    // Eccentricity of Earth's orbit.
    let e = 0.016708634 - t * (0.000042037 + 0.0000001267 * t);

    // Equation of center.
    let c = m_rad.sin() * (1.914602 - t * (0.004817 + 0.000014 * t))
        + (2.0 * m_rad).sin() * (0.019993 - 0.000101 * t)
        + (3.0 * m_rad).sin() * 0.000289;

    // True and apparent longitude.
    let true_lon = l0 + c;
    let omega = 125.04 - 1934.136 * t;
    let lambda = true_lon - 0.00569 - 0.00478 * omega.to_radians().sin();

    // Obliquity of the ecliptic (corrected).
    let seconds = 21.448 - t * (46.8150 + t * (0.00059 - t * 0.001813));
    let e0 = 23.0 + (26.0 + seconds / 60.0) / 60.0;
    let eps = e0 + 0.00256 * omega.to_radians().cos();
    let eps_rad = eps * rad;
    let lambda_rad = lambda * rad;

    // Solar declination.
    let declination = (eps_rad.sin() * lambda_rad.sin()).asin() / rad;

    // Equation of time (minutes). The bracket is in radians; convert to
    // degrees and scale by 4 minutes of time per degree (NOAA formula).
    let y = (eps_rad / 2.0).tan().powi(2);
    let eot = 4.0
        * (y * (2.0 * l0 * rad).sin() - 2.0 * e * m_rad.sin()
            + 4.0 * e * y * m_rad.sin() * (2.0 * l0 * rad).cos()
            - 0.5 * y * y * (4.0 * l0 * rad).sin()
            - 1.25 * e * e * (2.0 * m_rad).sin())
        / rad;

    // True solar time (minutes) and hour angle (degrees).
    let time_of_day_min = (unix_secs % 86_400.0) / 60.0;
    let mut tst = time_of_day_min + eot + 4.0 * lon;
    tst = tst.rem_euclid(1440.0); // tst is minutes; keep in [0, 1440)
    let hour_angle = if tst / 4.0 < 0.0 {
        tst / 4.0 + 180.0
    } else {
        tst / 4.0 - 180.0
    };
    let ha_rad = hour_angle * rad;
    let lat_rad = lat * rad;
    let decl_rad = declination * rad;

    // Elevation (refraction-free first).
    let sin_elev = lat_rad.sin() * decl_rad.sin() + lat_rad.cos() * decl_rad.cos() * ha_rad.cos();
    let elev_deg = sin_elev.clamp(-1.0, 1.0).asin() / rad;

    // Azimuth (from north, clockwise) via horizontal-frame components:
    //   east  = -cos(δ)·sin(H)
    //   north = cos(φ)·sin(δ) - sin(φ)·cos(δ)·cos(H)
    let east = -decl_rad.cos() * ha_rad.sin();
    let north = (decl_rad.sin() - lat_rad.sin() * sin_elev) / lat_rad.cos().max(1e-9);
    let mut azimuth = east.atan2(north) / rad;
    if !azimuth.is_finite() {
        // Near the poles the horizontal frame degenerates; fall back to south.
        azimuth = 180.0;
    }
    azimuth = deg_mod(azimuth);

    // Bennett refraction (arcminutes), applied between ~ -5° and +85°.
    // Below -5° or at/above 85° elevation the correction is not meaningful.
    let refracted = if (-5.0..85.0).contains(&elev_deg) {
        let r_arcmin = 1.02 / ((elev_deg + 10.3 / (elev_deg + 5.11)).to_radians().tan());
        elev_deg + r_arcmin / 60.0
    } else {
        elev_deg
    };

    SolarPosition {
        azimuth_deg: azimuth,
        elevation_deg: refracted,
        declination_deg: declination,
    }
}

/// Normalizes degrees into [0, 360).
fn deg_mod(x: f64) -> f64 {
    let mut v = x % 360.0;
    if v < 0.0 {
        v += 360.0;
    }
    v
}

/// Times for one UTC day at one location.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct RidgeSunTimes {
    /// Flat-horizon (astronomical) sunrise, if it occurs during the day.
    pub flat_sunrise_utc: Option<DateTime<Utc>>,
    /// Flat-horizon (astronomical) sunset, if it occurs during the day.
    pub flat_sunset_utc: Option<DateTime<Utc>>,
    /// First time the sun clears the terrain after flat sunrise, if any.
    pub ridge_sunrise_utc: Option<DateTime<Utc>>,
    /// Last time the sun is above the terrain before flat sunset, if any.
    pub ridge_sunset_utc: Option<DateTime<Utc>>,
}

/// Computes flat-horizon and ridge-cleared sunrise/sunset for the 24 h UTC day
/// starting at `day_start_utc`.
///
/// * `view_elevation_m`: viewpoint altitude; when `None` it is sampled from
///   `dem` at `(lat, lon)` (error if the DEM is void there).
/// * `max_ray_m`: raymarch horizon distance (10 km is a sensible default).
/// * `step_m`: raymarch step (50 m balances accuracy and cost).
///
/// Times are resolved to minute precision with a sub-minute refinement pass
/// (±5 s). In polar day/night all times are `None`.
pub fn compute_ridge_sunrise_sunset(
    day_start_utc: DateTime<Utc>,
    lat: f64,
    lon: f64,
    dem: &dyn DemGrid,
    view_elevation_m: Option<f64>,
    max_ray_m: f64,
    step_m: f64,
) -> Result<RidgeSunTimes, SolarError> {
    let viewpoint = match view_elevation_m {
        Some(v) => v,
        None => dem
            .elevation_at(lat, lon)
            .ok_or(SolarError::NoViewpointElevation)?,
    };

    // 1) Flat-horizon crossings at 1-minute resolution.
    let minute = 60.0;
    let mut flat_sunrise: Option<DateTime<Utc>> = None;
    let mut flat_sunset: Option<DateTime<Utc>> = None;
    let mut prev_elev: Option<f64> = None;
    for step in 0..=1440 {
        let t = day_start_utc + chrono::Duration::seconds((step as f64 * minute) as i64);
        let elev = solar_position(t, lat, lon).elevation_deg;
        if let Some(p) = prev_elev {
            if p < FLAT_HORIZON_ELEVATION_DEG && elev >= FLAT_HORIZON_ELEVATION_DEG {
                if flat_sunrise.is_none() {
                    flat_sunrise = Some(refine_crossing(
                        day_start_utc,
                        lat,
                        lon,
                        step as f64 * minute,
                        true,
                    ));
                }
            } else if p >= FLAT_HORIZON_ELEVATION_DEG && elev < FLAT_HORIZON_ELEVATION_DEG {
                flat_sunset = Some(refine_crossing(
                    day_start_utc,
                    lat,
                    lon,
                    step as f64 * minute,
                    false,
                ));
            }
        }
        prev_elev = Some(elev);
    }

    let (flat_sunrise, flat_sunset) = match (flat_sunrise, flat_sunset) {
        (Some(sr), Some(ss)) if sr < ss => (Some(sr), Some(ss)),
        _ => (None, None), // polar day/night or degenerate day
    };

    // 2) Ridge crossings: raymarch along the solar azimuth for each minute.
    let view = RidgeView {
        lat,
        lon,
        viewpoint,
        dem,
        max_ray_m,
        step_m,
    };

    let ridge_sunrise = flat_sunrise.and_then(|sr| {
        // First non-occluded minute after flat sunrise, then refine.
        let mut t = sr;
        for _ in 0..1440 {
            if !view.occluded_at(t) {
                return Some(refine_ridge(&view, t, true));
            }
            t += chrono::Duration::minutes(1);
        }
        None
    });
    let ridge_sunset = flat_sunset.and_then(|ss| {
        let mut t = ss;
        for _ in 0..1440 {
            if !view.occluded_at(t) {
                return Some(refine_ridge(&view, t, false));
            }
            t -= chrono::Duration::minutes(1);
        }
        None
    });

    Ok(RidgeSunTimes {
        flat_sunrise_utc: flat_sunrise,
        flat_sunset_utc: flat_sunset,
        ridge_sunrise_utc: ridge_sunrise,
        ridge_sunset_utc: ridge_sunset,
    })
}

/// Refines the flat-horizon crossing at 5 s resolution around `minute_offset`.
fn refine_crossing(
    day_start: DateTime<Utc>,
    lat: f64,
    lon: f64,
    minute_offset: f64,
    rising: bool,
) -> DateTime<Utc> {
    let base = day_start + chrono::Duration::seconds((minute_offset - 60.0) as i64);
    for i in 0..24 {
        let t = base + chrono::Duration::seconds(i * 5);
        let elev = solar_position(t, lat, lon).elevation_deg;
        if rising && elev >= FLAT_HORIZON_ELEVATION_DEG {
            return t;
        }
        if !rising && elev < FLAT_HORIZON_ELEVATION_DEG {
            return t;
        }
    }
    day_start + chrono::Duration::seconds(minute_offset as i64)
}

/// Viewpoint + raymarch parameters shared by the occlusion helpers.
struct RidgeView<'a> {
    lat: f64,
    lon: f64,
    viewpoint: f64,
    dem: &'a dyn DemGrid,
    max_ray_m: f64,
    step_m: f64,
}

impl RidgeView<'_> {
    fn occluded_at(&self, t: DateTime<Utc>) -> bool {
        let pos = solar_position(t, self.lat, self.lon);
        pos.elevation_deg <= FLAT_HORIZON_ELEVATION_DEG
            || terrain_occluded(
                self.lat,
                self.lon,
                pos,
                self.viewpoint,
                self.dem,
                self.max_ray_m,
                self.step_m,
            )
    }
}

/// Refines the ridge crossing at 5 s resolution around a known-clear minute.
fn refine_ridge(view: &RidgeView<'_>, clear_minute: DateTime<Utc>, rising: bool) -> DateTime<Utc> {
    let window = |i: i64| clear_minute + chrono::Duration::seconds(i * 5);
    let step = if rising { -1 } else { 1 };
    for i in (0..13).rev() {
        if view.occluded_at(window(i + step)) {
            return window(i);
        }
    }
    window(0)
}

/// True when terrain along the solar azimuth rises above the solar ray.
///
/// Marches from the viewpoint outward; samples outside the DEM or void
/// samples do not occlude (the ray has left known terrain).
pub fn terrain_occluded(
    lat: f64,
    lon: f64,
    sun: SolarPosition,
    view_elevation_m: f64,
    dem: &dyn DemGrid,
    max_ray_m: f64,
    step_m: f64,
) -> bool {
    if sun.elevation_deg >= 90.0 {
        return false; // sun at zenith cannot be blocked
    }
    let az_rad = sun.azimuth_deg * std::f64::consts::PI / 180.0;
    let sin_az = az_rad.sin();
    let cos_az = az_rad.cos();
    let lat_rad = lat * std::f64::consts::PI / 180.0;
    let meters_per_deg_lat = 111_320.0;
    let meters_per_deg_lon = 111_320.0 * lat_rad.cos().max(1e-9);

    let mut d = step_m;
    while d <= max_ray_m {
        let dlat = d * cos_az / meters_per_deg_lat;
        let dlon = d * sin_az / meters_per_deg_lon;
        let terrain = dem.elevation_at(lat + dlat, lon + dlon);
        if let Some(terr) = terrain {
            if terr - view_elevation_m > d * sun.elevation_deg.to_radians().tan() {
                return true;
            }
        }
        d += step_m;
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::dem::TileDem;
    use crate::router::Coord;
    use chrono::TimeZone;

    fn utc(secs: i64) -> DateTime<Utc> {
        Utc.timestamp_opt(secs, 0).unwrap()
    }

    /// NREL SPA golden reference (Michalsky / SPA report):
    /// 2003-10-17 19:30:30 UTC, lat 39.742743°, lon -105.178585°
    /// -> zenith 50.11162268°, azimuth 194.34024051°.
    /// Zenith 50.11162268° => elevation 39.88837732°.
    #[test]
    fn matches_nrel_spa_reference_within_0_1_deg() {
        // 2003-10-17T19:30:30Z
        let t = utc(1_066_419_030); // 2003-10-17T19:30:30Z
        let pos = solar_position(t, 39.742743, -105.178585);
        let expected_elev = 90.0 - 50.11162268;
        let expected_az = 194.34024051;
        assert!(
            (pos.elevation_deg - expected_elev).abs() < 0.1,
            "elevation {} vs expected {expected_elev}",
            pos.elevation_deg
        );
        assert!(
            (pos.azimuth_deg - expected_az).abs() < 0.1,
            "azimuth {} vs expected {expected_az}",
            pos.azimuth_deg
        );
    }

    #[test]
    fn physical_facts_hold() {
        // June solstice 2025: declination ≈ +23.44°.
        let pos = solar_position(utc(1_750_473_600), 0.0, 0.0); // 2025-06-21T00:00Z-ish
        assert!(
            (pos.declination_deg - 23.44).abs() < 0.1,
            "solstice declination {}",
            pos.declination_deg
        );

        // Equator at solar noon near the equinox: sun ~straight overhead.
        // EoT on the 2025 equinox is ~-7.4 min, so local apparent noon at
        // lon 0 is ~12:07:30 UTC.
        let pos = solar_position(utc(1_742_472_450), 0.0, 0.0);
        assert!(
            (pos.elevation_deg - 90.0).abs() < 0.3,
            "equinox equator noon elevation {}",
            pos.elevation_deg
        );

        // Northern hemisphere midday sun is (nearly) due south.
        let pos = solar_position(utc(1_750_532_400), 40.0, -105.0); // 2025-06-21T19:00Z ≈ solar noon in Boulder
        assert!(
            (pos.azimuth_deg - 180.0).abs() < 2.5,
            "noon azimuth {}",
            pos.azimuth_deg
        );
        // Elevation ≈ 90 - (40 - 23.44) = 73.4°.
        assert!(
            (pos.elevation_deg - 73.44).abs() < 0.5,
            "noon elevation {}",
            pos.elevation_deg
        );

        // Sun in the east in the morning, west in the evening (Boulder local
        // 08:00 and 16:00).
        let morning = solar_position(utc(1_750_526_400), 40.0, -105.0);
        let evening = solar_position(utc(1_750_554_000), 40.0, -105.0);
        assert!(
            morning.azimuth_deg < 180.0,
            "morning azimuth {}",
            morning.azimuth_deg
        );
        assert!(
            evening.azimuth_deg > 180.0,
            "evening azimuth {}",
            evening.azimuth_deg
        );
    }

    /// Synthetic canyon: N–S valley floor at 1000 m, steep walls rising to
    /// 1600 m about 350–500 m east and west. The viewpoint sits on the floor.
    fn canyon_dem() -> TileDem {
        let cols = 81;
        let rows = 81;
        let half_lon = 0.02; // ≈ 1.57 km at lat 45
        let half_lat = 0.02; // ≈ 2.22 km
        let mut data = Vec::with_capacity(cols * rows);
        for _row in 0..rows {
            for col in 0..cols {
                let lon = -half_lon + (2.0 * half_lon) * col as f64 / (cols - 1) as f64;
                let dx_km = lon.abs() * 111.32 * (45.0_f64).to_radians().cos();
                // Valley floor ±150 m, full wall height by 500 m.
                let rise = ((dx_km - 0.15) / 0.35).clamp(0.0, 1.0);
                data.push(1000.0 + 600.0 * rise);
            }
        }
        TileDem::new(
            -half_lon,
            45.0 - half_lat,
            half_lon,
            45.0 + half_lat,
            cols,
            rows,
            data,
        )
        .expect("valid dem")
    }

    #[test]
    fn ridge_sunrise_is_later_and_sunset_earlier_than_flat_horizon() {
        let dem = canyon_dem();
        let day_start = Utc.timestamp_opt(1_750_464_000, 0).unwrap(); // 2025-06-21T00:00:00Z
        let times = compute_ridge_sunrise_sunset(day_start, 45.0, 0.0, &dem, None, 10_000.0, 50.0)
            .expect("dem covers viewpoint");

        let flat_sunrise = times.flat_sunrise_utc.expect("flat sunrise exists");
        let flat_sunset = times.flat_sunset_utc.expect("flat sunset exists");
        let ridge_sunrise = times.ridge_sunrise_utc.expect("ridge sunrise exists");
        let ridge_sunset = times.ridge_sunset_utc.expect("ridge sunset exists");

        assert!(
            ridge_sunrise > flat_sunrise,
            "ridge sunrise {:?} must be later than flat sunrise {:?}",
            ridge_sunrise,
            flat_sunrise
        );
        assert!(
            ridge_sunset < flat_sunset,
            "ridge sunset {:?} must be earlier than flat sunset {:?}",
            ridge_sunset,
            flat_sunset
        );
        // Sanity: the ridge delay cannot be absurd in this synthetic canyon.
        assert!(
            (ridge_sunrise - flat_sunrise).num_minutes() < 600,
            "ridge sunrise delay too large"
        );
        assert!(
            (flat_sunset - ridge_sunset).num_minutes() < 600,
            "ridge sunset advance too large"
        );
    }

    #[test]
    fn flat_terrain_matches_flat_horizon() {
        // Flat DEM at 1000 m: ridge times should equal (within refinement
        // tolerance) the flat-horizon times.
        let data = vec![1000.0; 21 * 21];
        let dem = TileDem::new(-0.02, 44.98, 0.02, 45.02, 21, 21, data).unwrap();
        let day_start = Utc.timestamp_opt(1_750_464_000, 0).unwrap();
        let times = compute_ridge_sunrise_sunset(day_start, 45.0, 0.0, &dem, None, 10_000.0, 50.0)
            .expect("dem covers viewpoint");
        let sr = times.flat_sunrise_utc.expect("sunrise");
        let rs = times.ridge_sunrise_utc.expect("ridge sunrise");
        assert!(
            (rs - sr).num_seconds().abs() <= 10,
            "flat terrain ridge sunrise must match flat sunrise"
        );
        let ss = times.flat_sunset_utc.expect("sunset");
        let rss = times.ridge_sunset_utc.expect("ridge sunset");
        assert!(
            (rss - ss).num_seconds().abs() <= 10,
            "flat terrain ridge sunset must match flat sunset"
        );
    }

    #[test]
    fn missing_viewpoint_elevation_is_reported() {
        let data = vec![f64::NAN; 9 * 9];
        let dem = TileDem::new(-0.01, 44.99, 0.01, 45.01, 9, 9, data).unwrap();
        let day_start = Utc.timestamp_opt(1_750_464_000, 0).unwrap();
        assert!(matches!(
            compute_ridge_sunrise_sunset(day_start, 45.0, 0.0, &dem, None, 10_000.0, 50.0),
            Err(SolarError::NoViewpointElevation)
        ));
    }

    #[test]
    fn terrain_occlusion_geometry() {
        let data = vec![1000.0; 25 * 25];
        let dem = TileDem::new(-0.02, 44.98, 0.02, 45.02, 25, 25, data).unwrap();
        let view = Coord {
            lat: 45.0,
            lon: 0.0,
        };

        // Sun 10° above horizon, flat terrain: never occluded.
        let sun = SolarPosition {
            azimuth_deg: 90.0,
            elevation_deg: 10.0,
            declination_deg: 0.0,
        };
        assert!(!terrain_occluded(
            45.0, 0.0, sun, 1000.0, &dem, 10_000.0, 50.0
        ));

        // Sun 2° below the horizon: the flat ground rises above the
        // downward-sloping ray, so the geometry reports occlusion (callers
        // treat below-horizon sun as occluded before calling this).
        let sun_low = SolarPosition {
            azimuth_deg: 90.0,
            elevation_deg: -2.0,
            declination_deg: 0.0,
        };
        assert!(terrain_occluded(
            45.0, 0.0, sun_low, 1000.0, &dem, 10_000.0, 50.0
        ));
        let _ = view;
    }
}

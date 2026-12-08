//! Terrain (DEM) decoding, elevation profiles, and barometer/DEM fusion.
//!
//! OpenTrail stores terrain as RGB *Terrarium-encoded* elevation tiles (see
//! [`decode_terrarium_rgb`]). From those grids we compute elevation profiles
//! with vertical hysteresis (so sensor noise does not fabricate climbing) and
//! fuse high-precision barometer deltas with the drift-free DEM.

use crate::router::{BoundingBox, Coord};

/// Decodes an RGB Terrarium elevation tile pixel into elevation in meters.
///
/// Terrarium encoding: `elevation = (R * 256 + G + B / 256) - 32768`.
pub fn decode_terrarium_rgb(r: u8, g: u8, b: u8) -> f64 {
    f64::from(r) * 256.0 + f64::from(g) + f64::from(b) / 256.0 - 32_768.0
}

/// A regular grid of elevation samples.
///
/// Implementations expose raw cell access; [`DemGrid::elevation_at`] performs
/// bilinear interpolation between the four surrounding cells.
pub trait DemGrid {
    /// Geographic bounds of the grid.
    fn bounds(&self) -> BoundingBox;

    /// Number of columns (longitude direction).
    fn cols(&self) -> usize;

    /// Number of rows (latitude direction).
    fn rows(&self) -> usize;

    /// Raw elevation sample at cell `(col, row)` in meters. Row 0 is the
    /// *maximum* latitude edge (north), matching raster tile conventions.
    /// Returns `f64::NAN` for void cells.
    fn cell(&self, col: usize, row: usize) -> f64;

    /// Degrees of latitude and longitude per cell.
    fn cell_size(&self) -> (f64, f64) {
        let b = self.bounds();
        (
            (b.max_lat - b.min_lat) / (self.rows().max(2) - 1) as f64,
            (b.max_lon - b.min_lon) / (self.cols().max(2) - 1) as f64,
        )
    }

    /// Bilinear-interpolated elevation at `(lat, lon)` in meters, or `None`
    /// when the point lies outside the grid or touches void cells.
    fn elevation_at(&self, lat: f64, lon: f64) -> Option<f64> {
        let b = self.bounds();
        if !(lat >= b.min_lat && lat <= b.max_lat && lon >= b.min_lon && lon <= b.max_lon) {
            return None;
        }
        let (dlat, dlon) = self.cell_size();
        if dlat <= 0.0 || dlon <= 0.0 {
            return None;
        }
        // Fractional row/col, row 0 at max_lat.
        let frow = (b.max_lat - lat) / dlat;
        let fcol = (lon - b.min_lon) / dlon;
        let max_row = self.rows() as f64 - 1.0;
        let max_col = self.cols() as f64 - 1.0;
        let r0 = (frow.floor() as usize).min(self.rows() - 1);
        let c0 = (fcol.floor() as usize).min(self.cols() - 1);
        let r1 = (r0 + 1).min(self.rows() - 1);
        let c1 = (c0 + 1).min(self.cols() - 1);
        let fr = (frow - frow.floor())
            .clamp(0.0, 1.0)
            .min(max_row - frow.floor().min(max_row));
        let fc = (fcol - fcol.floor())
            .clamp(0.0, 1.0)
            .min(max_col - fcol.floor().min(max_col));
        let e00 = self.cell(c0, r0);
        let e10 = self.cell(c1, r0);
        let e01 = self.cell(c0, r1);
        let e11 = self.cell(c1, r1);
        if [e00, e10, e01, e11].iter().any(|e| !e.is_finite()) {
            return None;
        }
        let top = e00 * (1.0 - fc) + e10 * fc;
        let bottom = e01 * (1.0 - fc) + e11 * fc;
        Some(top * (1.0 - fr) + bottom * fr)
    }
}

/// A simple in-memory [`DemGrid`], row-major, row 0 at maximum latitude.
#[derive(Debug, Clone, PartialEq)]
pub struct TileDem {
    bounds: BoundingBox,
    cols: usize,
    rows: usize,
    data: Vec<f64>,
}

impl TileDem {
    /// Builds a grid. `data` has `rows * cols` samples, row-major, row 0 at
    /// the maximum latitude. Invalid lengths are rejected.
    pub fn new(
        min_lon: f64,
        min_lat: f64,
        max_lon: f64,
        max_lat: f64,
        cols: usize,
        rows: usize,
        data: Vec<f64>,
    ) -> Result<TileDem, String> {
        if data.len() != cols * rows {
            return Err(format!(
                "TileDem data length {} does not match {} cols x {} rows",
                data.len(),
                cols,
                rows
            ));
        }
        Ok(TileDem {
            bounds: BoundingBox {
                min_lat,
                min_lon,
                max_lat,
                max_lon,
            },
            cols,
            rows,
            data,
        })
    }
}

impl DemGrid for TileDem {
    fn bounds(&self) -> BoundingBox {
        self.bounds
    }

    fn cols(&self) -> usize {
        self.cols
    }

    fn rows(&self) -> usize {
        self.rows
    }

    fn cell(&self, col: usize, row: usize) -> f64 {
        self.data[row * self.cols + col]
    }
}

/// Summary statistics of an elevation profile.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ElevationProfile {
    /// Total horizontal distance in meters.
    pub total_distance_m: f64,
    /// Cumulative elevation gain (uphill) in meters, after hysteresis.
    pub gain_m: f64,
    /// Cumulative elevation loss (downhill) in meters, after hysteresis.
    pub loss_m: f64,
    pub min_elevation_m: f64,
    pub max_elevation_m: f64,
    /// Steepest uphill grade along the profile (fraction, e.g. 0.35 = 35%).
    pub max_grade: f64,
    /// 90th percentile of |grade| across segments of at least 5 m.
    pub p90_grade: f64,
}

/// Computes an elevation profile along `points` sampled from `dem`.
///
/// * Distances are geodesic (haversine), cumulative along the track.
/// * Elevations come from `dem`; missing samples carry the last known value.
/// * `hysteresis_m` is the vertical dead-band: elevation changes smaller than
///   the dead-band relative to the current anchor do not count as gain/loss.
///   The default (4.0 m) suits fused barometer-quality data; DEM-only profiles
///   in noisy terrain should use a hysteresis larger than the noise amplitude.
pub fn compute_elevation_profile(
    points: &[Coord],
    dem: &dyn DemGrid,
    hysteresis_m: f64,
) -> ElevationProfile {
    let empty = ElevationProfile {
        total_distance_m: 0.0,
        gain_m: 0.0,
        loss_m: 0.0,
        min_elevation_m: 0.0,
        max_elevation_m: 0.0,
        max_grade: 0.0,
        p90_grade: 0.0,
    };
    if points.len() < 2 {
        return empty;
    }

    // Cumulative distance + sampled elevations.
    let mut distances = Vec::with_capacity(points.len());
    let mut elevations = Vec::with_capacity(points.len());
    let mut cum = 0.0;
    let mut last_elev: Option<f64> = None;
    distances.push(0.0);
    elevations.push(dem.elevation_at(points[0].lat, points[0].lon));
    for pair in points.windows(2) {
        cum += pair[0].distance_m(pair[1]);
        distances.push(cum);
        let e = dem.elevation_at(pair[1].lat, pair[1].lon);
        elevations.push(e);
        if e.is_some() {
            last_elev = e;
        }
    }
    let total = cum;
    let elevations: Vec<f64> = elevations
        .into_iter()
        .map(|e| e.or(last_elev).unwrap_or(0.0))
        .collect();

    // Raw min/max (unfiltered view of the terrain).
    let min_elevation = elevations.iter().cloned().fold(f64::INFINITY, f64::min);
    let max_elevation = elevations.iter().cloned().fold(f64::NEG_INFINITY, f64::max);

    // Hysteresis filter: maintain an anchor; only count gain/loss and move the
    // anchor when a sample departs from it by more than the dead-band. This
    // makes small oscillations free while preserving real climbs/descents.
    let mut gain = 0.0;
    let mut loss = 0.0;
    let mut anchor = elevations[0];
    let mut filtered: Vec<f64> = Vec::with_capacity(elevations.len());
    filtered.push(anchor);
    for &e in &elevations[1..] {
        if e - anchor >= hysteresis_m {
            gain += e - anchor;
            anchor = e;
        } else if anchor - e >= hysteresis_m {
            loss += anchor - e;
            anchor = e;
        }
        filtered.push(anchor);
    }

    // Grades from the filtered series.
    let mut grades: Vec<f64> = Vec::new();
    let mut max_grade = 0.0_f64;
    for i in 1..points.len() {
        let seg = distances[i] - distances[i - 1];
        if seg < 5.0 {
            continue;
        }
        let grade = (filtered[i] - filtered[i - 1]) / seg;
        if grade.is_finite() {
            max_grade = max_grade.max(grade);
            grades.push(grade.abs());
        }
    }
    grades.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    let p90 = if grades.is_empty() {
        0.0
    } else {
        let idx = ((grades.len() as f64 * 0.9).ceil() as usize).min(grades.len()) - 1;
        grades[idx]
    };

    ElevationProfile {
        total_distance_m: total,
        gain_m: gain,
        loss_m: loss,
        min_elevation_m: if min_elevation.is_finite() {
            min_elevation
        } else {
            0.0
        },
        max_elevation_m: if max_elevation.is_finite() {
            max_elevation
        } else {
            0.0
        },
        max_grade,
        p90_grade: p90,
    }
}

/// Default vertical hysteresis for fused (barometer-quality) elevation data.
pub const DEFAULT_HYSTERESIS_M: f64 = 4.0;

/// Complementary barometer + DEM altitude fusion.
///
/// The barometer provides ~0.3 m short-term precision but drifts with weather
/// fronts; the DEM is drift-free but coarse. The filter propagates the fused
/// altitude mostly with barometer deltas and pulls it slowly toward the DEM:
///
/// `fused += (1 - alpha) * (baro_now - baro_prev)` then
/// `fused += alpha * (dem_now - fused)`.
///
/// With `alpha` ≈ 0.05, a barometer drifting ~1 m per 10 updates is corrected
/// within a few meters while sub-meter barometer noise is preserved.
#[derive(Debug, Clone)]
pub struct BaroDemFusion {
    alpha: f64,
    prev_baro_m: Option<f64>,
    fused_m: Option<f64>,
}

impl BaroDemFusion {
    /// Creates a fusion filter. `dem_anchor_alpha` is clamped to (0, 1]; it is
    /// the fraction of the DEM correction applied per update.
    pub fn new(dem_anchor_alpha: f64) -> BaroDemFusion {
        let alpha = dem_anchor_alpha.clamp(0.001, 1.0);
        BaroDemFusion {
            alpha,
            prev_baro_m: None,
            fused_m: None,
        }
    }

    /// Ingests one barometer sample and the DEM elevation at the current
    /// position, returning the fused altitude in meters. The first call
    /// initializes on the DEM value (drift-free absolute anchor).
    pub fn update(&mut self, baro_altitude_m: f64, dem_altitude_m: f64) -> f64 {
        match (self.prev_baro_m, self.fused_m) {
            (None, _) | (_, None) => {
                self.prev_baro_m = Some(baro_altitude_m);
                self.fused_m = Some(dem_altitude_m);
                dem_altitude_m
            }
            (Some(prev_baro), Some(fused)) => {
                let delta = baro_altitude_m - prev_baro;
                let mut next = fused + (1.0 - self.alpha) * delta;
                next += self.alpha * (dem_altitude_m - next);
                self.prev_baro_m = Some(baro_altitude_m);
                self.fused_m = Some(next);
                next
            }
        }
    }

    /// Current fused altitude, once initialized.
    pub fn fused(&self) -> Option<f64> {
        self.fused_m
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::router::Coord;

    fn coord(lat: f64, lon: f64) -> Coord {
        Coord { lat, lon }
    }

    #[test]
    fn decodes_terrarium_reference_values() {
        // (R*256 + G + B/256) - 32768
        assert_eq!(decode_terrarium_rgb(0, 0, 0), -32_768.0);
        assert_eq!(decode_terrarium_rgb(128, 0, 0), 0.0);
        assert_eq!(decode_terrarium_rgb(0, 0, 128), -32_767.5);
        assert_eq!(
            decode_terrarium_rgb(255, 255, 255),
            32_767.0 + 255.0 / 256.0
        );
        assert_eq!(decode_terrarium_rgb(129, 96, 0), 352.0);
    }

    /// 3x3 grid from 1000 m (SW) to 1008 m (NE), linear in both axes:
    /// elevation = 1000 + 2·(x/2) + 2·(y/2), so x and y each contribute 4 m.
    fn ramp_dem() -> TileDem {
        let mut data = Vec::new();
        for row in 0..3 {
            for col in 0..3 {
                data.push(1000.0 + 2.0 * col as f64 + 2.0 * row as f64);
            }
        }
        // Rows go N->S: row 0 must be the top (north = max elevation).
        // Reverse row-wise (in 3-element chunks), preserving column order.
        for chunk in data.chunks_mut(3) {
            chunk.reverse();
        }
        data.reverse();
        TileDem::new(0.0, 0.0, 2.0, 2.0, 3, 3, data).unwrap()
    }

    #[test]
    fn bilinear_interpolates_exactly_on_linear_grid() {
        let dem = ramp_dem();
        // Center of the grid is the average of all corners.
        assert!((dem.elevation_at(1.0, 1.0).unwrap() - 1004.0).abs() < 1e-9);
        assert!((dem.elevation_at(0.5, 0.5).unwrap() - 1002.0).abs() < 1e-9);
        assert!((dem.elevation_at(2.0, 2.0).unwrap() - 1008.0).abs() < 1e-9);
        assert!(dem.elevation_at(2.5, 1.0).is_none(), "outside grid");
    }

    #[test]
    fn hysteresis_keeps_noise_from_inflating_gain() {
        // DEM noise of ±15 m is simulated by a wobbling grid over otherwise
        // flat terrain; track points traverse the oscillation.
        let mut data = Vec::new();
        for row in 0..21 {
            for col in 0..21 {
                let wave = 15.0 * (2.0 * std::f64::consts::PI * (col + row) as f64 / 6.0).sin();
                data.push(1000.0 + wave);
            }
        }
        let noisy_dem = TileDem::new(0.0, 0.0, 2.0, 2.0, 21, 21, data).expect("valid dem");
        let points: Vec<Coord> = (0..80)
            .map(|i| coord(0.0 + i as f64 * 0.025, 0.0 + i as f64 * 0.025))
            .collect();

        // With hysteresis larger than the noise amplitude (20 m > 15 m), the
        // oscillating terrain must not fabricate climbing.
        let profile = compute_elevation_profile(&points, &noisy_dem, 20.0);
        assert!(
            profile.gain_m < 20.0,
            "noisy flat terrain must not inflate gain: {}",
            profile.gain_m
        );
        assert!(
            profile.loss_m < 20.0,
            "noisy flat terrain must not inflate loss: {}",
            profile.loss_m
        );
    }

    #[test]
    fn hysteresis_preserves_real_climb() {
        // Steady 100 m climb over 1.1 km (2 m per ~22 m step, ~9% grade).
        let cols = 51;
        let rows = 2;
        let mut data = Vec::new();
        for _row in 0..rows {
            for col in 0..cols {
                data.push(1000.0 + 2.0 * col as f64);
            }
        }
        let dem = TileDem::new(0.0, 0.0, 0.01, 0.001, cols, rows, data).unwrap();
        let points: Vec<Coord> = (0..=50).map(|i| coord(0.0, 0.0002 * i as f64)).collect();
        let profile = compute_elevation_profile(&points, &dem, 4.0);
        // The filter staircase slightly distorts grades but keeps total gain.
        assert!(
            (profile.gain_m - 100.0).abs() < 10.0,
            "gain should be ~100 m, got {}",
            profile.gain_m
        );
        // Filtered-series grades are staircase-shaped: steps of 4 m over
        // ~22 m segments (~18%), zeros in between.
        assert!(
            profile.max_grade > 0.09 && profile.max_grade < 0.25,
            "max grade {}",
            profile.max_grade
        );
        assert!(profile.p90_grade > 0.0 && profile.p90_grade <= profile.max_grade + 1e-9);
        assert_eq!(profile.min_elevation_m, 1000.0);
        assert_eq!(profile.max_elevation_m, 1100.0);
    }

    #[test]
    fn fusion_corrects_barometer_weather_drift() {
        // Ground truth altitude is constant at 1500 m (DEM). The barometer
        // drifts upward by 0.1 m per update (weather front), totaling +20 m.
        let dem_alt = 1500.0;
        let mut fusion = BaroDemFusion::new(0.05);
        let mut baro = 1500.0;
        let mut worst = f64::MIN;
        for step in 0..200 {
            baro += 0.1;
            let fused = fusion.update(baro, dem_alt);
            worst = worst.max((fused - dem_alt).abs());
            let _ = step;
        }
        // Raw barometer ends 20 m off; the fused altitude must stay close.
        assert!(worst < 2.5, "fused drift error too large: {worst}");
        let fused = fusion.fused().unwrap();
        assert!(
            (fused - dem_alt).abs() < 2.0,
            "final fused error {}",
            fused - dem_alt
        );
    }

    #[test]
    fn fusion_rejects_barometer_jitter() {
        // Constant true altitude; barometer alternates ±0.3 m around truth.
        let dem_alt = 2000.0;
        let mut fusion = BaroDemFusion::new(0.05);
        let mut max_dev = 0.0_f64;
        for step in 0..100 {
            let baro = dem_alt + if step % 2 == 0 { 0.3 } else { -0.3 };
            let fused = fusion.update(baro, dem_alt);
            max_dev = max_dev.max((fused - dem_alt).abs());
        }
        assert!(max_dev < 0.6, "fused jitter too large: {max_dev}");
    }

    #[test]
    fn fusion_follows_real_climb_without_dem_drift() {
        // Ground truth climbs 1 m per update for 60 updates (60 m total).
        // The barometer tracks truth perfectly; the DEM is only sampled at the
        // start and end (500 m apart, coarse).
        let mut fusion = BaroDemFusion::new(0.05);
        let mut baro = 1000.0;
        let mut last_fused = 0.0;
        for step in 0..60 {
            baro += 1.0;
            let dem_here = if step < 30 { 1000.0 } else { 1060.0 };
            last_fused = fusion.update(baro, dem_here);
        }
        assert!(
            (last_fused - 1060.0).abs() < 6.0,
            "fused should track climb: {last_fused}"
        );
    }
}

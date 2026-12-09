//! Terrarium DEM PMTiles builder: GeoTIFF → `dem.pmtiles`.
//!
//! Reads a single-CRS GeoTIFF elevation raster (EPSG:4326 or EPSG:3857,
//! north-up, axis-aligned) with the maintained [`tiff`] crate, resamples it
//! into Web-Mercator XYZ tiles at the requested zoom range, encodes each tile
//! as a PNG in RGB *Terrarium* encoding
//! (`elevation = (R*256 + G + B/256) - 32768`, matching
//! `opentrail_core::dem::decode_terrarium_rgb`), and streams the tiles into a
//! PMTiles v3 archive with the [`pmtiles`] crate.
//!
//! Tiles are produced and written one at a time. The source GeoTIFF is
//! decoded **window by window** (TIFF strip or tile), and only a bounded FIFO
//! cache of decoded windows is held in memory (at most
//! [`MAX_CACHED_CHUNKS`] windows, 4 bytes per cell) — the full raster is
//! never materialized as `f64`, and no second full-size copy is made. Cells
//! missing from the source (nodata) are encoded as Terrarium nodata
//! `(R,G,B) = (0,0,0)`, which decodes to -32768.
//!
//! Sampling is nearest-cell in source-cell space, respecting the GeoTIFF
//! raster type: `PixelIsArea` rasters (the default) use the cell *containing*
//! the sample point; `PixelIsPoint` rasters use the cell whose *center* is
//! nearest, so a point raster is not shifted by half a cell.
//!
//! Antimeridian-crossing inputs are not supported and rejected explicitly:
//! the raster must span less than 360° of longitude and not cross ±180°
//! (including Web Mercator input east of 180°).

use std::collections::{HashMap, VecDeque};
use std::fs::File;
use std::io::{BufReader, BufWriter};
use std::path::{Path, PathBuf};

use png::Encoder as PngEncoder;
use tiff::decoder::{ChunkType, Decoder, DecodingResult};
use tiff::tags::Tag;

use pmtiles::{Compression, PmTilesWriter, TileCoord, TileId, TileType};

/// Tile size in pixels.
const TILE_SIZE: u32 = 256;
/// Terrarium nodata encoding: (R, G, B) = (0, 0, 0) decodes to -32768 m.
const TERRARIUM_NODATA: [u8; 3] = [0, 0, 0];
/// Maximum number of decoded TIFF strips/tiles held in the cache at once.
/// One cached window costs 4 bytes per cell (f32), so even 512×512 tiles stay
/// well under 200 MiB; small windows are effectively free.
const MAX_CACHED_CHUNKS: usize = 64;

/// Raster CRS parsed from the GeoTIFF GeoKeyDirectory.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum DemCrs {
    /// EPSG:4326 — geographic degrees.
    Wgs84,
    /// EPSG:3857 — Web Mercator meters.
    WebMercator,
}

/// Axis-aligned geotransform of the source raster.
#[derive(Debug, Clone, Copy)]
struct GeoTransform {
    crs: DemCrs,
    /// Model coordinate of raster point (0, 0): the west edge of cell (0, *)
    /// for `PixelIsArea`, or the center of cell (0, 0) for `PixelIsPoint`.
    x0: f64,
    /// Model coordinate of raster point (*, 0) (same convention as `x0`).
    y0: f64,
    /// Cell size along X.
    dx: f64,
    /// Cell size along Y (positive).
    dy: f64,
    width: usize,
    height: usize,
    /// GeoTIFF raster type: false = PixelIsArea (default), true =
    /// PixelIsPoint.
    point: bool,
}

impl GeoTransform {
    /// West edge of the raster (model space).
    fn min_x(&self) -> f64 {
        if self.point {
            self.x0 - self.dx / 2.0
        } else {
            self.x0
        }
    }
    /// East edge of the raster (model space).
    fn max_x(&self) -> f64 {
        self.x0 + self.dx * (self.width as f64 - if self.point { 0.5 } else { 0.0 })
    }
    /// South edge of the raster (model space).
    fn min_y(&self) -> f64 {
        self.y0 - self.dy * (self.height as f64 - if self.point { 0.5 } else { 0.0 })
    }
    /// North edge of the raster (model space).
    fn max_y(&self) -> f64 {
        if self.point {
            self.y0 + self.dy / 2.0
        } else {
            self.y0
        }
    }

    /// Maps model X to the fractional cell column containing it.
    fn col_at(&self, x: f64) -> f64 {
        (x - self.x0) / self.dx
    }
    /// Maps model Y to the fractional cell row containing it.
    fn row_at(&self, y: f64) -> f64 {
        (self.y0 - y) / self.dy
    }

    /// Source cell sampled at model coordinate `(x, y)`.
    ///
    /// For `PixelIsArea` this is the cell *containing* the point (floor of
    /// the fractional cell coordinates); for `PixelIsPoint` it is the cell
    /// whose *center* is nearest (round), so point rasters are not shifted by
    /// half a cell. Returns `None` when the point is outside the raster.
    fn sample_cell(&self, x: f64, y: f64) -> Option<(usize, usize)> {
        let (fx, fy) = (self.col_at(x), self.row_at(y));
        let (c, r) = if self.point {
            (fx.round(), fy.round())
        } else {
            (fx.floor(), fy.floor())
        };
        if c >= 0.0 && r >= 0.0 {
            let (c, r) = (c as usize, r as usize);
            if c < self.width && r < self.height {
                return Some((c, r));
            }
        }
        None
    }
}

/// Elevation raster with windowed decoding: the TIFF is read strip by strip
/// (or tile by tile) and only a bounded FIFO cache of decoded windows is kept
/// in memory. Cells are `f32` elevations in meters, NaN where nodata/missing.
struct Raster {
    transform: GeoTransform,
    /// Open decoder over the source file, positioned by `read_chunk`.
    decoder: Decoder<BufReader<File>>,
    /// Width/height of one TIFF chunk (strip or tile) in cells.
    chunk_w: u32,
    chunk_h: u32,
    /// Chunks per raster row band (ceil(width / chunk_w)).
    chunks_across: u32,
    /// The source nodata sample value, if any.
    nodata: Option<f64>,
    /// FIFO cache of decoded chunks, keyed by chunk index: (chunk data
    /// width, row-major cell values, nodata already normalized to NaN).
    cache: HashMap<u32, (u32, Vec<f32>)>,
    order: VecDeque<u32>,
}

impl Raster {
    fn chunk_index(&self, col: usize, row: usize) -> u32 {
        ((row as u32 / self.chunk_h) * self.chunks_across) + (col as u32 / self.chunk_w)
    }

    fn insert_cached(&mut self, index: u32, width: u32, values: Vec<f32>) {
        while self.cache.len() >= MAX_CACHED_CHUNKS {
            let Some(oldest) = self.order.pop_front() else {
                break;
            };
            self.cache.remove(&oldest);
        }
        self.cache.insert(index, (width, values));
        self.order.push_back(index);
    }

    fn decode_chunk(&mut self, index: u32) -> DemResult<(u32, Vec<f32>)> {
        let (w, _h) = self.decoder.chunk_data_dimensions(index);
        let nodata = self.nodata;
        let mut values: Vec<f32> = match self.decoder.read_chunk(index)? {
            DecodingResult::F32(v) => v,
            DecodingResult::F64(v) => v.into_iter().map(|x| x as f32).collect(),
            DecodingResult::I16(v) => v.into_iter().map(|x| x as f32).collect(),
            DecodingResult::U16(v) => v.into_iter().map(|x| x as f32).collect(),
            other => {
                return Err(format!("unsupported GeoTIFF sample format: {other:?}").into());
            }
        };
        for v in values.iter_mut() {
            if v.is_nan() || nodata.is_some_and(|nd| f64::from(*v) == nd) {
                *v = f32::NAN;
            }
        }
        Ok((w, values))
    }

    /// Elevation (meters) of cell `(col, row)`, decoding its TIFF window on
    /// cache miss.
    fn cell(&mut self, col: usize, row: usize) -> DemResult<f64> {
        let index = self.chunk_index(col, row);
        if !self.cache.contains_key(&index) {
            let (w, values) = self.decode_chunk(index)?;
            self.insert_cached(index, w, values);
        }
        let (w, values) = &self.cache[&index];
        let (cw, ch) = (self.chunk_w as usize, self.chunk_h as usize);
        let lr = row % ch;
        let lc = col % cw;
        Ok(f64::from(values[lr * *w as usize + lc]))
    }
}

/// Errors from [`build_dem`], reported with context by the CLI.
pub type DemResult<T> = Result<T, Box<dyn std::error::Error>>;

/// Statistics from a [`build_dem`] run.
#[derive(Debug, Default, Clone, Copy, PartialEq)]
pub struct DemStats {
    pub tiles_written: u64,
    pub min_zoom: u8,
    pub max_zoom: u8,
}

/// Reads the GeoTIFF at `input` and writes a Terrarium DEM PMTiles archive to
/// `output`, covering zooms `min_zoom..=max_zoom`.
///
/// The input must be a single-CRS raster in EPSG:4326 or EPSG:3857 (checked
/// via the GeoTIFF GeoKeyDirectory), north-up and axis-aligned. Tiles are
/// streamed one at a time into the archive; only the source raster is held in
/// memory.
pub fn build_dem(input: &Path, output: &Path, min_zoom: u8, max_zoom: u8) -> DemResult<DemStats> {
    if !(min_zoom <= max_zoom && max_zoom <= pmtiles::MAX_ZOOM) {
        return Err(format!(
            "zoom range invalid: --min-zoom {min_zoom} --max-zoom {max_zoom} (max supported: {})",
            pmtiles::MAX_ZOOM
        )
        .into());
    }
    let mut raster = read_geotiff(input)?;
    let transform = raster.transform;

    // Tile range: only tiles whose Web-Mercator extent intersects the raster.
    let (lon_min, lat_min, lon_max, lat_max) = match transform.crs {
        DemCrs::Wgs84 => (
            transform.min_x(),
            transform.min_y(),
            transform.max_x(),
            transform.max_y(),
        ),
        DemCrs::WebMercator => (
            merc_x_to_lon(transform.min_x()),
            merc_y_to_lat(transform.min_y()),
            merc_x_to_lon(transform.max_x()),
            merc_y_to_lat(transform.max_y()),
        ),
    };
    if !(lat_min < lat_max && lon_min < lon_max) {
        return Err("raster has inverted or empty bounds".into());
    }
    // Longitude must stay inside ±180°: Web Mercator input east of 180° (or
    // any antimeridian-crossing raster) cannot be tiled without wrapping, so
    // it is rejected instead of being silently clamped away.
    if lon_min < -180.0 - 1e-7 || lon_max > 180.0 + 1e-7 {
        return Err(format!(
            "raster spans beyond ±180° longitude (lon [{lon_min:.7}, {lon_max:.7}]): \
             antimeridian-crossing input is not supported"
        )
        .into());
    }

    // Collect tile coords sorted by TileId so the archive stores tiles in
    // (Hilbert) id order, which reads fastest.
    let mut coords: Vec<TileCoord> = Vec::new();
    for z in min_zoom..=max_zoom {
        let n = 1u32 << z;
        let x_min = tile_x(lon_min, n);
        let x_max = tile_x(lon_max, n);
        let y_min = tile_y(lat_max, n); // north edge
        let y_max = tile_y(lat_min, n);
        for y in y_min..=y_max.min(n - 1) {
            for x in x_min..=x_max.min(n - 1) {
                if let Ok(c) = TileCoord::new(z, x, y) {
                    coords.push(c);
                }
            }
        }
    }
    coords.sort_by_key(|c| TileId::from(*c).value());

    // Stream tile by tile into the PMTiles archive. PNG tiles are already
    // compressed, so no additional tile compression is applied.
    let out_dir = output.parent().unwrap_or_else(|| Path::new("."));
    std::fs::create_dir_all(out_dir)?;
    let tmp: PathBuf = out_dir.join(format!(
        ".{}.tmp-{}",
        output
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("dem.pmtiles"),
        std::process::id()
    ));
    let write_result = (|| -> DemResult<DemStats> {
        let file = File::create(&tmp)?;
        let metadata = format!(
            "{{\"name\":\"opentrail-dem\",\"format\":\"png\",\"encoding\":\"terrarium\",\
             \"bounds\":[{lon_min:.7},{lat_min:.7},{lon_max:.7},{lat_max:.7}],\
             \"minzoom\":{min_zoom},\"maxzoom\":{max_zoom},\
             \"description\":\"OpenTrail Terrarium elevation tiles\",\
             \"attribution\":\"DEM: {}\",\
             \"nodata\":{}}}",
            input.display(),
            TERRARIUM_NODATA_DECODE
        );
        let mut writer = PmTilesWriter::new(TileType::Png)
            .tile_compression(Compression::None)
            .min_zoom(min_zoom)
            .max_zoom(max_zoom)
            .bounds(lon_min, lat_min, lon_max, lat_max)
            .center((lon_min + lon_max) / 2.0, (lat_min + lat_max) / 2.0)
            .center_zoom(((min_zoom + max_zoom) / 2).min(max_zoom))
            .metadata(metadata)
            .create(file)?;
        for coord in &coords {
            let tile = render_tile(&mut raster, coord)?;
            writer.add_tile(*coord, &tile)?;
        }
        writer.finalize()?;
        Ok(DemStats {
            tiles_written: coords.len() as u64,
            min_zoom,
            max_zoom,
        })
    })();
    match write_result {
        Ok(stats) => {
            std::fs::rename(&tmp, output)?;
            Ok(stats)
        }
        Err(e) => {
            let _ = std::fs::remove_file(&tmp);
            Err(e)
        }
    }
}

/// Decoded value of the Terrarium nodata encoding, written to the metadata.
const TERRARIUM_NODATA_DECODE: f64 = -32_768.0;

/// Reads the elevation raster and geotransform from a GeoTIFF.
fn read_geotiff(path: &Path) -> DemResult<Raster> {
    let file = File::open(path)?;
    let mut decoder = Decoder::new(std::io::BufReader::new(file))?;
    let (width, height) = decoder.dimensions()?;
    let width = width as usize;
    let height = height as usize;

    // GeoTIFF geotransform: ModelTiepointTag + ModelPixelScaleTag.
    let scale = decoder
        .find_tag(Tag::ModelPixelScaleTag)?
        .ok_or("missing ModelPixelScaleTag (not a GeoTIFF)")?
        .into_f64_vec()?;
    if scale.len() < 2 {
        return Err("ModelPixelScaleTag must have at least 2 values".into());
    }
    let tie = decoder
        .find_tag(Tag::ModelTiepointTag)?
        .ok_or("missing ModelTiepointTag (not a GeoTIFF)")?
        .into_f64_vec()?;
    if tie.len() < 6 {
        return Err("ModelTiepointTag must have at least 6 values".into());
    }
    if tie.len() > 6 {
        // Only the GDAL-style single tiepoint is supported; a grid of
        // tiepoints (e.g. one per corner) cannot be reduced to an axis-aligned
        // geotransform here, so it is rejected instead of silently mis-placing
        // the raster.
        return Err(format!(
            "unsupported ModelTiepointTag: {} tiepoints found, only a single \
             GDAL-style tiepoint (6 values) is supported",
            tie.len() / 6
        )
        .into());
    }
    // GDAL-style single tiepoint: raster (i=0, j=0) -> model (x0, y0).
    if tie[0] != 0.0 || tie[1] != 0.0 {
        return Err(format!(
            "unsupported tiepoint: expected raster (0,0), got ({}, {})",
            tie[0], tie[1]
        )
        .into());
    }
    let (x0, y0) = (tie[3], tie[4]);
    let (dx, dy) = (scale[0], scale[1]);
    if dx <= 0.0 || dy <= 0.0 {
        return Err("raster must be north-up and axis-aligned with positive pixel scale".into());
    }

    // CRS and raster type from the GeoKeyDirectory: key 2048
    // GeographicTypeGeoKey (4326), key 3078 ProjectedCSTypeGeoKey (3857), and
    // key 1025 GTRasterTypeGeoKey (1 = PixelIsArea, 2 = PixelIsPoint).
    let (crs, point) =
        match decoder.find_tag(Tag::GeoKeyDirectoryTag)? {
            Some(v) => {
                let keys = v.into_u16_vec()?;
                crs_from_geo_keys(&keys)?
            }
            None => return Err(
                "missing GeoKeyDirectoryTag: cannot verify CRS (must be EPSG:4326 or EPSG:3857)"
                    .into(),
            ),
        };

    // Nodata: GDAL_NODATA tag (ASCII string) or NaN cells.
    let nodata = match decoder.find_tag(Tag::GdalNodata)? {
        Some(v) => {
            let text = v.into_string()?;
            let t = text.trim_end_matches('\0').trim();
            if t.is_empty() {
                None
            } else {
                // Anything unparseable is ignored.
                t.parse::<f64>().ok()
            }
        }
        None => None,
    };

    // Samples: single-band float elevation.
    let samples = decoder
        .find_tag(Tag::SamplesPerPixel)?
        .map(|v| v.into_u16())
        .transpose()?
        .unwrap_or(1);
    if samples != 1 {
        return Err(format!("expected 1 band DEM, found {samples} bands").into());
    }

    // Chunk (strip/tile) geometry for windowed decoding.
    let (chunk_w, chunk_h) = decoder.chunk_dimensions();
    let chunk_count = match decoder.get_chunk_type() {
        ChunkType::Strip => decoder.strip_count()?,
        ChunkType::Tile => decoder.tile_count()?,
    };
    if chunk_count == 0 || chunk_w == 0 || chunk_h == 0 {
        return Err("GeoTIFF has no decodable strips/tiles".into());
    }
    let chunks_across = (width as u32).div_ceil(chunk_w);

    Ok(Raster {
        transform: GeoTransform {
            crs,
            x0,
            y0,
            dx,
            dy,
            width,
            height,
            point,
        },
        decoder,
        chunk_w,
        chunk_h,
        chunks_across,
        nodata,
        cache: HashMap::new(),
        order: VecDeque::new(),
    })
}

/// Parses a GeoKeyDirectoryTag value into the supported CRS and raster type.
///
/// Layout: `[header 4 x u16, (keyId, tiffTagLocation, count, valueOffset) x n]`.
/// Returns `(crs, point)` where `point` is true for a `PixelIsPoint` raster
/// (GTRasterTypeGeoKey 2) and false for `PixelIsArea` (1, the default).
fn crs_from_geo_keys(keys: &[u16]) -> DemResult<(DemCrs, bool)> {
    if keys.len() < 4 {
        return Err("GeoKeyDirectoryTag too short".into());
    }
    let num_keys = keys[3] as usize;
    let mut geographic: Option<u16> = None;
    let mut projected: Option<u16> = None;
    let mut raster_type: Option<u16> = None;
    for i in 0..num_keys {
        let base = 4 + i * 4;
        if base + 3 >= keys.len() {
            break;
        }
        let (key_id, _loc, _count, value) =
            (keys[base], keys[base + 1], keys[base + 2], keys[base + 3]);
        match key_id {
            1025 => raster_type = Some(value),
            2048 => geographic = Some(value),
            3078 => projected = Some(value),
            _ => {}
        }
    }
    // GTRasterTypeGeoKey: 1 = PixelIsArea (default), 2 = PixelIsPoint.
    let point = match raster_type {
        None | Some(1) => false,
        Some(2) => true,
        Some(other) => {
            return Err(format!(
            "unsupported GTRasterTypeGeoKey {other}: expected 1 (PixelIsArea) or 2 (PixelIsPoint)"
        )
            .into())
        }
    };
    match (geographic, projected) {
        (_, Some(3857)) | (Some(3857), _) => Ok((DemCrs::WebMercator, point)),
        (Some(4326), _) => Ok((DemCrs::Wgs84, point)),
        _ => Err(format!(
            "unsupported CRS (GeographicTypeGeoKey={geographic:?}, ProjectedCSTypeGeoKey={projected:?}): \
             input must be a single-CRS raster in EPSG:4326 or EPSG:3857"
        )
        .into()),
    }
}

/// Renders one Web-Mercator XYZ tile into Terrarium PNG bytes.
fn render_tile(raster: &mut Raster, coord: &TileCoord) -> DemResult<Vec<u8>> {
    let (z, x, y) = (coord.z(), coord.x(), coord.y());
    let n = 1u32 << z;
    // Tile bounds in lon/lat degrees.
    let lon_min = x as f64 / n as f64 * 360.0 - 180.0;
    let lon_max = (x + 1) as f64 / n as f64 * 360.0 - 180.0;

    let transform = raster.transform;
    let mut buf = Vec::with_capacity((TILE_SIZE * TILE_SIZE * 3) as usize);

    for py in 0..TILE_SIZE {
        // Latitude of the pixel center (north to south).
        let frac_y = (y as f64 + (py as f64 + 0.5) / TILE_SIZE as f64) / n as f64;
        let lat = tile_y_to_lat(frac_y);
        for px in 0..TILE_SIZE {
            let lon = lon_min + (px as f64 + 0.5) / TILE_SIZE as f64 * (lon_max - lon_min);
            // Map to a source cell by CRS (nearest cell, honoring the
            // PixelIsArea/PixelIsPoint raster type).
            let (mx, my) = match transform.crs {
                DemCrs::Wgs84 => (lon, lat),
                DemCrs::WebMercator => (lon_to_merc_x(lon), lat_to_merc_y(lat)),
            };
            let elev = match transform.sample_cell(mx, my) {
                Some((col, row)) => raster.cell(col, row)?,
                None => f64::NAN,
            };
            let rgb = encode_terrarium(elev);
            buf.extend_from_slice(&rgb);
        }
    }

    let mut png_bytes = Vec::new();
    {
        let mut encoder = PngEncoder::new(BufWriter::new(&mut png_bytes), TILE_SIZE, TILE_SIZE);
        encoder.set_color(png::ColorType::Rgb);
        encoder.set_depth(png::BitDepth::Eight);
        let mut w = encoder.write_header()?;
        w.write_image_data(&buf)?;
    }
    Ok(png_bytes)
}

/// Encodes an elevation (meters) into Terrarium RGB, or the nodata encoding.
///
/// Terrarium: `elevation = R*256 + G + B/256 - 32768`.
pub fn encode_terrarium(elevation: f64) -> [u8; 3] {
    if !elevation.is_finite() {
        return TERRARIUM_NODATA;
    }
    let total = (elevation + 32_768.0).clamp(0.0, 65_535.996);
    let r = (total / 256.0).floor();
    let rem = total - r * 256.0;
    let g = rem.floor();
    let b = ((rem - g) * 256.0).round().min(255.0);
    [r as u8, g as u8, b as u8]
}

/// Tile column for a longitude at zoom `z` (unclamped).
fn tile_x(lon: f64, n: u32) -> u32 {
    let v = (lon + 180.0) / 360.0 * n as f64;
    v.floor().clamp(0.0, (n - 1) as f64) as u32
}

/// Tile row for a latitude at zoom `z` (unclamped).
fn tile_y(lat: f64, n: u32) -> u32 {
    let lat = lat.clamp(-85.0511, 85.0511);
    let rad = lat.to_radians();
    let v = (1.0 - rad.tan().asinh() / std::f64::consts::PI) / 2.0 * n as f64;
    v.floor().clamp(0.0, (n - 1) as f64) as u32
}

/// Latitude for a Web-Mercator Y tile fraction (0 = north edge).
fn tile_y_to_lat(y_frac: f64) -> f64 {
    (std::f64::consts::PI * (1.0 - 2.0 * y_frac))
        .sinh()
        .atan()
        .to_degrees()
}

fn lon_to_merc_x(lon: f64) -> f64 {
    lon * std::f64::consts::PI / 180.0 * 6_378_137.0
}

fn lat_to_merc_y(lat: f64) -> f64 {
    let lat = lat.clamp(-85.0511, 85.0511);
    let rad = lat.to_radians();
    6_378_137.0 * rad.tan().asinh()
}

fn merc_x_to_lon(x: f64) -> f64 {
    x / 6_378_137.0 * 180.0 / std::f64::consts::PI
}

fn merc_y_to_lat(y: f64) -> f64 {
    (y / 6_378_137.0).sinh().atan() * 180.0 / std::f64::consts::PI
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn terrarium_round_trip() {
        for elev in [-500.0, 0.0, 0.5, 100.0, 4128.0, 8848.0, 32_767.0] {
            let [r, g, b] = encode_terrarium(elev);
            let decoded = opentrail_core::dem::decode_terrarium_rgb(r, g, b);
            assert!(
                (decoded - elev).abs() < 0.01,
                "elev {elev}: ({r},{g},{b}) decoded {decoded}"
            );
        }
        // Nodata decodes to the documented sentinel.
        let [r, g, b] = encode_terrarium(f64::NAN);
        assert_eq!((r, g, b), (0, 0, 0));
        assert_eq!(
            opentrail_core::dem::decode_terrarium_rgb(r, g, b),
            -32_768.0
        );
    }

    #[test]
    fn mercator_round_trip() {
        for lat in [0.0, 30.0, 60.0, 80.0, -45.0] {
            for lon in [0.0, 90.0, 180.0, -120.0] {
                let x = lon_to_merc_x(lon);
                let y = lat_to_merc_y(lat);
                assert!((merc_x_to_lon(x) - lon).abs() < 1e-9, "lon {lon}");
                assert!((merc_y_to_lat(y) - lat).abs() < 1e-9, "lat {lat}");
            }
        }
    }

    #[test]
    fn tile_math_known_values() {
        // Zoom 0: everything is tile 0/0/0.
        assert_eq!(tile_y(45.0, 1), 0);
        assert_eq!(tile_x(10.0, 1), 0);
        // Zoom 4, lat 0 -> y = 8 of 16.
        assert_eq!(tile_y(0.0, 16), 8);
        // Lat at tile fraction 0 is ~85.05 deg.
        assert!((tile_y_to_lat(0.0) - 85.0511).abs() < 1e-3);
        assert!((tile_y_to_lat(0.5) - 0.0).abs() < 1e-6);
    }
}

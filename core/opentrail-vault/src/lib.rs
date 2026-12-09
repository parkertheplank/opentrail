//! OpenTrail encrypted at-rest vault.
//!
//! All personal location data recorded on the device (recorded tracks, saved
//! routes, recent destinations) lives in a single SQLCipher database
//! (AES-256 at rest, per the architecture plan §6.2). The 32-byte database
//! key is supplied by a [`VaultKeyProvider`] implemented by the platform
//! layer: iOS Keychain / Secure Enclave and Android Keystore in a later
//! phase, and a raw test key in tests.
//!
//! The crate itself contains zero unsafe code (`#![forbid(unsafe_code)]`);
//! unsafe lives inside the bundled SQLCipher dependency, not here.

#![forbid(unsafe_code)]

use std::path::Path;

use opentrail_core::Coord;
use rusqlite::{Connection, OptionalExtension};
use thiserror::Error;

/// Supplies the 32-byte database key that wraps the vault.
///
/// Implemented by the platform layer (Keychain / Keystore) in a later phase.
/// Implementations must never log or persist the key.
pub trait VaultKeyProvider {
    /// Returns the 32-byte vault key.
    ///
    /// Errors here (for example, the platform keystore is locked or
    /// unavailable) abort the open.
    fn vault_key(&self) -> Result<[u8; 32], VaultError>;
}

/// A fixed raw-bytes key provider.
///
/// Intended for tests and local development harnesses only: it keeps the key
/// in plain memory provided by the caller, which is exactly what the
/// production platform providers exist to avoid.
#[derive(Debug, Clone)]
pub struct RawKeyProvider {
    key: [u8; 32],
}

impl RawKeyProvider {
    /// Wraps a fixed 32-byte key.
    pub fn new(key: [u8; 32]) -> RawKeyProvider {
        RawKeyProvider { key }
    }
}

impl VaultKeyProvider for RawKeyProvider {
    fn vault_key(&self) -> Result<[u8; 32], VaultError> {
        Ok(self.key)
    }
}

/// Failures of the vault.
#[derive(Debug, Error)]
pub enum VaultError {
    /// The key provider could not supply a key.
    #[error("vault key provider failed: {0}")]
    Key(String),
    /// The file exists but cannot be decrypted with the supplied key, or the
    /// file is not a vault at all (SQLCipher reports `SQLITE_NOTADB`).
    #[error("wrong vault key or not an OpenTrail vault file")]
    WrongKey,
    /// Underlying SQLite/SQLCipher error.
    #[error("database error: {0}")]
    Sqlite(#[from] rusqlite::Error),
    /// Filesystem error.
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
    /// SQLite refused `journal_mode=WAL`.
    #[error("journal_mode=WAL was rejected (got {0})")]
    WalRejected(String),
    /// The stored route geometry blob does not parse.
    #[error("corrupt saved-route geometry: {0}")]
    Geometry(String),
    /// The track does not exist.
    #[error("track {0} not found")]
    TrackNotFound(i64),
    /// The saved route does not exist.
    #[error("saved route {0} not found")]
    RouteNotFound(i64),
}

/// Encodes coordinates as the trail-catalog geometry blob: little-endian
/// `u32` point count followed by per point little-endian `f64` latitude then
/// `f64` longitude.
pub fn encode_geometry(coords: &[Coord]) -> Vec<u8> {
    let mut out = Vec::with_capacity(4 + coords.len() * 16);
    out.extend_from_slice(&(coords.len() as u32).to_le_bytes());
    for c in coords {
        out.extend_from_slice(&c.lat.to_le_bytes());
        out.extend_from_slice(&c.lon.to_le_bytes());
    }
    out
}

/// Decodes a geometry blob produced by [`encode_geometry`].
pub fn decode_geometry(bytes: &[u8]) -> Result<Vec<Coord>, VaultError> {
    if bytes.len() < 4 {
        return Err(VaultError::Geometry("missing point count".into()));
    }
    let count = u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]) as usize;
    if bytes.len() != 4 + count * 16 {
        return Err(VaultError::Geometry(format!(
            "expected {} bytes for {count} points, found {}",
            4 + count * 16,
            bytes.len()
        )));
    }
    let mut coords = Vec::with_capacity(count);
    for i in 0..count {
        let o = 4 + i * 16;
        let mut lat = [0u8; 8];
        let mut lon = [0u8; 8];
        lat.copy_from_slice(&bytes[o..o + 8]);
        lon.copy_from_slice(&bytes[o + 8..o + 16]);
        coords.push(Coord {
            lat: f64::from_le_bytes(lat),
            lon: f64::from_le_bytes(lon),
        });
    }
    Ok(coords)
}

/// A summary of a stored track.
#[derive(Debug, Clone, PartialEq)]
pub struct TrackSummary {
    pub id: i64,
    pub name: String,
    /// Creation time, Unix seconds.
    pub created_at: i64,
    /// Total recorded distance in meters.
    pub distance_m: f64,
    pub point_count: i64,
}

/// One stored track point, keyed by `seq` within its track.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct TrackPointRow {
    pub seq: i64,
    pub lat: f64,
    pub lon: f64,
    /// Elevation in meters, when known.
    pub ele_m: Option<f64>,
    /// Seconds elapsed since track start, when known.
    pub elapsed_s: Option<f64>,
    /// GPS accuracy radius in meters, when known.
    pub accuracy_m: Option<f64>,
}

/// A new point to record, as handed over by the background track recorder.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct NewTrackPoint {
    pub lat: f64,
    pub lon: f64,
    pub ele_m: Option<f64>,
    pub elapsed_s: Option<f64>,
    pub accuracy_m: Option<f64>,
}

/// A stored saved route.
#[derive(Debug, Clone, PartialEq)]
pub struct SavedRoute {
    pub id: i64,
    pub name: String,
    pub created_at: i64,
    pub coords: Vec<Coord>,
}

/// Migrations from schema version `i` to `i + 1`, indexed from 0.
const MIGRATIONS: &[&str] = &[r#"
CREATE TABLE tracks (
    id INTEGER PRIMARY KEY,
    name TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    distance_m REAL NOT NULL DEFAULT 0
);
CREATE TABLE track_points (
    id INTEGER PRIMARY KEY,
    track_id INTEGER NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
    seq INTEGER NOT NULL,
    lat REAL NOT NULL,
    lon REAL NOT NULL,
    ele_m REAL,
    elapsed_s REAL,
    accuracy_m REAL
);
CREATE INDEX idx_track_points_track_seq ON track_points(track_id, seq);
CREATE TABLE saved_routes (
    id INTEGER PRIMARY KEY,
    name TEXT NOT NULL,
    geometry BLOB NOT NULL,
    created_at INTEGER NOT NULL
);
CREATE TABLE metadata (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
);
"#];

/// An open encrypted vault.
pub struct Vault {
    conn: Connection,
}

impl std::fmt::Debug for Vault {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        // Never expose anything key- or path-related here.
        f.debug_struct("Vault").finish_non_exhaustive()
    }
}

impl Vault {
    /// Opens (or creates) the encrypted vault at `path`.
    ///
    /// Applies `PRAGMA key` before anything else touches the file, verifies
    /// the key by reading the schema (a wrong key fails cleanly with
    /// [`VaultError::WrongKey`], never a panic), enables WAL journalling with
    /// `synchronous = NORMAL` (a good crash/throughput trade-off for a
    /// background recorder), and runs any pending schema migrations.
    pub fn open(path: &Path, key_provider: &dyn VaultKeyProvider) -> Result<Vault, VaultError> {
        let key = key_provider.vault_key()?;
        let conn = Connection::open(path)?;
        apply_key(&conn, &key)?;
        verify_key(&conn)?;

        let mode: String = conn.query_row("PRAGMA journal_mode=WAL", [], |r| r.get(0))?;
        if mode != "wal" {
            return Err(VaultError::WalRejected(mode));
        }
        conn.execute_batch("PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON;")?;
        let vault = Vault { conn };
        vault.migrate()?;
        Ok(vault)
    }

    /// Applies pending schema migrations, one transaction per step, updating
    /// `user_version` after each committed step.
    fn migrate(&self) -> Result<(), VaultError> {
        let version: i64 = self
            .conn
            .query_row("PRAGMA user_version", [], |r| r.get(0))?;
        for (i, sql) in MIGRATIONS.iter().enumerate().skip(version.max(0) as usize) {
            let tx = self.conn.unchecked_transaction()?;
            tx.execute_batch(sql)?;
            tx.pragma_update(None, "user_version", (i + 1) as i64)?;
            tx.commit()?;
        }
        Ok(())
    }

    /// Inserts a new track with all of its points in a single transaction
    /// and returns the new track id. The track's `distance_m` is computed
    /// from the points (haversine over consecutive points).
    pub fn insert_track(
        &self,
        name: &str,
        created_at: i64,
        points: &[NewTrackPoint],
    ) -> Result<i64, VaultError> {
        let tx = self.conn.unchecked_transaction()?;
        tx.execute(
            "INSERT INTO tracks (name, created_at, distance_m) VALUES (?1, ?2, ?3)",
            rusqlite::params![name, created_at, distance_of(points)],
        )?;
        let track_id = tx.last_insert_rowid();
        insert_points(&tx, track_id, 1, points)?;
        tx.commit()?;
        Ok(track_id)
    }

    /// Appends points to an in-progress track in a single transaction,
    /// continuing the `seq` numbering and extending the recorded distance.
    /// Used by the background track recorder; an interrupted call (for
    /// example the process dying mid-transaction) leaves the vault intact
    /// and the track unchanged.
    pub fn append_track_points(
        &self,
        track_id: i64,
        points: &[NewTrackPoint],
    ) -> Result<(), VaultError> {
        // Validate that the track exists up front so the call fails with a
        // typed error instead of a foreign-key violation.
        if !self.track_exists(track_id)? {
            return Err(VaultError::TrackNotFound(track_id));
        }
        if points.is_empty() {
            return Ok(());
        }
        let tx = self.conn.unchecked_transaction()?;
        let last: Option<Coord> = tx
            .query_row(
                "SELECT lat, lon FROM track_points WHERE track_id = ?1 \
                 ORDER BY seq DESC LIMIT 1",
                [track_id],
                |r| {
                    Ok(Coord {
                        lat: r.get(0)?,
                        lon: r.get(1)?,
                    })
                },
            )
            .optional()?;
        let next_seq: i64 = tx.query_row(
            "SELECT COALESCE(MAX(seq), 0) + 1 FROM track_points WHERE track_id = ?1",
            [track_id],
            |r| r.get(0),
        )?;
        insert_points(&tx, track_id, next_seq, points)?;
        let first_new = Coord {
            lat: points[0].lat,
            lon: points[0].lon,
        };
        let gap = last.map_or(0.0, |c| c.distance_m(first_new));
        let updated = tx.execute(
            "UPDATE tracks SET distance_m = distance_m + ?1 WHERE id = ?2",
            rusqlite::params![gap + distance_of(points), track_id],
        )?;
        if updated == 0 {
            return Err(VaultError::TrackNotFound(track_id));
        }
        tx.commit()?;
        Ok(())
    }

    /// Lists all tracks, newest first.
    pub fn list_tracks(&self) -> Result<Vec<TrackSummary>, VaultError> {
        let mut stmt = self.conn.prepare(
            "SELECT t.id, t.name, t.created_at, t.distance_m, \
                    COALESCE(p.c, 0) AS point_count \
             FROM tracks t \
             LEFT JOIN (SELECT track_id, COUNT(*) AS c FROM track_points \
                        GROUP BY track_id) p ON p.track_id = t.id \
             ORDER BY t.created_at DESC, t.id DESC",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok(TrackSummary {
                id: r.get(0)?,
                name: r.get(1)?,
                created_at: r.get(2)?,
                distance_m: r.get(3)?,
                point_count: r.get(4)?,
            })
        })?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }

    /// Loads every point of a track in `seq` order.
    ///
    /// For long recordings prefer [`Vault::for_each_track_point`], which
    /// streams instead of materializing the whole track.
    pub fn track_points(&self, track_id: i64) -> Result<Vec<TrackPointRow>, VaultError> {
        let mut out = Vec::new();
        self.for_each_track_point(track_id, |p| {
            out.push(p);
            Ok(())
        })?;
        Ok(out)
    }

    /// Streams the points of a track in `seq` order through `sink`, without
    /// materializing the full track in memory.
    pub fn for_each_track_point(
        &self,
        track_id: i64,
        mut sink: impl FnMut(TrackPointRow) -> Result<(), VaultError>,
    ) -> Result<(), VaultError> {
        let mut stmt = self.conn.prepare(
            "SELECT seq, lat, lon, ele_m, elapsed_s, accuracy_m \
             FROM track_points WHERE track_id = ?1 ORDER BY seq",
        )?;
        let rows = stmt.query_map([track_id], row_to_point)?;
        for row in rows {
            sink(row?)?;
        }
        Ok(())
    }

    /// Deletes a track and (by cascade) all of its points. Returns whether a
    /// track was deleted.
    pub fn delete_track(&self, track_id: i64) -> Result<bool, VaultError> {
        let n = self
            .conn
            .execute("DELETE FROM tracks WHERE id = ?1", [track_id])?;
        Ok(n > 0)
    }

    /// Inserts a saved route with the shared little-endian geometry encoding
    /// and returns the new id.
    pub fn insert_saved_route(
        &self,
        name: &str,
        coords: &[Coord],
        created_at: i64,
    ) -> Result<i64, VaultError> {
        self.conn.execute(
            "INSERT INTO saved_routes (name, geometry, created_at) VALUES (?1, ?2, ?3)",
            rusqlite::params![name, encode_geometry(coords), created_at],
        )?;
        Ok(self.conn.last_insert_rowid())
    }

    /// Lists all saved routes, newest first.
    pub fn list_saved_routes(&self) -> Result<Vec<SavedRoute>, VaultError> {
        let mut stmt = self.conn.prepare(
            "SELECT id, name, geometry, created_at FROM saved_routes \
             ORDER BY created_at DESC, id DESC",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, Vec<u8>>(2)?,
                r.get::<_, i64>(3)?,
            ))
        })?;
        let mut out = Vec::new();
        for row in rows {
            let (id, name, geometry, created_at) = row?;
            out.push(SavedRoute {
                id,
                name,
                created_at,
                coords: decode_geometry(&geometry)?,
            });
        }
        Ok(out)
    }

    /// Deletes a saved route. Returns whether one was deleted.
    pub fn delete_saved_route(&self, saved_route_id: i64) -> Result<bool, VaultError> {
        let n = self
            .conn
            .execute("DELETE FROM saved_routes WHERE id = ?1", [saved_route_id])?;
        Ok(n > 0)
    }

    /// Stores a metadata value (upsert).
    pub fn set_metadata(&self, key: &str, value: &str) -> Result<(), VaultError> {
        self.conn.execute(
            "INSERT INTO metadata (key, value) VALUES (?1, ?2) \
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            rusqlite::params![key, value],
        )?;
        Ok(())
    }

    /// Reads a metadata value, if present.
    pub fn get_metadata(&self, key: &str) -> Result<Option<String>, VaultError> {
        self.conn
            .query_row("SELECT value FROM metadata WHERE key = ?1", [key], |r| {
                r.get(0)
            })
            .optional()
            .map_err(Into::into)
    }

    /// Runs a WAL checkpoint. Useful before copying or backing up the vault
    /// file.
    pub fn checkpoint(&self) -> Result<(), VaultError> {
        self.conn
            .execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")?;
        Ok(())
    }

    /// Whether a track with this id exists.
    fn track_exists(&self, track_id: i64) -> Result<bool, VaultError> {
        Ok(self
            .conn
            .query_row("SELECT 1 FROM tracks WHERE id = ?1", [track_id], |r| {
                r.get::<_, i64>(0)
            })
            .optional()?
            .is_some())
    }
}

/// Applies the SQLCipher raw key (`PRAGMA key = "x'<hex>'"`) as the very
/// first statement on the connection.
fn apply_key(conn: &Connection, key: &[u8; 32]) -> Result<(), VaultError> {
    let mut hex = String::with_capacity(64);
    for b in key {
        hex.push_str(&format!("{b:02x}"));
    }
    conn.execute_batch(&format!("PRAGMA key = \"x'{hex}'\";"))?;
    Ok(())
}

/// Verifies the key by decrypting the schema. A wrong key (or a file that is
/// not a vault at all) surfaces as `SQLITE_NOTADB` here and is mapped to
/// [`VaultError::WrongKey`].
fn verify_key(conn: &Connection) -> Result<(), VaultError> {
    match conn.query_row("SELECT count(*) FROM sqlite_master", [], |r| {
        r.get::<_, i64>(0)
    }) {
        Ok(_) => Ok(()),
        Err(rusqlite::Error::SqliteFailure(e, _))
            if e.code == rusqlite::ffi::ErrorCode::NotADatabase =>
        {
            Err(VaultError::WrongKey)
        }
        Err(e) => Err(e.into()),
    }
}

/// Haversine distance over consecutive points, in meters.
fn distance_of(points: &[NewTrackPoint]) -> f64 {
    let mut total = 0.0;
    for pair in points.windows(2) {
        total += Coord {
            lat: pair[0].lat,
            lon: pair[0].lon,
        }
        .distance_m(Coord {
            lat: pair[1].lat,
            lon: pair[1].lon,
        });
    }
    total
}

/// Inserts `points` with sequence numbers starting at `start_seq`.
fn insert_points(
    tx: &rusqlite::Transaction<'_>,
    track_id: i64,
    start_seq: i64,
    points: &[NewTrackPoint],
) -> Result<(), VaultError> {
    for (i, p) in points.iter().enumerate() {
        tx.execute(
            "INSERT INTO track_points \
             (track_id, seq, lat, lon, ele_m, elapsed_s, accuracy_m) \
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            rusqlite::params![
                track_id,
                start_seq + i as i64,
                p.lat,
                p.lon,
                p.ele_m,
                p.elapsed_s,
                p.accuracy_m
            ],
        )?;
    }
    Ok(())
}

/// Row mapper for [`TrackPointRow`].
fn row_to_point(r: &rusqlite::Row<'_>) -> rusqlite::Result<TrackPointRow> {
    Ok(TrackPointRow {
        seq: r.get(0)?,
        lat: r.get(1)?,
        lon: r.get(2)?,
        ele_m: r.get(3)?,
        elapsed_s: r.get(4)?,
        accuracy_m: r.get(5)?,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::TempDir;

    const KEY_A: [u8; 32] = [7; 32];
    const KEY_B: [u8; 32] = [11; 32];

    fn provider(key: &[u8; 32]) -> RawKeyProvider {
        RawKeyProvider::new(*key)
    }

    fn pt(lat: f64, lon: f64, ele: f64, elapsed: f64) -> NewTrackPoint {
        NewTrackPoint {
            lat,
            lon,
            ele_m: Some(ele),
            elapsed_s: Some(elapsed),
            accuracy_m: Some(4.0),
        }
    }

    fn three_points() -> Vec<NewTrackPoint> {
        vec![
            pt(45.10, 0.10, 100.0, 0.0),
            pt(45.11, 0.10, 130.0, 60.0),
            pt(45.12, 0.11, 120.0, 120.0),
        ]
    }

    fn open(dir: &TempDir, key: &[u8; 32]) -> Vault {
        let path = dir.path().join("vault.db");
        Vault::open(&path, &provider(key)).expect("open")
    }

    #[test]
    fn track_round_trip_and_stream() {
        let dir = tempfile::tempdir().expect("tempdir");
        let vault = open(&dir, &KEY_A);
        let track_id = vault
            .insert_track("Morning Run", 1_760_000_000, &three_points())
            .expect("insert");
        let tracks = vault.list_tracks().expect("list");
        assert_eq!(tracks.len(), 1);
        assert_eq!(tracks[0].id, track_id);
        assert_eq!(tracks[0].name, "Morning Run");
        assert_eq!(tracks[0].point_count, 3);
        assert!(tracks[0].distance_m > 1000.0, "two ~1.1 km legs");

        // Streaming yields the same points as the bulk load.
        let bulk = vault.track_points(track_id).expect("points");
        assert_eq!(bulk.len(), 3);
        let mut streamed = Vec::new();
        vault
            .for_each_track_point(track_id, |p| {
                streamed.push(p);
                Ok(())
            })
            .expect("stream");
        assert_eq!(bulk, streamed);
        assert_eq!(bulk[0].seq, 1);
        assert_eq!(bulk[2].seq, 3);
        assert_eq!(bulk[1].ele_m, Some(130.0));
        assert_eq!(bulk[2].lon, 0.11);

        assert!(vault.delete_track(track_id).expect("delete"));
        assert_eq!(vault.list_tracks().expect("list").len(), 0);
        assert!(vault.track_points(track_id).expect("points").is_empty());
    }

    #[test]
    fn append_points_continues_sequence_and_distance() {
        let dir = tempfile::tempdir().expect("tempdir");
        let vault = open(&dir, &KEY_A);
        let track_id = vault
            .insert_track("Long Hike", 1_760_000_100, &three_points())
            .expect("insert");
        let before = vault.list_tracks().expect("list")[0].distance_m;
        vault
            .append_track_points(
                track_id,
                &[pt(45.13, 0.11, 140.0, 180.0), pt(45.14, 0.12, 150.0, 240.0)],
            )
            .expect("append");
        let points = vault.track_points(track_id).expect("points");
        assert_eq!(points.len(), 5);
        assert_eq!(points.last().expect("point").seq, 5);
        let after = vault.list_tracks().expect("list")[0].distance_m;
        assert!(after > before + 1000.0, "appended leg extends distance");

        // Appending to a missing track fails with a typed error.
        assert!(matches!(
            vault.append_track_points(999, &three_points()),
            Err(VaultError::TrackNotFound(999))
        ));
    }

    #[test]
    fn saved_route_round_trip() {
        let dir = tempfile::tempdir().expect("tempdir");
        let vault = open(&dir, &KEY_A);
        let coords = vec![
            Coord {
                lat: 45.0,
                lon: 0.0,
            },
            Coord {
                lat: 45.001,
                lon: 0.001,
            },
            Coord {
                lat: 45.002,
                lon: 0.002,
            },
        ];
        let id = vault
            .insert_saved_route("Ridge Loop", &coords, 1_760_000_200)
            .expect("insert");
        let routes = vault.list_saved_routes().expect("list");
        assert_eq!(routes.len(), 1);
        assert_eq!(routes[0].id, id);
        assert_eq!(routes[0].name, "Ridge Loop");
        assert_eq!(routes[0].coords, coords);

        // The blob uses the shared little-endian encoding.
        let raw: Vec<u8> = vault
            .conn
            .query_row(
                "SELECT geometry FROM saved_routes WHERE id = ?1",
                [id],
                |r| r.get(0),
            )
            .expect("geometry");
        assert_eq!(&raw[..4], &3u32.to_le_bytes());

        assert!(vault.delete_saved_route(id).expect("delete"));
        assert_eq!(vault.list_saved_routes().expect("list").len(), 0);
        assert!(!vault.delete_saved_route(id).expect("delete again"));
    }

    #[test]
    fn wrong_key_rejected_cleanly() {
        let dir = tempfile::tempdir().expect("tempdir");
        let vault = open(&dir, &KEY_A);
        let path = dir.path().join("vault.db");
        vault
            .insert_track("Secret Track", 1, &three_points())
            .expect("insert");
        drop(vault);

        let err = Vault::open(&path, &provider(&KEY_B)).expect_err("must fail");
        assert!(
            matches!(err, VaultError::WrongKey),
            "got {err:?} instead of WrongKey"
        );
        // The correct key still opens it afterwards.
        let vault = Vault::open(&path, &provider(&KEY_A)).expect("reopen");
        assert_eq!(vault.list_tracks().expect("list").len(), 1);
    }

    #[test]
    fn open_garbage_file_fails_with_wrong_key() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("vault.db");
        std::fs::write(&path, b"this is definitely not a vault").expect("write");
        let err = Vault::open(&path, &provider(&KEY_A)).expect_err("must fail");
        assert!(matches!(err, VaultError::WrongKey), "got {err:?}");
    }

    #[test]
    fn vault_file_holds_no_plaintext_location_data() {
        let dir = tempfile::tempdir().expect("tempdir");
        let vault = open(&dir, &KEY_A);
        let path = dir.path().join("vault.db");
        vault
            .insert_track("PredawnRidgeRun", 1, &three_points())
            .expect("insert");
        vault
            .insert_saved_route(
                "SecretLoop",
                &[Coord {
                    lat: 48.123456,
                    lon: -122.654321,
                }],
                2,
            )
            .expect("insert");

        // Read the database file and any sidecar WAL file bytes directly.
        let mut blob = std::fs::read(&path).expect("read db");
        if let Ok(wal) = std::fs::read(dir.path().join("vault.db-wal")) {
            blob.extend_from_slice(&wal);
        }
        let needle_name = b"PredawnRidgeRun";
        let needle_route = b"SecretLoop";
        let needle_lat = 48.123456f64.to_le_bytes();
        let needle_lon = (-122.654321f64).to_le_bytes();
        assert!(
            !blob.windows(needle_name.len()).any(|w| w == needle_name),
            "track name found in plaintext"
        );
        assert!(
            !blob.windows(needle_route.len()).any(|w| w == needle_route),
            "route name found in plaintext"
        );
        assert!(
            !blob.windows(needle_lat.len()).any(|w| w == needle_lat),
            "latitude found in plaintext"
        );
        assert!(
            !blob.windows(needle_lon.len()).any(|w| w == needle_lon),
            "longitude found in plaintext"
        );
    }

    #[test]
    fn interrupted_append_leaves_vault_openable() {
        let dir = tempfile::tempdir().expect("tempdir");
        let vault = open(&dir, &KEY_A);
        let path = dir.path().join("vault.db");
        let track_id = vault
            .insert_track("Interrupted", 1, &three_points())
            .expect("insert");

        // Simulate a recorder that died mid-append: open a transaction,
        // write a partial point batch, then drop everything without a
        // commit. SQLite rolls the transaction back on close.
        let tx = vault.conn.unchecked_transaction().expect("tx");
        tx.execute(
            "INSERT INTO track_points (track_id, seq, lat, lon) VALUES (?1, 4, 45.5, 0.5)",
            [track_id],
        )
        .expect("partial insert");
        drop(tx);
        drop(vault);

        let vault = Vault::open(&path, &provider(&KEY_A)).expect("reopen after interruption");
        let points = vault.track_points(track_id).expect("points");
        assert_eq!(points.len(), 3, "uncommitted batch must be rolled back");
        assert!(
            vault.append_track_points(track_id, &three_points()).is_ok(),
            "appends keep working after recovery"
        );
        assert_eq!(vault.track_points(track_id).expect("points").len(), 6);
    }

    #[test]
    fn wal_recovery_after_reopen() {
        let dir = tempfile::tempdir().expect("tempdir");
        let vault = open(&dir, &KEY_A);
        let path = dir.path().join("vault.db");
        vault.set_metadata("last_region", "us-dc").expect("meta");

        // A second connection on the same WAL database sees committed data
        // from the first, and vice versa.
        let second = Vault::open(&path, &provider(&KEY_A)).expect("second connection");
        second
            .insert_track("CrossConnection", 1, &three_points())
            .expect("insert");
        let seen = vault.list_tracks().expect("list");
        assert_eq!(seen.len(), 1);
        assert_eq!(seen[0].name, "CrossConnection");
        drop(second);

        // Reopen (WAL replay/checkpoint on open) keeps every value.
        drop(vault);
        let vault = Vault::open(&path, &provider(&KEY_A)).expect("reopen");
        assert_eq!(
            vault.list_tracks().expect("list")[0].name,
            "CrossConnection"
        );
        assert_eq!(
            vault.get_metadata("last_region").expect("meta"),
            Some("us-dc".to_string())
        );
    }

    #[test]
    fn metadata_round_trip() {
        let dir = tempfile::tempdir().expect("tempdir");
        let vault = open(&dir, &KEY_A);
        assert_eq!(vault.get_metadata("missing").expect("get"), None);
        vault.set_metadata("recent.1", "trailhead-a").expect("set");
        vault
            .set_metadata("recent.1", "trailhead-b")
            .expect("upsert");
        assert_eq!(
            vault.get_metadata("recent.1").expect("get"),
            Some("trailhead-b".to_string())
        );
    }

    #[test]
    fn geometry_encoding_round_trip_and_rejects_corruption() {
        let coords = vec![
            Coord {
                lat: -45.5,
                lon: 179.25,
            },
            Coord {
                lat: 0.0,
                lon: -0.0,
            },
        ];
        let blob = encode_geometry(&coords);
        assert_eq!(blob.len(), 4 + 2 * 16);
        assert_eq!(&blob[..4], &2u32.to_le_bytes());
        assert_eq!(decode_geometry(&blob).expect("decode"), coords);

        // Truncated and oversized blobs are rejected with a typed error.
        assert!(matches!(
            decode_geometry(&blob[..blob.len() - 1]),
            Err(VaultError::Geometry(_))
        ));
        assert!(matches!(decode_geometry(&[]), Err(VaultError::Geometry(_))));
        let mut oversized = blob.clone();
        oversized.extend_from_slice(&[0u8; 16]);
        assert!(matches!(
            decode_geometry(&oversized),
            Err(VaultError::Geometry(_))
        ));
    }
}

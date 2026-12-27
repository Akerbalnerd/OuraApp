//! The app's own database of finished health data, derived from the raw ring events.
//!
//! Every row carries the revision in which it last changed, so the app can ask for just what
//! Apple Health has not seen yet. The database can be deleted at any time: the next analysis
//! rebuilds it from the raw events.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard};

use rusqlite::{params, Connection, OpenFlags, OptionalExtension};
use serde::{Deserialize, Serialize};

use crate::clock::{split_boots, Boot, Event};
use crate::metrics::{self, NightData, Reading};
use crate::session::EVENTS_DB;
use crate::CoreError;

/// Bump when a change to the metrics should apply to data that is already stored.
const ALGORITHM_VERSION: i64 = 1;
/// How much already analysed download history is looked at again, so that a night or an hour
/// split over two syncs comes out whole.
const LOOKBACK_S: i64 = 3 * 86_400;
/// Readings are grouped into at most this long.
const LONGEST_BUCKET_MS: i64 = 15 * 60_000;

const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS samples (
    kind     INTEGER NOT NULL,
    start_ms INTEGER NOT NULL,
    end_ms   INTEGER NOT NULL,
    value    REAL NOT NULL,
    revision INTEGER NOT NULL,
    PRIMARY KEY (kind, start_ms)
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS samples_revision ON samples(kind, revision);
CREATE TABLE IF NOT EXISTS nights (
    id       INTEGER PRIMARY KEY,
    start_ms INTEGER NOT NULL,
    end_ms   INTEGER NOT NULL,
    data     TEXT NOT NULL,
    revision INTEGER NOT NULL
);
";

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, uniffi::Enum)]
pub enum SampleKind {
    /// Beats per minute.
    HeartRate,
    /// Milliseconds.
    HrvRmssd,
    /// Milliseconds.
    HrvSdnn,
    /// Breaths per minute.
    RespiratoryRate,
    /// Percent.
    OxygenSaturation,
    /// Kilocalories.
    ActiveEnergy,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct Sample {
    pub start_ms: i64,
    pub end_ms: i64,
    pub value: f64,
    pub revision: i64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
pub enum SleepStage {
    Deep,
    Light,
    Rem,
    Awake,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize, uniffi::Record)]
pub struct Segment {
    pub stage: SleepStage,
    pub start_ms: i64,
    pub end_ms: i64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum Sex {
    Female,
    Male,
    Unspecified,
}

/// What the calorie and sleep-stage calculations need to know about the wearer.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct Profile {
    pub age_years: Option<f64>,
    pub height_m: Option<f64>,
    pub weight_kg: Option<f64>,
    pub sex: Sex,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct Night {
    /// Stays the same when a later sync refines the night.
    pub id: i64,
    pub revision: i64,
    pub start_ms: i64,
    pub end_ms: i64,
    /// Empty when the ring did not record enough to tell the stages apart.
    pub segments: Vec<Segment>,
    pub asleep_s: i64,
    pub deep_s: i64,
    pub light_s: i64,
    pub rem_s: i64,
    pub awake_s: i64,
    /// Share of the time in bed spent asleep, 0 to 1.
    pub efficiency: Option<f64>,
    pub average_heart_rate: Option<f64>,
    /// The lowest average over any half hour of the night.
    pub resting_heart_rate: Option<f64>,
    /// Average RMSSD.
    pub hrv_ms: Option<f64>,
    pub respiratory_rate: Option<f64>,
    pub oxygen_percent: Option<f64>,
    pub temperature_c: Option<f64>,
    /// Against the average of up to 14 nights before; needs at least three.
    pub temperature_deviation_c: Option<f64>,
}

#[derive(Serialize, Deserialize, PartialEq)]
struct StoredNight {
    segments: Vec<Segment>,
    temperature_c: Option<f64>,
}

#[derive(uniffi::Object)]
pub struct HealthStore {
    directory: PathBuf,
    db: Mutex<Connection>,
    /// Working out the health data can take a while. The screens read through their own connection,
    /// so they show the last state meanwhile instead of standing still.
    reader: Mutex<Connection>,
}

#[uniffi::export]
impl HealthStore {
    #[uniffi::constructor]
    pub fn open(directory: String) -> Result<Self, CoreError> {
        let directory = PathBuf::from(directory);
        let path = directory.join("health.db");
        let db = Connection::open(&path)?;
        // With this log, reading goes on while something else writes.
        db.pragma_update(None, "journal_mode", "WAL")?;
        db.execute_batch(SCHEMA)?;
        let reader = Connection::open_with_flags(&path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
        Ok(Self { directory, db: Mutex::new(db), reader: Mutex::new(reader) })
    }

    /// Bring the health data up to date with the downloaded events. Returns whether anything
    /// changed.
    pub fn analyze(&self, profile: Profile) -> Result<bool, CoreError> {
        let path = self.directory.join(EVENTS_DB);
        if !path.exists() {
            return Ok(false);
        }
        let events = Connection::open_with_flags(&path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
        let mut db = self.lock();

        // A new weight or a new version of the calculations applies to the past as well.
        let basis = format!("{ALGORITHM_VERSION} {profile:?}");
        let everything = meta(&db, "basis")?.as_deref() != Some(&basis);

        let mut found = Found::default();
        for (serial, hardware_id) in devices(&events)? {
            let loaded = load(&events, &serial, everything)?;
            for boot in split_boots(loaded.events) {
                found.add(&boot, loaded.first_id, &hardware_id, &profile);
            }
        }

        let tx = db.transaction()?;
        let revision = meta(&tx, "revision")?.and_then(|r| r.parse().ok()).unwrap_or(0) + 1;
        let mut changed = false;
        for reading in &found.readings {
            changed |= save_reading(&tx, reading, revision)?;
        }
        for night in found.nights {
            changed |= save_night(&tx, night, revision)?;
        }
        if changed {
            set_meta(&tx, "revision", &revision.to_string())?;
        }
        set_meta(&tx, "basis", &basis)?;
        tx.commit()?;
        Ok(changed)
    }

    /// Samples that start in `from_ms..to_ms`, oldest first.
    pub fn samples(
        &self,
        kind: SampleKind,
        from_ms: i64,
        to_ms: i64,
    ) -> Result<Vec<Sample>, CoreError> {
        samples(&self.reader(), kind, from_ms, to_ms)
    }

    /// Samples that changed after `revision`, in the order they changed.
    pub fn samples_since(
        &self,
        kind: SampleKind,
        revision: i64,
    ) -> Result<Vec<Sample>, CoreError> {
        query_samples(
            &self.reader(),
            "SELECT start_ms, end_ms, value, revision FROM samples
             WHERE kind = ?1 AND revision > ?2 ORDER BY revision, start_ms",
            params![kind as i64, revision],
        )
    }

    /// Nights that ended in `from_ms..to_ms`, oldest first.
    pub fn nights(&self, from_ms: i64, to_ms: i64) -> Result<Vec<Night>, CoreError> {
        let db = self.reader();
        query_nights(&db, "end_ms >= ?1 AND end_ms < ?2 ORDER BY start_ms", params![from_ms, to_ms])
    }

    /// Nights that changed after `revision`, in the order they changed.
    pub fn nights_since(&self, revision: i64) -> Result<Vec<Night>, CoreError> {
        query_nights(&self.reader(), "revision > ?1 ORDER BY revision, start_ms", params![revision])
    }
}

impl HealthStore {
    fn lock(&self) -> MutexGuard<'_, Connection> {
        self.db.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn reader(&self) -> MutexGuard<'_, Connection> {
        self.reader.lock().unwrap_or_else(|e| e.into_inner())
    }
}

#[derive(Default)]
struct Found {
    readings: Vec<Reading>,
    nights: Vec<NightData>,
}

impl Found {
    /// Take what `boot` says, except for stretches that began before the first loaded event:
    /// those would come out incomplete and must not replace the whole version already stored.
    fn add(&mut self, boot: &Boot, first_id: Option<i64>, hardware_id: &str, profile: &Profile) {
        let first = first_id.and_then(|id| boot.events.iter().find(|e| e.id == id));
        let from_ms = first.map(|e| {
            boot.unix_ms(e.ds, e.captured_unix).map_or(i64::MAX, |t| t + LONGEST_BUCKET_MS)
        });
        self.readings.extend(
            metrics::readings(boot, hardware_id, profile)
                .into_iter()
                .filter(|r| from_ms.is_none_or(|from| r.1 >= from)),
        );
        self.nights.extend(
            metrics::nights(boot, profile)
                .into_iter()
                .filter(|n| first.is_none_or(|e| n.start_ds >= e.ds)),
        );
    }
}

struct Loaded {
    events: Vec<Event>,
    /// Set when older events were left out: the first event that was not.
    first_id: Option<i64>,
}

fn load(db: &Connection, serial: &str, everything: bool) -> Result<Loaded, CoreError> {
    let last: Option<i64> = db.query_row(
        "SELECT MAX(captured_unix) FROM events WHERE serial = ?1",
        [serial],
        |r| r.get(0),
    )?;
    let first_id: Option<i64> = match last {
        Some(last) if !everything => db.query_row(
            "SELECT MIN(id) FROM events WHERE serial = ?1 AND captured_unix >= ?2",
            params![serial, last - LOOKBACK_S],
            |r| r.get(0),
        )?,
        _ => None,
    };
    let older: bool = match first_id {
        Some(id) => db.query_row(
            "SELECT EXISTS(SELECT 1 FROM events WHERE serial = ?1 AND id < ?2)",
            params![serial, id],
            |r| r.get(0),
        )?,
        None => false,
    };
    // Clock points are always needed, however old.
    let mut statement = db.prepare(
        "SELECT id, ring_timestamp, tag, decoded_json, captured_unix FROM events
         WHERE serial = ?1 AND decoded_json IS NOT NULL
           AND (id >= ?2 OR tag IN (0x41, 0x42, 0x85))
         ORDER BY id",
    )?;
    let rows = statement.query_map(params![serial, first_id.unwrap_or(0)], |r| {
        Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get::<_, String>(3)?, r.get(4)?))
    })?;
    let mut events = Vec::new();
    for row in rows {
        let (id, ds, tag, json, captured_unix) = row?;
        let Ok(value) = serde_json::from_str(&json) else { continue };
        events.push(Event { id, ds, tag, json, value, captured_unix });
    }
    // The boundary event itself may have been skipped as undecoded.
    let first_id =
        first_id.filter(|_| older).and_then(|id| events.iter().map(|e| e.id).find(|e| *e >= id));
    Ok(Loaded { events, first_id })
}

fn devices(db: &Connection) -> Result<Vec<(String, String)>, CoreError> {
    let mut statement = db.prepare("SELECT serial, COALESCE(hardware_id, '') FROM device")?;
    let rows = statement.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?;
    Ok(rows.collect::<Result<_, _>>()?)
}

fn meta(db: &Connection, key: &str) -> Result<Option<String>, CoreError> {
    Ok(db.query_row("SELECT value FROM meta WHERE key = ?1", [key], |r| r.get(0)).optional()?)
}

fn set_meta(db: &Connection, key: &str, value: &str) -> Result<(), CoreError> {
    db.execute("INSERT OR REPLACE INTO meta (key, value) VALUES (?1, ?2)", [key, value])?;
    Ok(())
}

fn save_reading(db: &Connection, r: &Reading, revision: i64) -> Result<bool, CoreError> {
    let (kind, start, end, value) = *r;
    let changed = db
        .prepare_cached(
            "INSERT INTO samples (kind, start_ms, end_ms, value, revision)
             VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT (kind, start_ms) DO UPDATE
             SET end_ms = excluded.end_ms, value = excluded.value, revision = excluded.revision
             WHERE ABS(value - excluded.value) > 0.001 OR end_ms <> excluded.end_ms",
        )?
        .execute(params![kind as i64, start, end, value, revision])?;
    Ok(changed > 0)
}

/// A night that overlaps stored ones is their newer version and takes over the first one's id.
fn save_night(db: &Connection, night: NightData, revision: i64) -> Result<bool, CoreError> {
    let data = serde_json::to_string(&StoredNight {
        segments: night.segments,
        temperature_c: night.temperature_c,
    })
    .map_err(|e| CoreError::Storage(e.to_string()))?;
    let mut statement = db.prepare(
        "SELECT id, start_ms, end_ms, data FROM nights
         WHERE start_ms < ?2 AND end_ms > ?1 ORDER BY id",
    )?;
    let overlapping: Vec<(i64, i64, i64, String)> = statement
        .query_map(params![night.start_ms, night.end_ms], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?))
        })?
        .collect::<Result<_, _>>()?;
    let Some((id, start, end, old)) = overlapping.first() else {
        db.execute(
            "INSERT INTO nights (start_ms, end_ms, data, revision) VALUES (?1, ?2, ?3, ?4)",
            params![night.start_ms, night.end_ms, data, revision],
        )?;
        return Ok(true);
    };
    if overlapping.len() == 1 && (*start, *end, old) == (night.start_ms, night.end_ms, &data) {
        return Ok(false);
    }
    for (other, ..) in &overlapping[1..] {
        db.execute("DELETE FROM nights WHERE id = ?1", [other])?;
    }
    db.execute(
        "UPDATE nights SET start_ms = ?2, end_ms = ?3, data = ?4, revision = ?5 WHERE id = ?1",
        params![id, night.start_ms, night.end_ms, data, revision],
    )?;
    Ok(true)
}

fn query_samples(
    db: &Connection,
    sql: &str,
    args: impl rusqlite::Params,
) -> Result<Vec<Sample>, CoreError> {
    let mut statement = db.prepare_cached(sql)?;
    let rows = statement.query_map(args, |r| {
        Ok(Sample {
            start_ms: r.get(0)?,
            end_ms: r.get(1)?,
            value: r.get(2)?,
            revision: r.get(3)?,
        })
    })?;
    Ok(rows.collect::<Result<_, _>>()?)
}

fn samples(
    db: &Connection,
    kind: SampleKind,
    from_ms: i64,
    to_ms: i64,
) -> Result<Vec<Sample>, CoreError> {
    query_samples(
        db,
        "SELECT start_ms, end_ms, value, revision FROM samples
         WHERE kind = ?1 AND start_ms >= ?2 AND start_ms < ?3 ORDER BY start_ms",
        params![kind as i64, from_ms, to_ms],
    )
}

fn query_nights(
    db: &Connection,
    condition: &str,
    args: impl rusqlite::Params,
) -> Result<Vec<Night>, CoreError> {
    let mut statement = db.prepare(&format!(
        "SELECT id, revision, start_ms, end_ms, data FROM nights WHERE {condition}"
    ))?;
    let rows: Vec<(i64, i64, i64, i64, String)> = statement
        .query_map(args, |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)))?
        .collect::<Result<_, _>>()?;
    rows.into_iter()
        .map(|(id, revision, start_ms, end_ms, data)| {
            let stored: StoredNight =
                serde_json::from_str(&data).map_err(|e| CoreError::Storage(e.to_string()))?;
            describe_night(db, id, revision, start_ms, end_ms, stored)
        })
        .collect()
}

fn average(values: impl Iterator<Item = f64>) -> Option<f64> {
    let (sum, n) = values.fold((0.0, 0usize), |(sum, n), v| (sum + v, n + 1));
    (n > 0).then(|| sum / n as f64)
}

fn describe_night(
    db: &Connection,
    id: i64,
    revision: i64,
    start_ms: i64,
    end_ms: i64,
    stored: StoredNight,
) -> Result<Night, CoreError> {
    let mut seconds: BTreeMap<u8, i64> = BTreeMap::new();
    for s in &stored.segments {
        *seconds.entry(s.stage as u8).or_default() += (s.end_ms - s.start_ms) / 1000;
    }
    let of = |stage: SleepStage| seconds.get(&(stage as u8)).copied().unwrap_or(0);
    let (deep_s, light_s, rem_s) =
        (of(SleepStage::Deep), of(SleepStage::Light), of(SleepStage::Rem));
    let asleep_s = deep_s + light_s + rem_s;

    let mean = |kind| -> Result<Option<f64>, CoreError> {
        Ok(average(samples(db, kind, start_ms, end_ms)?.into_iter().map(|s| s.value)))
    };
    let heart_rate = samples(db, SampleKind::HeartRate, start_ms, end_ms)?;
    let temperature_deviation_c = match stored.temperature_c {
        Some(now) => {
            let earlier = earlier_temperatures(db, start_ms)?;
            (earlier.len() >= 3).then(|| now - average(earlier.into_iter()).unwrap_or(now))
        }
        None => None,
    };
    Ok(Night {
        id,
        revision,
        start_ms,
        end_ms,
        asleep_s,
        deep_s,
        light_s,
        rem_s,
        awake_s: of(SleepStage::Awake),
        efficiency: (!stored.segments.is_empty())
            .then(|| asleep_s as f64 * 1000.0 / (end_ms - start_ms) as f64),
        average_heart_rate: average(heart_rate.iter().map(|s| s.value)),
        resting_heart_rate: resting_heart_rate(&heart_rate),
        hrv_ms: mean(SampleKind::HrvRmssd)?,
        respiratory_rate: mean(SampleKind::RespiratoryRate)?,
        oxygen_percent: mean(SampleKind::OxygenSaturation)?,
        temperature_c: stored.temperature_c,
        temperature_deviation_c,
        segments: stored.segments,
    })
}

/// Lowest average over any 30 minutes that has a heart rate for at least 20 of them.
fn resting_heart_rate(minutes: &[Sample]) -> Option<f64> {
    (0..minutes.len())
        .filter_map(|i| {
            let until = minutes[i].start_ms + 30 * 60_000;
            let window: Vec<f64> =
                minutes[i..].iter().take_while(|s| s.start_ms < until).map(|s| s.value).collect();
            (window.len() >= 20).then(|| average(window.into_iter())).flatten()
        })
        .min_by(f64::total_cmp)
}

fn earlier_temperatures(db: &Connection, before_ms: i64) -> Result<Vec<f64>, CoreError> {
    let mut statement = db.prepare_cached(
        "SELECT json_extract(data, '$.temperature_c') FROM nights
         WHERE start_ms < ?1 AND json_extract(data, '$.temperature_c') IS NOT NULL
         ORDER BY start_ms DESC LIMIT 14",
    )?;
    let rows = statement.query_map([before_ms], |r| r.get(0))?;
    Ok(rows.collect::<Result<_, _>>()?)
}

/// Whether `directory` holds ring data at all.
#[uniffi::export]
pub fn has_ring_data(directory: String) -> bool {
    Path::new(&directory).join(EVENTS_DB).exists()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn screens_can_read_during_an_analysis() {
        let directory = tempfile::tempdir().unwrap();
        let store = HealthStore::open(directory.path().to_str().unwrap().into()).unwrap();
        let mut db = store.lock();
        let tx = db.transaction().unwrap();
        set_meta(&tx, "basis", "half done").unwrap();
        // Would never return if it waited for the analysis.
        assert_eq!(store.nights(0, i64::MAX).unwrap(), []);
        assert_eq!(store.samples(SampleKind::HeartRate, 0, i64::MAX).unwrap(), []);
        tx.commit().unwrap();
    }
}

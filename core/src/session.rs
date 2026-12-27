//! One Bluetooth connection to a ring.
//!
//! Every call blocks until the ring has answered, so the app must stay off its main thread.

use std::cell::RefCell;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use oura_link::client::{BatchProgress, SyncOutcome};
use oura_link::{Error, OuraClient};
use oura_protocol::device::ring_identity;
use oura_link::transport::Transport;
use oura_protocol::protocol::{self, feature, feature_mode, subscription_mode, CAPTURE_FEATURES};
use oura_store::Store;
use tokio::runtime::Runtime;
use tokio::sync::Notify;

use crate::motion::{Detector, Gesture, Sensitivity};
use crate::sim::SimulatedRing;
use crate::transport::{Link, LinkTransport, RingLink};
use crate::CoreError;

/// Name of the raw event database inside the app's data directory. It is a plain open_oura
/// store, so the `oura` command line tool can read a copy of it.
pub(crate) const EVENTS_DB: &str = "ring-events.db";

/// What the app switches on for a ring it has just paired. The raw optical sampler stays off:
/// nothing here uses it and it costs battery.
const DEFAULT_FEATURES: [u8; 5] = [
    feature::REAL_STEPS,
    feature::DAYTIME_HR,
    feature::EXERCISE_HR,
    feature::SPO2,
    feature::RESTING_HR,
];

#[derive(Clone, Debug, uniffi::Record)]
pub struct RingInfo {
    pub serial: String,
    pub model: String,
    pub color: Option<String>,
    pub size: Option<u8>,
    pub firmware: String,
    pub battery_percent: u8,
    pub charging: bool,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct SyncReport {
    pub events_received: u32,
    pub events_new: u32,
    /// False when the ring refused the clock. New data may then stay undated.
    pub clock_set: bool,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct FeatureState {
    pub id: u8,
    pub name: String,
    /// `None` when this ring does not have the feature.
    pub enabled: Option<bool>,
}

#[uniffi::export(with_foreign)]
pub trait SyncObserver: Send + Sync {
    fn progress(&self, events: u32, bytes_left: u32);
}

#[uniffi::export(with_foreign)]
pub trait LiveHeartRateObserver: Send + Sync {
    fn beat(&self, bpm: u16, interval_ms: u16);
}

#[uniffi::export(with_foreign)]
pub trait MotionObserver: Send + Sync {
    fn gesture(&self, gesture: Gesture);
    /// Once a second: how much the hand moved, in g per reading.
    fn movement(&self, level: f64);
}

/// A new random key for a ring. Save it before calling [`RingSession::pair`]: a ring whose key
/// is lost can only be factory-reset.
#[uniffi::export]
pub fn generate_key() -> Result<Vec<u8>, CoreError> {
    let mut key = vec![0u8; 16];
    getrandom::fill(&mut key).map_err(|e| CoreError::Storage(e.to_string()))?;
    Ok(key)
}

#[derive(uniffi::Object)]
pub struct RingSession {
    link: Arc<Link>,
    client: OuraClient<LinkTransport>,
    /// Held for the length of a call, so calls never interleave on the link.
    runtime: Mutex<Runtime>,
    stop_live: Notify,
    stop_motion: Notify,
}

#[uniffi::export]
impl RingSession {
    #[uniffi::constructor]
    pub fn new(link: Arc<dyn RingLink>) -> Arc<Self> {
        Self::over(Link::new(link))
    }

    /// A session with a simulated ring that holds a week of made-up data.
    #[uniffi::constructor]
    pub fn simulated() -> Arc<Self> {
        let ring = SimulatedRing::new(unix_now());
        let link = Link::new(ring.clone());
        ring.attach(&link);
        Self::over(link)
    }

    /// Pass on a notification from the ring.
    pub fn receive(&self, data: Vec<u8>) {
        self.link.receive(data);
    }

    /// The Bluetooth connection is gone. Calls that are waiting fail soon after.
    pub fn disconnected(&self) {
        self.link.close();
    }

    /// Install `key` on a factory-reset ring and switch its measurements on. Also succeeds when
    /// the ring already has this very key, so a pairing that broke off can be repeated.
    pub fn pair(&self, key: Vec<u8>, directory: String) -> Result<RingInfo, CoreError> {
        let key = key_bytes(&key)?;
        self.run(async {
            let installed = self.client.set_auth_key(&key).await;
            match (self.authenticate(&key).await, installed) {
                (Ok(()), _) => {}
                (Err(CoreError::Auth(_)), Err(_)) => return Err(CoreError::NotFactoryReset),
                (Err(e), _) => return Err(e),
            }
            // A ring that lacks one of these refuses it, which is fine.
            for id in DEFAULT_FEATURES {
                let _ = self.client.set_feature_mode(id, feature_mode::AUTOMATIC).await;
            }
            let info = self.read_info().await?;
            // The reset may have restarted the ring's clock, which the bookmark is based on.
            self.open_store(&directory)?.set_cursor(&info.serial, 0)?;
            Ok(info)
        })
    }

    /// Identify the ring and unlock it for this connection.
    pub fn connect(&self, key: Vec<u8>) -> Result<RingInfo, CoreError> {
        let key = key_bytes(&key)?;
        self.run(async {
            self.authenticate(&key).await?;
            self.read_info().await
        })
    }

    /// Download everything the ring recorded since the last sync. Call [`Self::connect`] first.
    /// An interrupted sync continues where it stopped.
    pub fn sync(
        &self,
        directory: String,
        observer: Arc<dyn SyncObserver>,
    ) -> Result<SyncReport, CoreError> {
        self.run(async {
            self.client.setup_app_stream().await.map_err(|e| self.error(e))?;
            // The clock event this makes the ring write is what dates its history.
            let clock_set = self.client.sync_time_app().await.is_ok();
            // Lets a night that just ended arrive in this sync instead of the next.
            let _ = self.client.check_sleep_analysis(false).await;

            let serial = self.client.serial().await.map_err(|e| self.error(e))?;
            let hardware = self.client.hardware_id().await.ok();
            let firmware = self.client.firmware().await.ok();
            let store = self.open_store(&directory)?;
            store.upsert_device(&serial, hardware.as_deref(), firmware.as_ref())?;

            let cursor = store.cursor(&serial)?;
            let (mut outcome, mut events_new) =
                self.drain(&store, &serial, cursor, &*observer).await?;
            if clock_set && outcome.events_synced == 0 && cursor > 0 {
                // Setting the clock always leaves a new event. Not seeing it means the ring's
                // counter restarted below the bookmark, so read from the start. Events that
                // are already stored are skipped.
                (outcome, events_new) = self.drain(&store, &serial, 0, &*observer).await?;
            }
            Ok(SyncReport { events_received: outcome.events_synced, events_new, clock_set })
        })
    }

    /// Stream heartbeats for up to `seconds`, or until [`Self::stop_live_heart_rate`].
    pub fn live_heart_rate(
        &self,
        seconds: u32,
        observer: Arc<dyn LiveHeartRateObserver>,
    ) -> Result<(), CoreError> {
        self.run(async {
            let stream = self.client.live_heart_rate(
                Duration::from_secs(seconds.into()),
                false,
                |s| observer.beat(s.bpm, s.ibi_ms),
            );
            let finished = tokio::select! {
                result = stream => Some(result),
                _ = self.stop_live.notified() => None,
            };
            match finished {
                Some(result) => result.map_err(|e| self.error(e))?,
                None => {
                    // The stream was dropped before it could put the ring back to normal.
                    let _ = self
                        .client
                        .set_feature_mode(feature::DAYTIME_HR, feature_mode::AUTOMATIC)
                        .await;
                    let _ = self
                        .client
                        .set_feature_subscription(feature::DAYTIME_HR, subscription_mode::OFF)
                        .await;
                }
            }
            if self.link.is_closed() {
                return Err(CoreError::LinkLost);
            }
            Ok(())
        })
    }

    pub fn stop_live_heart_rate(&self) {
        // Kept for the next call if none is running, so a stop is never missed.
        self.stop_live.notify_one();
    }

    /// Watch the hand's movement for up to `seconds`, or until [`Self::stop_motion`]. The ring
    /// sends about 50 readings a second meanwhile, which uses more battery than wearing it.
    pub fn watch_motion(
        &self,
        seconds: u32,
        sensitivity: Sensitivity,
        observer: Arc<dyn MotionObserver>,
    ) -> Result<(), CoreError> {
        self.run(async {
            let mut detector = Detector::new(sensitivity);
            let stream = self.client.stream_accelerometer(
                Duration::from_secs(seconds.into()),
                |sample| {
                    let step = detector.add(sample);
                    if let Some(gesture) = step.gesture {
                        observer.gesture(gesture);
                    }
                    if let Some(level) = step.movement {
                        observer.movement(level);
                    }
                },
            );
            let finished = tokio::select! {
                result = stream => Some(result),
                _ = self.stop_motion.notified() => None,
            };
            match finished {
                Some(result) => result.map_err(|e| self.error(e))?,
                // The stream was dropped before it could tell the ring to stop.
                None => {
                    let link = LinkTransport(self.link.clone());
                    let _ = link.write(&protocol::req_realtime_off()).await;
                }
            }
            if self.link.is_closed() {
                return Err(CoreError::LinkLost);
            }
            Ok(())
        })
    }

    pub fn stop_motion(&self) {
        self.stop_motion.notify_one();
    }

    /// The measurements the ring can take by itself, and whether they are on.
    pub fn features(&self) -> Result<Vec<FeatureState>, CoreError> {
        self.run(async { Ok(self.read_features().await) })
    }

    pub fn set_feature(&self, id: u8, enabled: bool) -> Result<Vec<FeatureState>, CoreError> {
        if !CAPTURE_FEATURES.iter().any(|f| f.0 == id) {
            return Err(CoreError::Protocol(format!("unknown feature {id}")));
        }
        self.run(async {
            let mode = if enabled { feature_mode::AUTOMATIC } else { feature_mode::OFF };
            self.client.set_feature_mode(id, mode).await.map_err(|e| self.error(e))?;
            Ok(self.read_features().await)
        })
    }
}

impl RingSession {
    fn over(link: Arc<Link>) -> Arc<Self> {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .build()
            .expect("a timer-only runtime needs no system resources");
        Arc::new(Self {
            client: OuraClient::new(LinkTransport(link.clone())),
            link,
            runtime: Mutex::new(runtime),
            stop_live: Notify::new(),
            stop_motion: Notify::new(),
        })
    }

    fn run<T>(
        &self,
        work: impl std::future::Future<Output = Result<T, CoreError>>,
    ) -> Result<T, CoreError> {
        // A panic in an earlier call leaves nothing behind that a new call could trip over.
        let runtime = self.runtime.lock().unwrap_or_else(|e| e.into_inner());
        if self.link.is_closed() {
            return Err(CoreError::LinkLost);
        }
        runtime.block_on(work)
    }

    fn error(&self, e: Error) -> CoreError {
        match e {
            _ if self.link.is_closed() => CoreError::LinkLost,
            Error::Auth(m) => CoreError::Auth(m),
            other => CoreError::Protocol(other.to_string()),
        }
    }

    fn open_store(&self, directory: &str) -> Result<Store, CoreError> {
        Ok(Store::open(Path::new(directory).join(EVENTS_DB))?)
    }

    async fn authenticate(&self, key: &[u8; 16]) -> Result<(), CoreError> {
        self.client.authenticate(key).await.map(|_| ()).map_err(|e| self.error(e))
    }

    async fn read_info(&self) -> Result<RingInfo, CoreError> {
        let serial = self.client.serial().await.map_err(|e| self.error(e))?;
        let firmware = self.client.firmware().await.map_err(|e| self.error(e))?;
        let battery = self.client.battery().await.map_err(|e| self.error(e))?;
        let hardware = self.client.hardware_id().await.unwrap_or_default();
        let code = self.client.product_code().await.unwrap_or_default();
        let identity = ring_identity(&hardware, &code);
        Ok(RingInfo {
            serial,
            model: identity.map_or("Oura Ring", |i| i.model).to_string(),
            color: identity.and_then(|i| i.color).map(str::to_string),
            size: identity.and_then(|i| i.size),
            firmware: firmware.firmware_version,
            battery_percent: battery.percent,
            charging: battery.charging_progress > 0,
        })
    }

    async fn read_features(&self) -> Vec<FeatureState> {
        self.client
            .capture_features()
            .await
            .into_iter()
            .map(|f| FeatureState {
                id: f.id,
                // The app has no step count, so it should not seem to promise one.
                name: f.name.trim_end_matches(" (real steps)").to_string(),
                enabled: f.mode.map(|m| m != feature_mode::OFF),
            })
            .collect()
    }

    /// Returns the outcome and how many events were not stored before.
    async fn drain(
        &self,
        store: &Store,
        serial: &str,
        cursor: u32,
        observer: &dyn SyncObserver,
    ) -> Result<(SyncOutcome, u32), CoreError> {
        let batch = RefCell::new(Vec::new());
        let mut inserted = 0;
        let mut failure = None;
        let outcome = self
            .client
            .drain_events(
                cursor,
                |event| {
                    batch.borrow_mut().push(event.clone());
                    true
                },
                |p: &BatchProgress| {
                    // Events and bookmark are saved together, so neither can get ahead.
                    match store.commit_batch(serial, &batch.take(), p.next_cursor) {
                        Ok(n) => inserted += n,
                        Err(e) => {
                            failure = Some(e);
                            return false;
                        }
                    }
                    observer.progress(p.events_synced, p.bytes_left);
                    true
                },
            )
            .await;
        if let Some(e) = failure {
            return Err(e.into());
        }
        Ok((outcome.map_err(|e| self.error(e))?, inserted))
    }
}

fn key_bytes(key: &[u8]) -> Result<[u8; 16], CoreError> {
    key.try_into().map_err(|_| CoreError::Auth("a key has 16 bytes".into()))
}

pub(crate) fn unix_now() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs() as i64)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{HealthStore, Profile, SampleKind, Sex, SleepStage};

    struct Quiet;
    impl SyncObserver for Quiet {
        fn progress(&self, _: u32, _: u32) {}
    }

    struct Beats(Mutex<Vec<u16>>);
    impl LiveHeartRateObserver for Beats {
        fn beat(&self, bpm: u16, _: u16) {
            self.0.lock().unwrap().push(bpm);
        }
    }

    struct Bench {
        ring: Arc<SimulatedRing>,
        session: Arc<RingSession>,
        directory: tempfile::TempDir,
    }

    impl Bench {
        fn new() -> Self {
            let ring = SimulatedRing::new(unix_now());
            let link = Link::new(ring.clone());
            ring.attach(&link);
            Self { ring, session: RingSession::over(link), directory: tempfile::tempdir().unwrap() }
        }

        fn path(&self) -> String {
            self.directory.path().to_str().unwrap().into()
        }

        fn pair(&self) -> Vec<u8> {
            let key = generate_key().unwrap();
            self.session.pair(key.clone(), self.path()).unwrap();
            key
        }

        fn sync(&self) -> SyncReport {
            self.session.sync(self.path(), Arc::new(Quiet)).unwrap()
        }
    }

    fn profile() -> Profile {
        Profile {
            age_years: Some(32.0),
            height_m: Some(1.78),
            weight_kg: Some(74.0),
            sex: Sex::Unspecified,
        }
    }

    #[test]
    fn pairs_once_and_unlocks_with_the_key() {
        let bench = Bench::new();
        let key = bench.pair();
        let info = bench.session.connect(key.clone()).unwrap();
        assert_eq!((info.model.as_str(), info.size), ("Oura Ring 4", Some(10)));
        assert_eq!(info.battery_percent, 82);

        bench.session.pair(key, bench.path()).expect("repeating it with the same key is fine");
        let again = bench.session.pair(generate_key().unwrap(), bench.path());
        assert!(matches!(again, Err(CoreError::NotFactoryReset)), "{again:?}");
        let wrong = bench.session.connect(vec![1; 16]);
        assert!(matches!(wrong, Err(CoreError::Auth(_))), "{wrong:?}");
    }

    #[test]
    fn pairing_switches_measurements_on() {
        let bench = Bench::new();
        bench.pair();
        let on: Vec<u8> = bench
            .session
            .features()
            .unwrap()
            .into_iter()
            .filter(|f| f.enabled == Some(true))
            .map(|f| f.id)
            .collect();
        assert_eq!(on.len(), DEFAULT_FEATURES.len());
        assert!(!on.contains(&feature::CVA_PPG_SAMPLER));
    }

    #[test]
    fn a_week_of_ring_data_becomes_health_data() {
        let bench = Bench::new();
        bench.pair();
        let report = bench.sync();
        assert!(report.clock_set);
        assert_eq!(report.events_received, report.events_new);

        let health = HealthStore::open(bench.path()).unwrap();
        assert!(health.analyze(profile()).unwrap());
        let nights = health.nights(0, i64::MAX).unwrap();
        assert_eq!(nights.len(), 7);
        for n in &nights {
            println!(
                "{:.1} h asleep, deep {} light {} rem {} awake {} min, eff {:.2?}, hr {:.1?}/{:.1?}, hrv {:.0?}, br {:.1?}, o2 {:.1?}, t {:.2?} {:.2?}",
                n.asleep_s as f64 / 3600.0, n.deep_s / 60, n.light_s / 60, n.rem_s / 60, n.awake_s / 60,
                n.efficiency, n.resting_heart_rate, n.average_heart_rate, n.hrv_ms,
                n.respiratory_rate, n.oxygen_percent, n.temperature_c, n.temperature_deviation_c
            );
            assert!((6.0..9.0).contains(&(n.asleep_s as f64 / 3600.0)));
            assert!((45.0..60.0).contains(&n.resting_heart_rate.unwrap()));
            assert!((30.0..90.0).contains(&n.hrv_ms.unwrap()));
            assert!((13.0..16.5).contains(&n.respiratory_rate.unwrap()));
            assert!((95.0..100.0).contains(&n.oxygen_percent.unwrap()));
            assert!((35.0..36.5).contains(&n.temperature_c.unwrap()));
            assert!(n.segments.iter().any(|s| s.stage == SleepStage::Deep));
            assert!(n.segments.windows(2).all(|w| w[0].end_ms <= w[1].start_ms));
        }
        assert!(nights[6].temperature_deviation_c.is_some());
        for kind in [SampleKind::HeartRate, SampleKind::HrvSdnn, SampleKind::ActiveEnergy] {
            assert!(health.samples(kind, 0, i64::MAX).unwrap().len() > 100, "{kind:?}");
        }
        let now = unix_now() * 1000;
        assert!(health.samples(SampleKind::HeartRate, now, i64::MAX).unwrap().is_empty());
    }

    #[test]
    fn a_second_sync_changes_nothing_that_was_there() {
        let bench = Bench::new();
        bench.pair();
        bench.sync();
        let health = HealthStore::open(bench.path()).unwrap();
        health.analyze(profile()).unwrap();
        let last = |h: &HealthStore| {
            let heart = h.samples(SampleKind::HeartRate, 0, i64::MAX).unwrap();
            heart.iter().map(|s| s.revision).max().unwrap()
        };
        let before = last(&health);

        let report = bench.sync();
        assert_eq!(report.events_new, 1, "just the new clock event");
        health.analyze(profile()).unwrap();
        assert!(health.samples_since(SampleKind::HeartRate, before).unwrap().is_empty());
        assert!(health.nights_since(before).unwrap().is_empty());

        // A new weight changes the calories, also of days already analysed.
        let heavier = Profile { weight_kg: Some(90.0), ..profile() };
        assert!(health.analyze(heavier).unwrap());
        assert!(!health.samples_since(SampleKind::ActiveEnergy, before).unwrap().is_empty());
        assert!(health.samples_since(SampleKind::HeartRate, before).unwrap().is_empty());
    }

    #[test]
    fn looking_at_recent_downloads_only_leaves_older_data_whole() {
        let bench = Bench::new();
        bench.pair();
        bench.sync();
        // Pretend the first part, up to the middle of the fourth night, came ten days earlier.
        let raw = rusqlite::Connection::open(bench.directory.path().join(EVENTS_DB)).unwrap();
        let split: i64 = raw
            .query_row(
                "SELECT (json_extract(decoded_json, '$.bedtime_start_ds')
                       + json_extract(decoded_json, '$.bedtime_end_ds')) / 2
                 FROM events WHERE tag = 0x76 ORDER BY id LIMIT 1 OFFSET 3",
                [],
                |r| r.get(0),
            )
            .unwrap();
        let health = HealthStore::open(bench.path()).unwrap();
        health.analyze(profile()).unwrap();
        let nights = health.nights(0, i64::MAX).unwrap();
        let heart = health.samples(SampleKind::HeartRate, 0, i64::MAX).unwrap();

        raw.execute(
            "UPDATE events SET captured_unix = captured_unix - 864000 WHERE ring_timestamp < ?1",
            [split],
        )
        .unwrap();
        assert!(!health.analyze(profile()).unwrap());
        assert_eq!(health.nights(0, i64::MAX).unwrap(), nights);
        assert_eq!(health.samples(SampleKind::HeartRate, 0, i64::MAX).unwrap(), heart);
    }

    #[test]
    fn a_restarted_ring_is_read_from_the_beginning() {
        let bench = Bench::new();
        bench.pair();
        bench.sync();
        bench.ring.reboot();
        let report = bench.sync();
        assert_eq!(report.events_new, 1);
        let store = Store::open(bench.directory.path().join(EVENTS_DB)).unwrap();
        assert!(store.cursor("SIMULATED0001").unwrap() < 10_000);
    }

    #[test]
    fn live_heart_rate_streams_and_stops() {
        let bench = Bench::new();
        bench.pair();
        let beats = Arc::new(Beats(Mutex::new(vec![])));
        std::thread::scope(|s| {
            s.spawn(|| {
                std::thread::sleep(Duration::from_millis(1500));
                bench.session.stop_live_heart_rate();
            });
            bench.session.live_heart_rate(30, beats.clone()).unwrap();
        });
        let beats = beats.0.lock().unwrap();
        assert!(beats.len() >= 2 && beats.iter().all(|b| (55..70).contains(b)), "{beats:?}");
        // Back to measuring by itself.
        let features = bench.session.features().unwrap();
        assert_eq!(features[0].enabled, Some(true));
    }

    #[derive(Default)]
    struct Motions(Mutex<(Vec<Gesture>, Vec<f64>)>);
    impl MotionObserver for Motions {
        fn gesture(&self, gesture: Gesture) {
            self.0.lock().unwrap().0.push(gesture);
        }
        fn movement(&self, level: f64) {
            self.0.lock().unwrap().1.push(level);
        }
    }

    #[test]
    fn motion_streams_gestures_and_stops() {
        let bench = Bench::new();
        bench.pair();
        let seen = Arc::new(Motions::default());
        std::thread::scope(|s| {
            s.spawn(|| {
                std::thread::sleep(Duration::from_millis(4500));
                bench.session.stop_motion();
            });
            bench.session.watch_motion(30, Sensitivity::Medium, seen.clone()).unwrap();
        });
        let seen = seen.0.lock().unwrap();
        assert_eq!(seen.0, [Gesture::DoubleTap]);
        assert!((2..=5).contains(&seen.1.len()), "{:?}", seen.1);
        bench.session.features().expect("the ring is free for other requests");
    }

    #[test]
    fn a_late_drink_shows_in_the_sample_nights() {
        let bench = Bench::new();
        bench.pair();
        bench.sync();
        let health = HealthStore::open(bench.path()).unwrap();
        health.analyze(profile()).unwrap();
        let nights = health.nights(0, i64::MAX).unwrap();
        let pick = |late: bool| -> Vec<f64> {
            let chosen = nights.iter().enumerate().filter(|(i, _)| (i % 2 == 1) == late);
            chosen.filter_map(|(_, n)| n.resting_heart_rate).collect()
        };
        let c = crate::compare_nights(pick(true), pick(false)).unwrap();
        assert!(c.low > 0.0, "{c:?}");
    }

    #[test]
    fn a_lost_connection_ends_the_call() {
        let bench = Bench::new();
        let key = bench.pair();
        bench.session.disconnected();
        assert!(matches!(bench.session.connect(key), Err(CoreError::LinkLost)));
    }
}

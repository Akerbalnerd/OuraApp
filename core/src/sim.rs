//! A made-up ring that speaks the real protocol.
//!
//! It answers byte for byte like a Ring 4 on the older `GetEvent` download path and holds a week
//! of invented data. The tests and the app's demo mode run against it, so everything but the
//! radio is exercised without a ring. It says nothing about whether a real ring behaves the
//! same; that knowledge is in open_oura's docs.

use std::sync::{Arc, Mutex, Weak};
use std::time::Duration;

use oura_protocol::auth::encrypt_nonce;
use oura_protocol::protocol::{feature, feature_mode, Packet};

use crate::session::unix_now;
use crate::transport::{Link, RingLink};

const NIGHTS: i64 = 7;
const NONCE: [u8; 15] = [7; 15];
/// The counter starts this long before the oldest data.
const HEAD_START_S: i64 = 86_400;

pub(crate) struct SimulatedRing {
    state: Arc<Mutex<State>>,
    link: Mutex<Weak<Link>>,
}

struct State {
    key: Option<[u8; 16]>,
    unlocked: bool,
    boot_unix: i64,
    /// `(ds, tag, body)`, sorted; no two share a `ds`.
    events: Vec<(u32, u8, Vec<u8>)>,
    modes: [u8; 16],
    /// Number of the running live stream, if any.
    live: Option<u32>,
    /// The same for the motion stream.
    motion: Option<u32>,
    streams: u32,
}

impl SimulatedRing {
    pub fn new(now: i64) -> Arc<Self> {
        let boot_unix = now - (NIGHTS + 1) * 86_400 - HEAD_START_S;
        Arc::new(Self {
            state: Arc::new(Mutex::new(State {
                key: None,
                unlocked: false,
                boot_unix,
                events: record(boot_unix, now),
                modes: [feature_mode::OFF; 16],
                live: None,
                motion: None,
                streams: 0,
            })),
            link: Mutex::new(Weak::new()),
        })
    }

    pub fn attach(&self, link: &Arc<Link>) {
        *self.link.lock().unwrap() = Arc::downgrade(link);
    }

    /// Restart the counter near zero and forget all events, as a hardware reset does.
    #[cfg(test)]
    pub fn reboot(&self) {
        let mut state = self.state.lock().unwrap();
        state.boot_unix = unix_now() - 60;
        state.events.clear();
    }
}

impl RingLink for SimulatedRing {
    fn write(&self, data: Vec<u8>) {
        let link = self.link.lock().unwrap().clone();
        let (Some(ring), Some(request)) = (link.upgrade(), Packet::parse(&data)) else { return };
        let mut state = self.state.lock().unwrap();
        let (live_before, motion_before) = (state.live, state.motion);
        let answers = state.answer(&request);
        let (live, motion) = (state.live, state.motion);
        drop(state);
        for answer in answers {
            ring.receive(answer.encode());
        }
        if live.is_some() && live != live_before {
            let (state, link) = (self.state.clone(), link.clone());
            std::thread::spawn(move || stream_heart_rate(&state, live, &link));
        }
        if motion.is_some() && motion != motion_before {
            let state = self.state.clone();
            std::thread::spawn(move || stream_motion(&state, motion, &link));
        }
    }
}

/// Send a hand at rest that double-taps every six seconds, first after two.
fn stream_motion(state: &Mutex<State>, stream: Option<u32>, link: &Weak<Link>) {
    for frame in 0u32.. {
        let Some(ring) = link.upgrade().filter(|l| !l.is_closed()) else { return };
        if state.lock().unwrap().motion != stream {
            return;
        }
        // Two readings to a frame, 50 readings a second.
        let force = if matches!(frame % 150, 50 | 57) { 14_000i16 } else { 0 };
        let tremble = (frame % 5) as i16 * 8;
        let mut data = vec![0x33, 14, 50, frame as u8];
        for _ in 0..2 {
            for axis in [900 + tremble, 1200, 8000 + force] {
                data.extend(axis.to_le_bytes());
            }
        }
        ring.receive(data);
        drop(ring);
        std::thread::sleep(Duration::from_millis(40));
    }
}

/// Send one beat after the other until the stream is stopped or the app is gone. The rate
/// follows six breaths a minute.
fn stream_heart_rate(state: &Mutex<State>, stream: Option<u32>, link: &Weak<Link>) {
    let mut at = 0.0;
    loop {
        let Some(ring) = link.upgrade().filter(|l| !l.is_closed()) else { return };
        if state.lock().unwrap().live != stream {
            return;
        }
        let ibi = (960.0 + 45.0 * (at / 10_000.0 * std::f64::consts::TAU).sin()) as u16;
        at += f64::from(ibi);
        let [low, high] = ibi.to_le_bytes();
        // The top four bits say the beat is valid.
        ring.receive(vec![0x2f, 8, 0x28, feature::DAYTIME_HR, 0, 0, 0, 0, low, high | 0x10]);
        drop(ring);
        std::thread::sleep(Duration::from_millis(ibi.into()));
    }
}

impl State {
    fn answer(&mut self, request: &Packet) -> Vec<Packet> {
        let p = &request.payload;
        let one = |tag, payload: Vec<u8>| vec![Packet::new(tag, payload)];
        // Everything but identification and unlocking needs the key.
        let open = matches!(request.tag, 0x08 | 0x18 | 0x24)
            || (request.tag == 0x2f && matches!(p.first(), Some(0x2b | 0x2d)));
        if !open && !self.unlocked {
            return one(0x2f, vec![0x2f, 0x01]);
        }
        match request.tag {
            0x06 => {
                self.motion = None;
                if p.first().is_some_and(|mask| mask & 0x20 != 0) {
                    self.streams += 1;
                    self.motion = Some(self.streams);
                }
                one(0x07, vec![0])
            }
            // Firmware 2.12.3.
            0x08 => one(0x09, vec![2, 1, 0, 2, 12, 3, 1, 0, 1, 5, 0, 12, 1, 2, 3, 4, 5, 6]),
            0x0c => one(0x0d, vec![82, 0, 0, 0, 0, 0]),
            0x10 => self.history(p),
            0x12 => {
                let unix = &p[..4];
                self.log(0x42, unix.to_vec());
                one(0x13, vec![0; 5])
            }
            0x16 => one(0x17, p.clone()),
            0x18 => {
                let mut data = vec![0];
                match p.first() {
                    Some(0x08) => data.extend(b"SIMULATED0001"),
                    Some(0x18) => data.extend(b"ORE_06"),
                    // Ring 4, size 10, black.
                    Some(0x28) => data.extend([1, 0, 0, 0, 10, 0, 0, 0, 4]),
                    _ => {}
                }
                one(0x19, data)
            }
            0x1c => one(0x1d, vec![0]),
            0x24 if self.key.is_none() => {
                self.key = p.as_slice().try_into().ok();
                one(0x25, vec![0])
            }
            0x24 => one(0x25, vec![1]),
            0x28 => one(0x29, vec![0]),
            0x2f => self.extended(p),
            _ => vec![],
        }
    }

    fn extended(&mut self, p: &[u8]) -> Vec<Packet> {
        let feature = p.get(1).copied().unwrap_or(0);
        let value = p.get(2).copied().unwrap_or(0);
        let slot = usize::from(feature) % self.modes.len();
        let payload = match p[0] {
            0x2b => [&[0x2c][..], &NONCE].concat(),
            0x2d => {
                let expected = self.key.map(|k| encrypt_nonce(&k, &NONCE));
                self.unlocked = expected.is_some_and(|e| e == p[1..]);
                vec![0x2e, u8::from(!self.unlocked)]
            }
            0x20 => vec![0x21, feature, self.modes[slot], 0, 0, 0],
            0x22 => {
                self.modes[slot] = value;
                if feature == feature::DAYTIME_HR {
                    if value != feature_mode::CONNECTED_LIVE {
                        self.live = None;
                    } else if self.live.is_none() {
                        self.streams += 1;
                        self.live = Some(self.streams);
                    }
                }
                vec![0x23, feature, 0]
            }
            0x26 => vec![0x27, feature, 0],
            // Not supported, like rings without the extended download.
            _ => vec![0x00],
        };
        vec![Packet::new(0x2f, payload)]
    }

    /// `GetEvent`: events from a counter value on, then a summary with the bytes left.
    fn history(&self, p: &[u8]) -> Vec<Packet> {
        let start = u32::from_le_bytes([p[0], p[1], p[2], p[3]]);
        let from = self.events.partition_point(|e| e.0 < start);
        let until = self.events.len().min(from + usize::from(p[4]));
        let mut out: Vec<Packet> = self.events[from..until]
            .iter()
            .map(|(ds, tag, body)| Packet::new(*tag, [&ds.to_le_bytes()[..], body].concat()))
            .collect();
        let left: usize = self.events[until..].iter().map(|e| e.2.len() + 6).sum();
        let mut summary = vec![(until - from) as u8, 0];
        summary.extend((left as u32).to_le_bytes());
        summary.extend([0, 0]);
        out.push(Packet::new(0x11, summary));
        out
    }

    fn log(&mut self, tag: u8, body: Vec<u8>) {
        let now = ((unix_now() - self.boot_unix) * 10) as u32;
        let next = self.events.last().map_or(0, |e| e.0 + 1);
        self.events.push((now.max(next), tag, body));
    }
}

/// Small deterministic random numbers in 0..1.
struct Noise(u64);

impl Noise {
    fn next(&mut self) -> f64 {
        self.0 = self.0.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1_442_695_040_888_963_407);
        (self.0 >> 33) as f64 / (1u64 << 31) as f64
    }

    /// Roughly bell-shaped, mean 0, deviation 1.
    fn bell(&mut self) -> f64 {
        ((0..12).map(|_| self.next()).sum::<f64>()) - 6.0
    }
}

#[derive(Clone, Copy, PartialEq)]
enum Phase {
    Deep,
    Light,
    Rem,
    Awake,
}

/// Sleep in 90-minute cycles: deep sleep early in the night, REM late.
fn phase(minute: i64, length: i64) -> Phase {
    if minute < 9 || minute >= length - 5 || minute % 137 == 0 {
        return Phase::Awake;
    }
    let (cycle, at) = ((minute - 9) / 90, (minute - 9) % 90);
    let deep = [35, 28, 14, 4, 0, 0][cycle.min(5) as usize];
    let rem = [8, 18, 26, 32, 34, 34][cycle.min(5) as usize];
    match at {
        _ if (12..12 + deep).contains(&at) => Phase::Deep,
        _ if at >= 90 - rem => Phase::Rem,
        _ => Phase::Light,
    }
}

fn record(boot_unix: i64, now: i64) -> Vec<(u32, u8, Vec<u8>)> {
    let mut log: Vec<(i64, u8, Vec<u8>)> = Vec::new();
    let ds = |ms: i64| (ms - boot_unix * 1000) / 100;
    let mut noise = Noise(2026);

    log.push((ds((boot_unix + 60) * 1000), 0x42, ((boot_unix + 60) as u32).to_le_bytes().to_vec()));
    for night in (0..NIGHTS).rev() {
        let minutes = 455 + (noise.next() * 50.0) as i64;
        let end = (now - 3 * 3600 - night * 86_400) * 1000 + (noise.next() * 1.2e6) as i64;
        let start = end - minutes * 60_000;
        // Some nights are a little better than others.
        // Every other one follows a late drink, for the app's sample experiment.
        let drink = if night % 2 == 1 { 4.0 } else { 0.0 };
        let base = 50.5 + drink + noise.bell() * 0.8;
        let rmssd = 60.0 - (base - 51.0) * 3.0 + noise.bell() * 3.0;
        let warmth = noise.bell() * 0.12;
        sleep(&mut log, &mut noise, start, minutes, (base, rmssd, warmth), &ds);
        let window = [ds(start) as u32, ds(end) as u32];
        log.push((ds(end) + 3000, 0x76, window.iter().flat_map(|w| w.to_le_bytes()).collect()));
        day(&mut log, &mut noise, end, (end + 86_400_000 - 9 * 3_600_000).min(now * 1000), &ds);
    }

    log.sort_by_key(|e| e.0);
    let mut last = 0;
    log.into_iter()
        .map(|(ds, tag, body)| {
            last = (ds as u32).max(last + 1);
            (last, tag, body)
        })
        .collect()
}

fn sleep(
    log: &mut Vec<(i64, u8, Vec<u8>)>,
    noise: &mut Noise,
    start: i64,
    minutes: i64,
    (base, rmssd, warmth): (f64, f64, f64),
    ds: &impl Fn(i64) -> i64,
) {
    let end = start + minutes * 60_000;
    let phase_at = |t: i64| phase((t - start) / 60_000, minutes);
    let rate = |t: i64| {
        let settled = (t - start) as f64 / (end - start) as f64;
        base + 4.0 * (1.0 - settled)
            + match phase_at(t) {
                Phase::Deep => -1.0,
                Phase::Light => 1.0,
                Phase::Rem => 5.0,
                Phase::Awake => 13.0,
            }
    };

    let mut t = start;
    let mut drift = 0.0;
    while t < end {
        let mut ibis = [0u16; 6];
        for ibi in &mut ibis {
            let breathing = (t as f64 / 1000.0 / 4.2 * std::f64::consts::TAU).sin();
            drift = 0.9 * drift + noise.bell() * if phase_at(t) == Phase::Rem { 1.2 } else { 0.3 };
            *ibi = (60_000.0 / (rate(t) + drift) + breathing * rmssd * 0.55 + noise.bell() * 9.0) as u16;
            t += i64::from(*ibi);
        }
        log.push((ds(t), 0x60, pack_beats(ibis)));
    }

    let mut temperatures = Vec::new();
    for (i, t) in (start..end).step_by(30_000).enumerate() {
        let restless = match phase_at(t) {
            Phase::Awake => 1.0,
            Phase::Light if noise.next() < 0.06 => 0.4,
            Phase::Rem if noise.next() < 0.05 => 0.2,
            _ => 0.0,
        };
        let shake = restless * (0.5 + noise.next());
        let quiet = 0.02 + 0.02 * noise.next();
        log.push((ds(t), 0x72, pack_motion([
            quiet * 4.0 + shake * 6.0,
            quiet * 10.0 + shake * 40.0,
            quiet * 4.0 + shake * 8.0,
            quiet * 0.1 + shake * 0.05,
            quiet * 0.3 + shake * 0.4,
            quiet * 0.1 + shake * 0.06,
        ])));

        let warming = 1.4 * (1.0 - (-(i as f64) / 60.0).exp());
        temperatures.push(34.1 + warming + warmth + noise.bell() * 0.03);
        if temperatures.len() == 5 {
            let body = temperatures.drain(..).flat_map(|c| ((c * 100.0) as i16).to_le_bytes());
            log.push((ds(t), 0x75, body.collect()));
        }

        let breaths = if phase_at(t) == Phase::Rem { 15.2 } else { 14.1 } + noise.bell() * 0.3;
        let moved = (restless * 20.0) as u8;
        log.push((ds(t) + 1, 0x6a, vec![(rate(t) * 2.0) as u8, 0, 0, 0, (breaths * 8.0) as u8, 4, moved, 1, 0, 1]));

        // Optical ratio, four readings at a time.
        let mut body = vec![0];
        for _ in 0..4 {
            let ratio = 0.53 + noise.bell() * 0.02;
            body.extend(((ratio * 16_384.0) as u16).to_be_bytes());
            body.push(180);
        }
        for part in 0..3 {
            log.push((ds(t) + 2 + part, 0x8b, body.clone()));
        }
    }

    // RMSSD, six five-minute values to an event.
    for t in (start + 1_800_000..end).step_by(1_800_000) {
        let body = (0..6i64).flat_map(|i| {
            let at = t - (5 - i) * 300_000;
            [rate(at) as u8, (rmssd + noise.bell() * 6.0) as u8]
        });
        log.push((ds(t), 0x5d, body.collect()));
    }
}

fn day(
    log: &mut Vec<(i64, u8, Vec<u8>)>,
    noise: &mut Noise,
    start: i64,
    end: i64,
    ds: &impl Fn(i64) -> i64,
) {
    // A walk after about two hours and a run after about nine.
    let effort = |t: i64| match (t - start) / 60_000 {
        115..=150 => 3.4,
        540..=572 => 9.0,
        m if m % 55 < 4 => 2.2,
        _ => 1.2,
    };
    for t in (start + 13 * 60_000..end).step_by(13 * 60_000) {
        let mut body = vec![1];
        body.extend((0..13i64).map(|i| {
            let met: f64 = effort(t - (12 - i) * 60_000) + noise.next() * 0.2;
            (met * 10.0) as u8
        }));
        log.push((ds(t), 0x50, body));
    }
    // Daytime heart rate: a short burst every five minutes.
    for t in (start + 300_000..end).step_by(300_000) {
        let bpm = 58.0 + 8.5 * (effort(t) - 1.0) + noise.bell() * 3.0;
        let body = (0..7).flat_map(|_| {
            let ibi = (60_000.0 / bpm + noise.bell() * 12.0) as u16;
            // Quality 1 in bits 3 and 4.
            [(ibi >> 3) as u8, (ibi & 7) as u8 | 0x08]
        });
        log.push((ds(t), 0x80, body.collect()));
    }
}

/// Inverse of open_oura's `ibi_and_amplitude_event` decoder.
fn pack_beats(ibis: [u16; 6]) -> Vec<u8> {
    const AMPLITUDE: u8 = 80;
    let mut b = vec![0u8; 14];
    for (i, ibi) in ibis.iter().enumerate() {
        b[i] = (ibi >> 3) as u8;
        b[6 + i] = AMPLITUDE << 1 | (ibi & 1) as u8;
        let middle = (ibi >> 1 & 3) as u8;
        b[12 + i / 4] |= middle << (6 - 2 * (i % 4));
    }
    b[13] |= 2;
    b
}

/// Inverse of open_oura's `sleep_acm_period` decoder.
fn pack_motion(v: [f64; 6]) -> Vec<u8> {
    let mut b = Vec::with_capacity(12);
    for x in &v[..3] {
        b.extend([(x.fract() * 255.0) as u8, x.trunc() as u8]);
    }
    for x in &v[3..] {
        let fraction = (x.fract() * 4095.0) as u16;
        b.extend([fraction as u8, (fraction >> 8) as u8 | (x.trunc() as u8) << 4]);
    }
    b
}

#[cfg(test)]
mod tests {
    use super::*;
    use oura_protocol::events::decode_event_body;

    #[test]
    fn packs_what_the_decoder_reads() {
        let ibis = [901, 1002, 1103, 1204, 998, 1397];
        let beats = decode_event_body(0x60, &pack_beats(ibis)).unwrap();
        assert_eq!(beats["ibi_ms"], serde_json::json!(ibis));

        let motion = decode_event_body(0x72, &pack_motion([1.5, 20.25, 0.5, 0.25, 1.75, 0.1])).unwrap();
        for (i, expected) in [1.5, 20.25, 0.5, 0.25, 1.75, 0.1].into_iter().enumerate() {
            assert!((motion["acm_mad"][i].as_f64().unwrap() - expected).abs() < 0.005);
        }
    }
}

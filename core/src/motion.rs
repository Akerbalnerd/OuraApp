//! Recognises taps, shakes and stirring in the ring's live motion stream.
//!
//! The thresholds are first guesses: they work on made-up motion and have to be tuned with a
//! real ring. The ring reports raw counts whose scale depends on the model, so everything is
//! measured against gravity, which the stream itself contains.

use oura_link::client::AcmSample;

/// Readings per second (observed on a Ring 5, see open_oura's `docs/ring-5-observations.md`).
pub const RATE: u32 = 50;

/// A pause this long ends a movement.
const PAUSE: u32 = RATE * 12 / 100;
/// A tap is over within this.
const LONGEST_TAP: u32 = RATE * 8 / 100;
/// Taps of one gesture start this far apart at most.
const TAP_SPACING: u32 = RATE * 6 / 10;
/// Stillness before the first tap and after the last one, which sets taps apart from other use
/// of the hand.
const STILL_BEFORE: u32 = RATE * 4 / 10;
const STILL_AFTER: u32 = RATE * 4 / 10;
const SHAKE: u32 = RATE * 8 / 10;

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum Gesture {
    DoubleTap,
    TripleTap,
    Shake,
}

/// How little force counts as a tap.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum Sensitivity {
    Low,
    Medium,
    High,
}

impl Sensitivity {
    /// Deviation from gravity, in g.
    fn threshold(self) -> f64 {
        match self {
            Sensitivity::Low => 1.2,
            Sensitivity::Medium => 0.8,
            Sensitivity::High => 0.5,
        }
    }
}

#[derive(Clone, Copy)]
struct Burst {
    start: u32,
    last: u32,
    shaken: bool,
}

pub(crate) struct Detector {
    threshold: f64,
    /// Length of gravity in raw counts.
    gravity: Option<f64>,
    n: u32,
    burst: Option<Burst>,
    /// When the last burst ended.
    still_since: u32,
    taps: Vec<u32>,
    previous: Option<AcmSample>,
    change: f64,
}

/// What one more reading revealed.
#[derive(Debug, Default, PartialEq)]
pub(crate) struct Step {
    pub gesture: Option<Gesture>,
    /// Once a second: the average change from one reading to the next, in g.
    pub movement: Option<f64>,
}

impl Detector {
    pub fn new(sensitivity: Sensitivity) -> Self {
        Self {
            threshold: sensitivity.threshold(),
            gravity: None,
            n: 0,
            burst: None,
            still_since: 0,
            taps: vec![],
            previous: None,
            change: 0.0,
        }
    }

    pub fn add(&mut self, sample: AcmSample) -> Step {
        self.n += 1;
        let length = sample.magnitude();
        let gravity = self.gravity.get_or_insert(length.max(1.0));
        *gravity = (*gravity + (length - *gravity) * 0.01).max(1.0);
        let gravity = *gravity;
        let force = (length - gravity).abs() / gravity;

        if let Some(p) = self.previous.replace(sample) {
            let d = |a: i16, b: i16| (f64::from(a) - f64::from(b)).powi(2);
            self.change += (d(sample.x, p.x) + d(sample.y, p.y) + d(sample.z, p.z)).sqrt() / gravity;
        }
        let movement = self.n.is_multiple_of(RATE)
            .then(|| std::mem::take(&mut self.change) / f64::from(RATE));
        Step { gesture: self.gesture(force >= self.threshold), movement }
    }

    fn gesture(&mut self, hit: bool) -> Option<Gesture> {
        let n = self.n;
        if hit {
            let burst = self.burst.get_or_insert(Burst { start: n, last: n, shaken: false });
            burst.last = n;
            if !burst.shaken && n - burst.start >= SHAKE {
                burst.shaken = true;
                self.taps.clear();
                return Some(Gesture::Shake);
            }
            return None;
        }
        if let Some(burst) = self.burst {
            if n - burst.last >= PAUSE {
                self.burst = None;
                let tap = burst.last - burst.start < LONGEST_TAP;
                let follows = self.taps.last().is_some_and(|t| burst.start - t <= TAP_SPACING);
                let fresh = self.taps.is_empty()
                    && burst.start.saturating_sub(self.still_since) >= STILL_BEFORE;
                if tap && (follows || fresh) {
                    self.taps.push(burst.start);
                } else {
                    self.taps.clear();
                }
                self.still_since = burst.last;
            }
            return None;
        }
        if n - self.still_since < STILL_AFTER {
            return None;
        }
        // One tap could be anything, and so could four.
        match std::mem::take(&mut self.taps).len() {
            2 => Some(Gesture::DoubleTap),
            3 => Some(Gesture::TripleTap),
            _ => None,
        }
    }
}

/// Decides when someone asleep is stirring, which people do in light sleep and hardly in deep
/// sleep. Not a measurement of sleep stages.
#[derive(uniffi::Object)]
pub struct StirDetector {
    recent: std::sync::Mutex<Vec<bool>>,
}

const STIR_WINDOW_S: usize = 60;
/// Average change per reading that counts as movement, in g.
const STIR_LEVEL: f64 = 0.03;
/// Seconds of movement within the window. A single twitch is not enough.
const STIR_SECONDS: usize = 3;

#[uniffi::export]
impl StirDetector {
    #[uniffi::constructor]
    #[allow(clippy::new_without_default)]
    pub fn new() -> Self {
        Self { recent: std::sync::Mutex::new(vec![]) }
    }

    /// Add one second's movement, as given to [`crate::MotionObserver`]. True when the wearer is
    /// stirring.
    pub fn add(&self, movement: f64) -> bool {
        let mut recent = self.recent.lock().unwrap_or_else(|e| e.into_inner());
        recent.push(movement >= STIR_LEVEL);
        let extra = recent.len().saturating_sub(STIR_WINDOW_S);
        recent.drain(..extra);
        recent.iter().filter(|m| **m).count() >= STIR_SECONDS
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const G: f64 = 8192.0;

    /// A still hand, with forces (in g) at the given readings.
    fn run(length: u32, force: impl Fn(u32) -> f64) -> Vec<Gesture> {
        let mut detector = Detector::new(Sensitivity::Medium);
        (0..length)
            .filter_map(|i| {
                let z = G * (1.0 + force(i)) + f64::from(i % 3) * 20.0;
                detector.add(AcmSample { x: 0, y: 0, z: z as i16 }).gesture
            })
            .collect()
    }

    fn taps(at: &'static [u32]) -> impl Fn(u32) -> f64 {
        move |i| if at.iter().any(|t| (*t..t + 2).contains(&i)) { 1.5 } else { 0.0 }
    }

    #[test]
    fn counts_taps() {
        assert_eq!(run(300, taps(&[100, 115])), [Gesture::DoubleTap]);
        assert_eq!(run(300, taps(&[100, 115, 130])), [Gesture::TripleTap]);
        assert_eq!(run(400, taps(&[100, 115, 250, 268])), [Gesture::DoubleTap; 2]);
    }

    #[test]
    fn ignores_what_is_not_a_gesture() {
        assert_eq!(run(300, |_| 0.0), []);
        assert_eq!(run(300, taps(&[100])), []);
        assert_eq!(run(400, taps(&[100, 200])), [], "too far apart");
        assert_eq!(run(400, taps(&[100, 115, 130, 145])), [], "a knock, or typing");
        // One longer push, then a tap.
        assert_eq!(run(300, |i| if (100..112).contains(&i) || i == 125 { 1.0 } else { 0.0 }), []);
    }

    #[test]
    fn a_shake_counts_once() {
        let shaking = |i: u32| {
            if (100..200).contains(&i) { 1.6 * (f64::from(i) * 0.8).sin() } else { 0.0 }
        };
        assert_eq!(run(400, shaking), [Gesture::Shake]);
    }

    #[test]
    fn stirring_takes_more_than_a_twitch() {
        let still = StirDetector::new();
        assert!(!(0..600).any(|s| still.add(if s == 300 { 0.2 } else { 0.004 })));
        let turning = StirDetector::new();
        assert_eq!((0..600).find(|s| turning.add(if *s >= 300 { 0.1 } else { 0.004 })), Some(302));
    }
}

//! Dates ring events.
//!
//! The ring stamps events with a counter of tenths of a second that restarts when the ring
//! reboots. The `time_sync` events it writes whenever a phone sets its clock tie that counter
//! to real time. Events that cannot be dated reliably get no date, and so never reach the
//! health data.

use serde_json::Value;

const TIME_SYNC: u8 = 0x42;
const RTC_BEACON: u8 = 0x85;
const RING_START: u8 = 0x41;

/// The counter must fall back by more than this (6 h) to count as a reboot; the ring does not
/// deliver events in strict order.
const REBOOT_SLACK_DS: i64 = 6 * 36_000;
/// Clock points that disagree by more than this mean the counter stopped in between.
const AGREEMENT_S: f64 = 30.0 * 60.0;
/// An event cannot have happened later than it was downloaded, give or take a wrong phone clock.
const FUTURE_SLACK_S: f64 = 6.0 * 3600.0;

#[derive(Clone, Debug)]
pub struct Event {
    pub id: i64,
    pub ds: i64,
    pub tag: u8,
    pub json: String,
    pub value: Value,
    pub captured_unix: i64,
}

/// The events between two reboots of the ring, in download order.
#[derive(Default, Debug)]
pub struct Boot {
    pub events: Vec<Event>,
    max_ds: i64,
    /// `(ds, unix)`, sorted by `ds`.
    points: Vec<(i64, i64)>,
    starts: Vec<i64>,
}

/// Split one ring's events, given in download order, at its reboots.
pub fn split_boots(events: Vec<Event>) -> Vec<Boot> {
    let mut boots: Vec<Boot> = Vec::new();
    for event in events {
        let rebooted = boots.last().is_none_or(|b| event.ds < b.max_ds - REBOOT_SLACK_DS);
        if rebooted {
            boots.push(Boot { max_ds: event.ds, ..Boot::default() });
        }
        let boot = boots.last_mut().expect("just pushed");
        boot.max_ds = boot.max_ds.max(event.ds);
        match event.tag {
            TIME_SYNC | RTC_BEACON => {
                if let Some(unix) = event.value["unix_time"].as_i64() {
                    boot.points.push((event.ds, unix));
                }
            }
            RING_START => boot.starts.push(event.ds),
            _ => {}
        }
        boot.events.push(event);
    }
    for boot in &mut boots {
        boot.points.sort_unstable();
    }
    boots
}

impl Boot {
    /// Unix milliseconds of ring time `ds`, for data downloaded at `captured_unix`.
    pub fn unix_ms(&self, ds: i64, captured_unix: i64) -> Option<i64> {
        let at = |(point_ds, unix): (i64, i64)| unix as f64 + (ds - point_ds) as f64 / 10.0;
        let next = self.points.partition_point(|p| p.0 <= ds);
        let before = next.checked_sub(1).map(|i| self.points[i]);
        let after = self.points.get(next).copied();
        let seconds = match (before, after) {
            (Some(b), Some(a)) if (at(b) - at(a)).abs() > AGREEMENT_S => {
                // The counter lost time between the two points. Only a recorded restart says
                // on which side of the gap this event lies.
                let mut starts = self.starts.iter().copied().filter(|s| b.0 < *s && *s <= a.0);
                let first = starts.next()?;
                let (first, last) = starts.fold((first, first), |(f, l), s| (f.min(s), l.max(s)));
                if ds < first {
                    at(b)
                } else if ds >= last {
                    at(a)
                } else {
                    return None;
                }
            }
            (Some(b), _) => at(b),
            (None, Some(a)) => at(a),
            (None, None) => return None,
        };
        (seconds <= captured_unix as f64 + FUTURE_SLACK_S).then_some((seconds * 1000.0) as i64)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const CAPTURED: i64 = 2_000_000_000;

    fn event(ds: i64, tag: u8, value: Value) -> Event {
        Event { id: 0, ds, tag, json: value.to_string(), value, captured_unix: CAPTURED }
    }

    fn sync(ds: i64, unix: i64) -> Event {
        event(ds, TIME_SYNC, json!({ "unix_time": unix }))
    }

    #[test]
    fn dates_events_on_both_sides_of_a_sync() {
        let boots = split_boots(vec![event(500, 0x47, json!({})), sync(1000, 1_700_000_000)]);
        assert_eq!(boots.len(), 1);
        assert_eq!(boots[0].unix_ms(500, CAPTURED), Some(1_699_999_950_000));
        assert_eq!(boots[0].unix_ms(1015, CAPTURED), Some(1_700_000_001_500));
    }

    #[test]
    fn a_reboot_starts_a_new_clock() {
        let boots = split_boots(vec![
            sync(5_000_000, 1_700_000_000),
            sync(20, 1_700_500_000),
            event(120, 0x47, json!({})),
        ]);
        assert_eq!(boots.len(), 2);
        assert_eq!(boots[1].unix_ms(120, CAPTURED), Some(1_700_500_010_000));
    }

    #[test]
    fn undatable_events_have_no_date() {
        let boots = split_boots(vec![event(500, 0x47, json!({}))]);
        assert_eq!(boots[0].unix_ms(500, CAPTURED), None);
        // Dated in the future of its own download.
        let boots = split_boots(vec![sync(0, 1_700_000_000)]);
        assert_eq!(boots[0].unix_ms(1_000_000, 1_700_000_000), None);
    }

    #[test]
    fn a_stopped_counter_needs_a_restart_record() {
        // One hour of counter, one day of real time.
        let points = [sync(0, 1_700_000_000), sync(36_000, 1_700_086_400)];
        let boots = split_boots(points.to_vec());
        assert_eq!(boots[0].unix_ms(10_000, CAPTURED), None);

        let mut with_restart = points.to_vec();
        with_restart.insert(1, event(20_000, RING_START, json!({})));
        let boots = split_boots(with_restart);
        assert_eq!(boots[0].unix_ms(10_000, CAPTURED), Some(1_700_001_000_000));
        assert_eq!(boots[0].unix_ms(30_000, CAPTURED), Some(1_700_085_800_000));
    }
}

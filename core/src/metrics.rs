//! Turns dated ring events into heart rate, HRV, breathing, oxygen, energy and nights.
//!
//! Where open_oura has the algorithm, it is used. What is defined here is how readings are
//! grouped into samples, and those rules are written down next to each function.

use std::collections::BTreeMap;

use oura_analysis::ported::ibi_correction::correct_ibis;
use oura_analysis::ported::metabolic::bmr_schofield;
use oura_analysis::ported::sleepstaging::events::{collect, profile_scalars, StagerInputs};
use oura_analysis::ported::sleepstaging::pipeline::{stage_night_default, Inputs};
use oura_analysis::ported::spo2::spo2_simple;
use oura_analysis::ported::temperature::nightly_temperature;
use serde_json::Value;

use crate::clock::Boot;
use crate::health::{Profile, SampleKind, Segment, Sex, SleepStage};

const MINUTE_MS: i64 = 60_000;
const FIVE_MIN_MS: i64 = 5 * MINUTE_MS;
const ENERGY_BUCKET_MS: i64 = 15 * MINUTE_MS;
const EPOCH_MS: i64 = 30_000;

mod tag {
    pub const ACTIVITY: u8 = 0x50;
    pub const HRV: u8 = 0x5d;
    pub const IBI: u8 = 0x60;
    pub const SLEEP_PERIOD: u8 = 0x6a;
    pub const SPO2: u8 = 0x6f;
    pub const SLEEP_TEMP: u8 = 0x75;
    pub const BEDTIME: u8 = 0x76;
    pub const GREEN_IBI: u8 = 0x80;
    pub const SPO2_RATIO: u8 = 0x8b;
}

/// `(kind, start, end, value)` in Unix milliseconds.
pub type Reading = (SampleKind, i64, i64, f64);

/// A bedtime window with everything measured inside it.
#[derive(Clone, Debug)]
pub struct NightData {
    pub start_ds: i64,
    pub start_ms: i64,
    pub end_ms: i64,
    /// Empty when the ring did not record enough to tell the stages apart.
    pub segments: Vec<Segment>,
    pub temperature_c: Option<f64>,
}

/// A heartbeat: when it ended, and the interval before it.
#[derive(Clone, Copy)]
struct Beat {
    at_ms: i64,
    ibi_ms: f64,
}

fn numbers(value: &Value, key: &str) -> Vec<f64> {
    value[key].as_array().map_or(vec![], |a| a.iter().filter_map(Value::as_f64).collect())
}

fn median(values: &mut [f64]) -> f64 {
    values.sort_by(f64::total_cmp);
    let mid = values.len() / 2;
    if values.len() % 2 == 1 {
        values[mid]
    } else {
        (values[mid - 1] + values[mid]) / 2.0
    }
}

/// The dated payloads of one event type.
fn dated(boot: &Boot, tag: u8) -> impl Iterator<Item = (i64, &Value)> {
    boot.events
        .iter()
        .filter(move |e| e.tag == tag)
        .filter_map(|e| Some((boot.unix_ms(e.ds, e.captured_unix)?, &e.value)))
}

fn buckets(points: impl Iterator<Item = (i64, f64)>, width: i64) -> BTreeMap<i64, Vec<f64>> {
    let mut out: BTreeMap<i64, Vec<f64>> = BTreeMap::new();
    for (t, v) in points {
        out.entry(t.div_euclid(width) * width).or_default().push(v);
    }
    out
}

/// Median of each bucket that has at least `min` points.
fn medians(
    kind: SampleKind,
    points: impl Iterator<Item = (i64, f64)>,
    width: i64,
    min: usize,
) -> Vec<Reading> {
    buckets(points, width)
        .into_iter()
        .filter(|(_, v)| v.len() >= min)
        .map(|(t, mut v)| (kind, t, t + width, median(&mut v)))
        .collect()
}

/// Beats of the overnight stream, cleaned by open_oura's port of Oura's interval correction.
/// The raw stream has many false short intervals.
fn overnight_beats(boot: &Boot) -> Vec<Beat> {
    let mut raw = Vec::new();
    for (t, v) in dated(boot, tag::IBI) {
        let ibis = numbers(v, "ibi_ms");
        let amplitudes = numbers(v, "amplitude");
        // The event is stamped at the end of its last beat.
        let mut start = t - ibis.iter().sum::<f64>() as i64;
        for (ibi, amplitude) in ibis.iter().zip(amplitudes) {
            raw.push((start.max(0) as u64, *ibi as u16, amplitude.min(65_535.0) as u16));
            start += *ibi as i64;
        }
    }
    correct_ibis(&raw)
        .into_iter()
        .filter(|b| b.validity == 1 && (300..=2000).contains(&b.ibi))
        .map(|b| Beat { at_ms: b.ts as i64 + i64::from(b.ibi), ibi_ms: f64::from(b.ibi) })
        .collect()
}

/// Beats of the daytime stream that the ring itself marked as good.
fn daytime_beats(boot: &Boot) -> Vec<Beat> {
    let mut out = Vec::new();
    for (t, v) in dated(boot, tag::GREEN_IBI) {
        let ibis = numbers(v, "ibi_ms");
        let quality = numbers(v, "quality");
        let mut at = t - ibis.iter().sum::<f64>() as i64;
        for (ibi, q) in ibis.iter().zip(quality) {
            at += *ibi as i64;
            if q == 1.0 && (300.0..=2000.0).contains(ibi) {
                out.push(Beat { at_ms: at, ibi_ms: *ibi });
            }
        }
    }
    out
}

/// One heart rate per minute: the median over that minute's beats. Where both streams cover a
/// minute, the one with a quality flag wins.
fn heart_rate(overnight: &[Beat], daytime: &[Beat]) -> Vec<Reading> {
    let per_minute = |beats: &[Beat], min| {
        let points = beats.iter().map(|b| (b.at_ms, 60_000.0 / b.ibi_ms));
        medians(SampleKind::HeartRate, points, MINUTE_MS, min)
    };
    let mut minutes: BTreeMap<i64, Reading> = BTreeMap::new();
    for r in per_minute(overnight, 10).into_iter().chain(per_minute(daytime, 3)) {
        minutes.insert(r.1, r);
    }
    minutes.into_values().collect()
}

/// SDNN over each five minutes, which is what Apple Health's HRV type means. Needs beats for at
/// least four of the five minutes. A beat more than 20 % off the median is treated as false.
fn sdnn(beats: &[Beat]) -> Vec<Reading> {
    buckets(beats.iter().map(|b| (b.at_ms, b.ibi_ms)), FIVE_MIN_MS)
        .into_iter()
        .filter_map(|(t, ibis)| {
            let mid = median(&mut ibis.clone());
            let good: Vec<f64> =
                ibis.into_iter().filter(|i| (i - mid).abs() <= 0.2 * mid).collect();
            if good.iter().sum::<f64>() < 0.8 * FIVE_MIN_MS as f64 {
                return None;
            }
            let mean = good.iter().sum::<f64>() / good.len() as f64;
            let variance =
                good.iter().map(|i| (i - mean).powi(2)).sum::<f64>() / (good.len() - 1) as f64;
            Some((SampleKind::HrvSdnn, t, t + FIVE_MIN_MS, variance.sqrt()))
        })
        .collect()
}

/// RMSSD as the ring computes it, one value per five minutes. The event is stamped at its last
/// value.
fn rmssd(boot: &Boot) -> Vec<Reading> {
    let mut out = Vec::new();
    for (t, v) in dated(boot, tag::HRV) {
        let values = numbers(v, "rmssd_ms");
        for (i, value) in values.iter().rev().enumerate() {
            let end = t - i as i64 * FIVE_MIN_MS;
            if *value > 0.0 && *value < 255.0 {
                out.push((SampleKind::HrvRmssd, end - FIVE_MIN_MS, end, *value));
            }
        }
    }
    out
}

fn respiratory_rate(boot: &Boot) -> Vec<Reading> {
    let points = dated(boot, tag::SLEEP_PERIOD)
        .filter_map(|(t, v)| Some((t, v["breath"].as_f64()?)))
        .filter(|(_, breaths)| (4.0..=40.0).contains(breaths));
    medians(SampleKind::RespiratoryRate, points, FIVE_MIN_MS, 3)
}

/// Oura's conversion from optical ratio to oxygen saturation, by hardware (see open_oura's
/// `docs/spo2-calibration.md`). `COR` hardware is the Ring 5, whose calibration Oura's app lists
/// under the name "cooper". There is no known calibration for the Ring 3.
fn spo2_calibration(hardware_id: &str) -> Option<[f64; 3]> {
    match hardware_id.split('_').next()? {
        "KTH" | "ORE" | "JAD" => Some([105.2, -5.1, -13.4]),
        "COR" => Some([106.3, -6.9, -12.1]),
        _ => None,
    }
}

/// Median oxygen saturation per five minutes, from at least a minute of readings. Percentages
/// computed by the ring win over ones converted here.
fn oxygen_saturation(boot: &Boot, hardware_id: &str) -> Vec<Reading> {
    let kind = SampleKind::OxygenSaturation;
    let mut out: BTreeMap<i64, Reading> = BTreeMap::new();
    if let Some([a, b, c]) = spo2_calibration(hardware_id) {
        let points = dated(boot, tag::SPO2_RATIO).flat_map(|(t, v)| {
            let ratios = numbers(v, "r").into_iter().filter(|r| *r > 0.0);
            ratios
                .map(move |r| (t, spo2_simple(r, a, b, c).clamp(85.0, 100.0)))
                .collect::<Vec<_>>()
        });
        out.extend(medians(kind, points, FIVE_MIN_MS, 60).into_iter().map(|r| (r.1, r)));
    }
    let points = dated(boot, tag::SPO2).flat_map(|(t, v)| {
        let values = numbers(v, "spo2_percent");
        let n = values.len() as i64;
        let at = (0..n).map(move |i| t - (n - 1 - i) * 1000);
        at.zip(values).filter(|(_, p)| (70.0..=100.0).contains(p)).collect::<Vec<_>>()
    });
    out.extend(medians(kind, points, FIVE_MIN_MS, 60).into_iter().map(|r| (r.1, r)));
    out.into_values().collect()
}

/// Active energy per quarter hour, from the ring's activity level for each minute (in MET, where
/// 1 is lying still). Levels up to 1.5 MET count as sitting and add nothing.
///
/// Energy = (level − 1) × resting metabolism (Schofield) for that minute.
fn active_energy(boot: &Boot, profile: &Profile) -> Vec<Reading> {
    let (Some(age), Some(weight)) = (profile.age_years, profile.weight_kg) else { return vec![] };
    let sex = match profile.sex {
        Sex::Male => 0,
        Sex::Female => 1,
        Sex::Unspecified => 2,
    };
    let kcal_per_minute = bmr_schofield(age, sex, weight) / 1440.0;
    // Keyed by minute, because consecutive events can overlap.
    let mut minutes: BTreeMap<i64, f64> = BTreeMap::new();
    for (t, v) in dated(boot, tag::ACTIVITY) {
        for (i, met) in numbers(v, "met").iter().rev().enumerate() {
            minutes.insert(t.div_euclid(MINUTE_MS) - i as i64, *met);
        }
    }
    let points = minutes
        .into_iter()
        .filter(|(_, met)| *met > 1.5)
        .map(|(minute, met)| (minute * MINUTE_MS, (met - 1.0) * kcal_per_minute));
    buckets(points, ENERGY_BUCKET_MS)
        .into_iter()
        .map(|(t, v)| (SampleKind::ActiveEnergy, t, t + ENERGY_BUCKET_MS, v.iter().sum()))
        .collect()
}

/// Everything except nights.
pub fn readings(boot: &Boot, hardware_id: &str, profile: &Profile) -> Vec<Reading> {
    let overnight = overnight_beats(boot);
    let mut out = heart_rate(&overnight, &daytime_beats(boot));
    out.extend(sdnn(&overnight));
    out.extend(rmssd(boot));
    out.extend(respiratory_rate(boot));
    out.extend(oxygen_saturation(boot, hardware_id));
    out.extend(active_energy(boot, profile));
    out
}

/// The nights the ring detected. It can report the same night several times while refining it;
/// of windows that overlap, the last reported one counts.
pub fn nights(boot: &Boot, profile: &Profile) -> Vec<NightData> {
    let mut windows: Vec<(i64, i64, i64)> = Vec::new();
    for e in boot.events.iter().filter(|e| e.tag == tag::BEDTIME) {
        let (Some(start), Some(end)) =
            (e.value["bedtime_start_ds"].as_i64(), e.value["bedtime_end_ds"].as_i64())
        else {
            continue;
        };
        // Shorter than 15 minutes or longer than a day is not a sleep.
        if !(9_000..=864_000).contains(&(end - start)) {
            continue;
        }
        windows.retain(|w| w.1 <= start || end <= w.0);
        windows.push((start, end, e.captured_unix));
    }
    windows
        .into_iter()
        .filter_map(|(start, end, captured)| night(boot, profile, start, end, captured))
        .collect()
}

fn night(
    boot: &Boot,
    profile: &Profile,
    start_ds: i64,
    end_ds: i64,
    captured: i64,
) -> Option<NightData> {
    let mut start_ms = boot.unix_ms(start_ds, captured)?;
    let mut end_ms = boot.unix_ms(end_ds, captured)?;
    let mut segments = Vec::new();
    if let Ok(inputs) = stager_inputs(boot, profile, start_ds, end_ds, captured) {
        // The stager may date the window through a slightly different clock point.
        (start_ms, end_ms) = (inputs.start_ms, inputs.end_ms);
        segments = stage(&inputs);
    }
    let temperatures: Vec<u16> = boot
        .events
        .iter()
        .filter(|e| e.tag == tag::SLEEP_TEMP && (start_ds..=end_ds).contains(&e.ds))
        .flat_map(|e| numbers(&e.value, "temps_c"))
        .map(|c| (c * 100.0).round().clamp(0.0, 65_535.0) as u16)
        .collect();
    Some(NightData {
        start_ds,
        start_ms,
        end_ms,
        segments,
        temperature_c: nightly_temperature(&temperatures).map(|c| f64::from(c) / 100.0),
    })
}

fn stager_inputs(
    boot: &Boot,
    profile: &Profile,
    start_ds: i64,
    end_ds: i64,
    captured: i64,
) -> Result<StagerInputs, String> {
    let near = (start_ds - 7_000)..=(end_ds + 7_000);
    let events: Vec<(i64, u8, String, i64)> = boot
        .events
        .iter()
        .filter(|e| e.tag == 0x42 || e.tag == tag::BEDTIME || near.contains(&e.ds))
        .map(|e| (e.ds, e.tag, e.json.clone(), e.captured_unix))
        .collect();
    let sex = match profile.sex {
        Sex::Male => 'M',
        Sex::Female => 'F',
        Sex::Unspecified => 'X',
    };
    let scalars = profile_scalars(
        profile.age_years.unwrap_or(40.0),
        profile.height_m.unwrap_or(0.0),
        profile.weight_kg.unwrap_or(0.0),
        sex,
    );
    let fallback =
        |ds: i64, cu: i64| boot.unix_ms(ds, cu).map_or(0.0, |ms| ms as f64 / 1000.0);
    collect(&events, &fallback, start_ds, end_ds, captured, scalars)
}

/// Run open_oura's sleep stager and join equal neighbouring epochs.
fn stage(i: &StagerInputs) -> Vec<Segment> {
    let (acm_timestamps, acm_values): (Vec<_>, Vec<_>) = i.acm.iter().copied().unzip();
    let (temp_timestamps, temp_values): (Vec<_>, Vec<_>) = i.temp.iter().copied().unzip();
    let (ibi_timestamps, ibi_values): (Vec<_>, Vec<_>) =
        i.beats.iter().map(|b| (b.0, [b.1, b.2, b.3])).unzip();
    let inputs = Inputs {
        acm_values: &acm_values,
        acm_timestamps: &acm_timestamps,
        ibi_values: &ibi_values,
        ibi_timestamps: &ibi_timestamps,
        temp_values: &temp_values,
        temp_timestamps: &temp_timestamps,
        scalars: i.scalars,
        bedtime: [i.start_ms, i.end_ms],
    };
    let Ok(out) = stage_night_default(&inputs, true, true) else { return vec![] };
    let mut segments: Vec<Segment> = Vec::new();
    for (row, &t) in out.timestamps_ms.iter().enumerate() {
        let stage = match out.stages.at(row, 0) as i32 {
            1 => SleepStage::Deep,
            2 => SleepStage::Light,
            3 => SleepStage::Rem,
            4 => SleepStage::Awake,
            // No label: the stager could not tell, or found this was not sleep.
            _ => continue,
        };
        let (start_ms, end_ms) = (t.max(i.start_ms), (t + EPOCH_MS).min(i.end_ms));
        if start_ms >= end_ms {
            continue;
        }
        match segments.last_mut() {
            Some(last) if last.stage == stage && last.end_ms == start_ms => last.end_ms = end_ms,
            _ => segments.push(Segment { stage, start_ms, end_ms }),
        }
    }
    segments
}

#[cfg(test)]
mod tests {
    use super::*;

    fn beats(ibi_ms: impl Iterator<Item = f64>) -> Vec<Beat> {
        let mut at = 0.0;
        ibi_ms
            .map(|ibi_ms| {
                at += ibi_ms;
                Beat { at_ms: at as i64, ibi_ms }
            })
            .collect()
    }

    #[test]
    fn sdnn_of_alternating_beats() {
        // 950 and 1050 ms in turn: mean 1000, deviation 50.
        let samples = sdnn(&beats((0..310).map(|i| if i % 2 == 0 { 950.0 } else { 1050.0 })));
        assert_eq!(samples.len(), 1, "the second five minutes are incomplete");
        assert!((samples[0].3 - 50.0).abs() < 0.2, "{}", samples[0].3);
    }

    #[test]
    fn sdnn_ignores_a_false_beat() {
        let steady = |i: usize| if i == 100 { 400.0 } else { 1000.0 };
        let samples = sdnn(&beats((0..299).map(steady)));
        assert_eq!(samples[0].3, 0.0);
    }

    #[test]
    fn flagged_beats_win_a_minute_both_streams_cover() {
        let slow = beats((0..30).map(|_| 1500.0));
        let fast = beats((0..30).map(|_| 1000.0));
        let samples = heart_rate(&slow, &fast);
        assert_eq!(samples.iter().map(|s| s.3).collect::<Vec<_>>(), [60.0]);
    }

    #[test]
    fn no_oxygen_estimate_without_a_calibration() {
        assert!(spo2_calibration("BLB_03").is_none());
        assert!(spo2_calibration("COR_05").is_some());
    }
}

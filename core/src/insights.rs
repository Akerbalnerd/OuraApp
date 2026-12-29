//! Small statistics for the parts of the app that compare nights and guide breathing.

/// The outcome of comparing nights after something (say, coffee) with nights without it.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct Comparison {
    pub mean_with: f64,
    pub mean_without: f64,
    pub count_with: u32,
    pub count_without: u32,
    /// The real difference lies in `low..high` with 95 % confidence.
    pub low: f64,
    pub high: f64,
}

/// Fewer nights than this on either side say nothing.
const FEWEST_NIGHTS: usize = 3;

/// Welch's comparison of two averages. `None` with fewer than three values on either side.
#[uniffi::export]
pub fn compare_nights(with: Vec<f64>, without: Vec<f64>) -> Option<Comparison> {
    if with.len() < FEWEST_NIGHTS || without.len() < FEWEST_NIGHTS {
        return None;
    }
    let (mean_a, error_a) = mean_and_squared_error(&with);
    let (mean_b, error_b) = mean_and_squared_error(&without);
    let error = error_a + error_b;
    let margin = if error > 0.0 {
        let freedom = error.powi(2)
            / (error_a.powi(2) / (with.len() - 1) as f64
                + error_b.powi(2) / (without.len() - 1) as f64);
        t_value(freedom) * error.sqrt()
    } else {
        0.0
    };
    let difference = mean_a - mean_b;
    Some(Comparison {
        mean_with: mean_a,
        mean_without: mean_b,
        count_with: with.len() as u32,
        count_without: without.len() as u32,
        low: difference - margin,
        high: difference + margin,
    })
}

/// How far the last value is from the average of up to 14 before it. Needs at least three of
/// those.
#[uniffi::export]
pub fn difference_from_usual(values: Vec<f64>) -> Option<f64> {
    let (last, earlier) = values.split_last()?;
    let earlier = &earlier[earlier.len().saturating_sub(14)..];
    (earlier.len() >= 3).then(|| last - earlier.iter().sum::<f64>() / earlier.len() as f64)
}

fn mean_and_squared_error(values: &[f64]) -> (f64, f64) {
    let n = values.len() as f64;
    let mean = values.iter().sum::<f64>() / n;
    let variance = values.iter().map(|v| (v - mean).powi(2)).sum::<f64>() / (n - 1.0);
    (mean, variance / n)
}

/// Two-sided 95 % value of Student's t. Between table rows the wider one is taken.
fn t_value(freedom: f64) -> f64 {
    const TABLE: [(f64, f64); 18] = [
        (1.0, 12.706), (2.0, 4.303), (3.0, 3.182), (4.0, 2.776), (5.0, 2.571), (6.0, 2.447),
        (7.0, 2.365), (8.0, 2.306), (9.0, 2.262), (10.0, 2.228), (12.0, 2.179), (15.0, 2.131),
        (20.0, 2.086), (30.0, 2.042), (40.0, 2.021), (60.0, 2.0), (120.0, 1.98), (1000.0, 1.962),
    ];
    // The tiny allowance keeps rounding from pushing a whole number into the row below.
    TABLE.iter().rev().find(|(f, _)| freedom + 1e-9 >= *f).map_or(TABLE[0].1, |(_, t)| *t)
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct Heartbeat {
    pub at_ms: i64,
    /// Time since the beat before.
    pub interval_ms: f64,
}

/// How far the heart rate swings up and down in step with breaths of `breath_ms`, in beats per
/// minute from low to high. `None` until there are 20 beats over at least three breaths.
///
/// Fits one wave of that length, so it does not matter how late the heart follows the breath.
#[uniffi::export]
pub fn breathing_swing(beats: Vec<Heartbeat>, breath_ms: i64) -> Option<f64> {
    let first = beats.first()?.at_ms;
    if beats.len() < 20 || breath_ms <= 0 || beats.last()?.at_ms - first < 3 * breath_ms {
        return None;
    }
    // Least squares for: rate = a + b·sin + c·cos + d·time, so a slow drift does not count.
    let mut m = [[0.0f64; 5]; 4];
    let length = (beats.last()?.at_ms - first) as f64;
    for beat in &beats {
        if beat.interval_ms <= 0.0 {
            continue;
        }
        let t = (beat.at_ms - first) as f64;
        let angle = t / breath_ms as f64 * std::f64::consts::TAU;
        let x = [1.0, angle.sin(), angle.cos(), t / length - 0.5];
        for (i, row) in m.iter_mut().enumerate() {
            for (j, cell) in row[..4].iter_mut().enumerate() {
                *cell += x[i] * x[j];
            }
            row[4] += x[i] * 60_000.0 / beat.interval_ms;
        }
    }
    let [_, b, c, _] = solve(m)?;
    Some(2.0 * b.hypot(c))
}

fn solve(mut m: [[f64; 5]; 4]) -> Option<[f64; 4]> {
    for i in 0..4 {
        let pivot = (i..4).max_by(|a, b| m[*a][i].abs().total_cmp(&m[*b][i].abs()))?;
        m.swap(i, pivot);
        if m[i][i].abs() < 1e-9 {
            return None;
        }
        let top = m[i];
        for (_, row) in m.iter_mut().enumerate().filter(|(j, _)| *j != i) {
            let factor = row[i] / top[i];
            row.iter_mut().zip(top).for_each(|(cell, t)| *cell -= factor * t);
        }
    }
    Some([0, 1, 2, 3].map(|i| m[i][4] / m[i][i]))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compares_like_a_textbook() {
        // Difference 4, standard error 0.8165, 10 degrees of freedom, t = 2.228.
        let c = compare_nights(vec![5.0, 6.0, 7.0, 7.0, 8.0, 9.0], vec![1.0, 2.0, 3.0, 3.0, 4.0, 5.0])
            .unwrap();
        assert_eq!((c.mean_with, c.mean_without), (7.0, 3.0));
        assert!((c.low - 2.181).abs() < 0.001 && (c.high - 5.819).abs() < 0.001, "{c:?}");
        assert!(compare_nights(vec![1.0, 2.0], vec![1.0, 2.0, 3.0]).is_none());
    }

    #[test]
    fn noise_is_not_a_difference() {
        let c = compare_nights(vec![50.0, 56.0, 52.0], vec![51.0, 55.0, 49.0, 54.0]).unwrap();
        assert!(c.low < 0.0 && c.high > 0.0, "{c:?}");
    }

    #[test]
    fn usual_is_the_average_before() {
        assert_eq!(difference_from_usual(vec![50.0, 52.0, 54.0, 60.0]), Some(8.0));
        assert_eq!(difference_from_usual(vec![50.0, 52.0, 60.0]), None);
        let mut long = vec![100.0; 5];
        long.extend([50.0; 14]);
        long.push(51.0);
        assert_eq!(difference_from_usual(long), Some(1.0));
    }

    fn beats(rate: impl Fn(f64) -> f64) -> Vec<Heartbeat> {
        let mut at = 0.0;
        (0..60)
            .map(|_| {
                let interval_ms = 60_000.0 / rate(at / 1000.0);
                at += interval_ms;
                Heartbeat { at_ms: at as i64, interval_ms }
            })
            .collect()
    }

    #[test]
    fn finds_the_swing_whatever_its_phase() {
        for phase in [0.0, 1.0, 2.5] {
            let wave = beats(|t| 62.0 - t * 0.05 + 6.0 * (t / 10.0 * std::f64::consts::TAU + phase).sin());
            let swing = breathing_swing(wave, 10_000).unwrap();
            assert!((swing - 12.0).abs() < 1.0, "{swing}");
        }
        let steady = breathing_swing(beats(|_| 60.0), 10_000).unwrap();
        assert!(steady < 0.1, "{steady}");
        assert!(breathing_swing(beats(|_| 60.0)[..10].to_vec(), 10_000).is_none());
    }
}

//! Follows a walking or cycling route: which turn is next and how far it is.

use std::sync::{Arc, Mutex};

/// How far the route may be from the reported position before it counts as left, in metres.
const OFF_ROUTE_M: f64 = 35.0;
/// Reports in a row that have to agree on it. City streets reflect GPS signals.
const OFF_ROUTE_REPORTS: u32 = 3;
/// How much of the route ahead a new position is looked for in, so that a route that crosses
/// itself is not cut short.
const LOOK_AHEAD_M: f64 = 250.0;
const LOOK_BACK_M: f64 = 40.0;
const ARRIVED_M: f64 = 20.0;
/// A turn is done this far past it.
const PAST_TURN_M: f64 = 8.0;
/// The direction of a road is taken over this distance, as the first metres can point anywhere.
const DIRECTION_M: f64 = 15.0;

#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct GeoPoint {
    pub latitude: f64,
    pub longitude: f64,
}

/// A path, and what to do at the end of it. That is how MapKit hands out its steps.
#[derive(Clone, Debug, uniffi::Record)]
pub struct RouteStep {
    pub instruction: String,
    pub path: Vec<GeoPoint>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum Turn {
    Straight,
    SlightLeft,
    Left,
    SharpLeft,
    SlightRight,
    Right,
    SharpRight,
    Around,
    Arrive,
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct Guidance {
    pub instruction: String,
    pub turn: Turn,
    pub meters_to_turn: f64,
    pub meters_left: f64,
    pub off_route: bool,
    pub arrived: bool,
}

/// Metres east and north of the start of the route. Exact enough for a route on foot.
type Point = (f64, f64);

struct Maneuver {
    at: f64,
    turn: Turn,
    instruction: String,
}

#[derive(uniffi::Object)]
pub struct Navigator {
    origin: GeoPoint,
    points: Vec<Point>,
    /// Distance from the start to each point.
    along: Vec<f64>,
    maneuvers: Vec<Maneuver>,
    progress: Mutex<Progress>,
}

#[derive(Default)]
struct Progress {
    at: f64,
    strays: u32,
}

/// Gives a navigator for the route, or nothing when the steps hold no path. `arrival` is used when
/// the last step has no instruction.
#[uniffi::export]
pub fn navigator(steps: Vec<RouteStep>, arrival: String) -> Option<Arc<Navigator>> {
    Navigator::new(steps, arrival).map(Arc::new)
}

#[uniffi::export]
impl Navigator {
    /// Take in a new position. `accuracy` is its likely error in metres.
    pub fn update(&self, position: GeoPoint, accuracy: f64) -> Guidance {
        let here = project(self.origin, position);
        let mut progress = self.progress.lock().unwrap_or_else(|e| e.into_inner());
        let allowed = OFF_ROUTE_M.max(accuracy * 1.5);
        let nearby = progress.at - LOOK_BACK_M..progress.at + LOOK_AHEAD_M;
        let found = self
            .nearest(here, nearby)
            .filter(|(_, away)| *away <= allowed)
            .or_else(|| self.nearest(here, 0.0..f64::INFINITY).filter(|(_, away)| *away <= allowed));
        match found {
            Some((at, _)) => *progress = Progress { at, strays: 0 },
            None => progress.strays += 1,
        }

        let at = progress.at;
        let next = self
            .maneuvers
            .iter()
            .find(|m| at < m.at + PAST_TURN_M)
            .unwrap_or(&self.maneuvers[self.maneuvers.len() - 1]);
        let meters_left = self.total() - at;
        Guidance {
            instruction: next.instruction.clone(),
            turn: next.turn,
            meters_to_turn: (next.at - at).max(0.0),
            meters_left,
            off_route: progress.strays >= OFF_ROUTE_REPORTS,
            arrived: found.is_some() && meters_left < ARRIVED_M,
        }
    }
}

impl Navigator {
    fn new(steps: Vec<RouteStep>, arrival: String) -> Option<Self> {
        let origin = *steps.iter().flat_map(|s| &s.path).next()?;
        let mut points: Vec<Point> = vec![];
        let mut along = vec![];
        let mut ends = vec![];
        for step in &steps {
            for p in &step.path {
                let point = project(origin, *p);
                match points.last() {
                    Some(last) if length(*last, point) < 0.5 => {}
                    Some(last) => {
                        along.push(along[along.len() - 1] + length(*last, point));
                        points.push(point);
                    }
                    None => {
                        along.push(0.0);
                        points.push(point);
                    }
                }
            }
            ends.push((along.last().copied().unwrap_or(0.0), step.instruction.trim()));
        }
        if points.len() < 2 {
            return None;
        }
        let mut navigator =
            Self { origin, points, along, maneuvers: vec![], progress: Mutex::default() };
        let total = navigator.total();
        // The last step says on which side of the street the destination is.
        let arrival = match ends.last() {
            Some((_, last)) if !last.is_empty() => last.to_string(),
            _ => arrival,
        };
        let mut maneuvers: Vec<Maneuver> = ends
            .into_iter()
            // The first step has no length. It only asks to go to where the route starts.
            .filter(|(at, instruction)| !instruction.is_empty() && *at >= 1.0 && *at < total - 1.0)
            .map(|(at, instruction)| Maneuver {
                at,
                turn: navigator.turn_at(at),
                instruction: instruction.into(),
            })
            .collect();
        maneuvers.push(Maneuver { at: total, turn: Turn::Arrive, instruction: arrival });
        navigator.maneuvers = maneuvers;
        Some(navigator)
    }

    fn total(&self) -> f64 {
        self.along[self.along.len() - 1]
    }

    /// The place on the route closest to `here`, as distance from the start, and how far away
    /// it is. Only looks at the given stretch.
    fn nearest(&self, here: Point, stretch: std::ops::Range<f64>) -> Option<(f64, f64)> {
        (1..self.points.len())
            .filter(|i| self.along[*i] >= stretch.start && self.along[i - 1] <= stretch.end)
            .map(|i| {
                let (a, b) = (self.points[i - 1], self.points[i]);
                let long = self.along[i] - self.along[i - 1];
                let part = ((here.0 - a.0) * (b.0 - a.0) + (here.1 - a.1) * (b.1 - a.1)) / (long * long);
                let part = part.clamp(0.0, 1.0);
                let place = (a.0 + (b.0 - a.0) * part, a.1 + (b.1 - a.1) * part);
                (self.along[i - 1] + long * part, length(here, place))
            })
            .min_by(|a, b| a.1.total_cmp(&b.1))
    }

    fn point_at(&self, at: f64) -> Point {
        let at = at.clamp(0.0, self.total());
        let i = self.along.partition_point(|a| *a < at).clamp(1, self.points.len() - 1);
        let (a, b) = (self.points[i - 1], self.points[i]);
        let part = (at - self.along[i - 1]) / (self.along[i] - self.along[i - 1]);
        (a.0 + (b.0 - a.0) * part, a.1 + (b.1 - a.1) * part)
    }

    /// Taken from the shape of the route, as the instructions come in the phone's language.
    fn turn_at(&self, at: f64) -> Turn {
        let corner = self.point_at(at);
        let before = bearing(self.point_at(at - DIRECTION_M), corner);
        let after = bearing(corner, self.point_at(at + DIRECTION_M));
        let angle = (after - before + 540.0).rem_euclid(360.0) - 180.0;
        match angle {
            a if a.abs() < 20.0 => Turn::Straight,
            a if a.abs() > 160.0 => Turn::Around,
            a if a <= -115.0 => Turn::SharpLeft,
            a if a <= -50.0 => Turn::Left,
            a if a < 0.0 => Turn::SlightLeft,
            a if a < 50.0 => Turn::SlightRight,
            a if a < 115.0 => Turn::Right,
            _ => Turn::SharpRight,
        }
    }
}

fn project(origin: GeoPoint, p: GeoPoint) -> Point {
    const METERS_PER_DEGREE: f64 = 111_195.0;
    // The short way round, also across the date line.
    let east = (p.longitude - origin.longitude + 540.0).rem_euclid(360.0) - 180.0;
    (
        east * METERS_PER_DEGREE * origin.latitude.to_radians().cos(),
        (p.latitude - origin.latitude) * METERS_PER_DEGREE,
    )
}

fn length(a: Point, b: Point) -> f64 {
    (a.0 - b.0).hypot(a.1 - b.1)
}

/// Degrees clockwise from north.
fn bearing(a: Point, b: Point) -> f64 {
    (b.0 - a.0).atan2(b.1 - a.1).to_degrees()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A place this many metres east and north of a corner in Istanbul.
    fn at(east: f64, north: f64) -> GeoPoint {
        let latitude: f64 = 41.0;
        GeoPoint {
            latitude: latitude + north / 111_195.0,
            longitude: 29.0 + east / 111_195.0 / latitude.to_radians().cos(),
        }
    }

    fn step(instruction: &str, path: &[(f64, f64)]) -> RouteStep {
        RouteStep { instruction: instruction.into(), path: path.iter().map(|p| at(p.0, p.1)).collect() }
    }

    /// 300 m north, 200 m east, 100 m back south.
    fn route() -> Navigator {
        Navigator::new(
            vec![
                step("Proceed to the route", &[(0.0, 0.0)]),
                step("Turn right", &[(0.0, 0.0), (0.0, 150.0), (0.0, 300.0)]),
                step("Turn right again", &[(0.0, 300.0), (200.0, 300.0)]),
                step("The destination is on your left", &[(200.0, 300.0), (200.0, 200.0)]),
            ],
            "You are there".into(),
        )
        .unwrap()
    }

    #[test]
    fn guides_from_turn_to_turn() {
        let route = route();
        let start = route.update(at(2.0, 1.0), 5.0);
        assert_eq!((start.instruction.as_str(), start.turn), ("Turn right", Turn::Right));
        assert!((start.meters_left - 599.0).abs() < 2.0, "{start:?}");

        let walking = route.update(at(-6.0, 100.0), 5.0);
        assert_eq!((walking.instruction.as_str(), walking.turn), ("Turn right", Turn::Right));
        assert!((walking.meters_to_turn - 200.0).abs() < 1.0);

        // Still the same turn while in the middle of it.
        assert_eq!(route.update(at(4.0, 300.0), 5.0).instruction, "Turn right");
        assert_eq!(route.update(at(30.0, 303.0), 5.0).instruction, "Turn right again");
        let last = route.update(at(200.0, 250.0), 5.0);
        assert_eq!((last.instruction.as_str(), last.turn, last.arrived), ("The destination is on your left", Turn::Arrive, false));
        assert!(route.update(at(203.0, 206.0), 5.0).arrived);
    }

    #[test]
    fn notices_leaving_the_route() {
        let route = route();
        route.update(at(0.0, 100.0), 5.0);
        assert!(!route.update(at(-80.0, 100.0), 5.0).off_route, "could be a bad reading");
        assert!(!route.update(at(-85.0, 100.0), 5.0).off_route);
        assert!(route.update(at(-90.0, 100.0), 5.0).off_route);
        assert!(!route.update(at(0.0, 110.0), 5.0).off_route);
        // An inexact position says less.
        assert!(!(0..5).any(|_| route.update(at(-80.0, 100.0), 65.0).off_route));
    }

    #[test]
    fn does_not_skip_a_loop() {
        // Out and back along the same street, 400 m each way.
        let route = Navigator::new(
            vec![step("Turn around", &[(0.0, 0.0), (0.0, 400.0)]), step("", &[(0.0, 400.0), (0.0, 0.0)])],
            "Home".into(),
        )
        .unwrap();
        let guidance = route.update(at(0.0, 50.0), 5.0);
        assert_eq!((guidance.instruction.as_str(), guidance.turn), ("Turn around", Turn::Around));
        assert!((guidance.meters_left - 750.0).abs() < 1.0);
    }

    /// The end of a walking route in Cupertino, as Apple Maps gave it.
    #[test]
    fn follows_steps_from_apple_maps() {
        let step = |instruction: &str, path: &[(f64, f64)]| RouteStep {
            instruction: instruction.into(),
            path: path.iter().map(|p| GeoPoint { latitude: p.0, longitude: p.1 }).collect(),
        };
        let route = Navigator::new(
            vec![
                step("Proceed to the route", &[(37.330252, -122.0281043)]),
                step("Take a left onto Orange Tree Ln", &[(37.330252, -122.0281043), (37.3302474, -122.0251652)]),
                step(
                    "Take a right onto E Homestead Rd",
                    &[(37.3302474, -122.0251652), (37.3312842, -122.0251663), (37.3376646, -122.0233008)],
                ),
                step("The destination is on your right", &[(37.3376646, -122.0233008), (37.3377021, -122.0164591)]),
            ],
            String::new(),
        )
        .unwrap();
        let guide = |latitude, longitude| route.update(GeoPoint { latitude, longitude }, 5.0);
        let first = guide(37.33025, -122.0270);
        assert_eq!((first.instruction.as_str(), first.turn), ("Take a left onto Orange Tree Ln", Turn::Left));
        assert!((first.meters_to_turn - 162.0).abs() < 5.0, "{first:?}");
        let second = guide(37.3309, -122.0251652);
        assert_eq!((second.instruction.as_str(), second.turn), ("Take a right onto E Homestead Rd", Turn::Right));
        assert_eq!(guide(37.33768, -122.0200).turn, Turn::Arrive);
    }

    #[test]
    fn a_route_needs_a_path() {
        assert!(Navigator::new(vec![], String::new()).is_none());
        assert!(Navigator::new(vec![step("Stay", &[(0.0, 0.0)])], String::new()).is_none());
    }
}

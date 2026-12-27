//! The part of the app that is not iOS: talking to the ring, storing what it says and
//! turning that into health metrics.
//!
//! Bluetooth itself stays in Swift (CoreBluetooth). It hands notifications to
//! [`session::RingSession`] and writes the bytes it asks for; everything protocol-shaped
//! comes from the open_oura crates.

mod clock;
mod frame;
mod health;
mod insights;
mod metrics;
mod motion;
mod route;
pub mod session;
mod sim;
mod transport;

pub use frame::{
    distance, frame_done, frame_programs, frame_setup, is_frame_tap, message_page, navigation_page, prompter_pages,
    FrameBlock, FrameColor, FramePage, FrameText, PrompterPage,
};
pub use health::{HealthStore, Night, Profile, Sample, SampleKind, Segment, Sex, SleepStage};
pub use insights::{breathing_swing, compare_nights, difference_from_usual, Comparison, Heartbeat};
pub use motion::{Gesture, Sensitivity, StirDetector};
pub use route::{navigator, GeoPoint, Guidance, Navigator, RouteStep, Turn};
pub use session::{
    generate_key, FeatureState, LiveHeartRateObserver, MotionObserver, RingInfo, RingSession, SyncObserver,
    SyncReport,
};
pub use transport::RingLink;

uniffi::setup_scaffolding!();

#[derive(Debug, thiserror::Error, uniffi::Error)]
#[uniffi(flat_error)]
pub enum CoreError {
    /// The ring already has a key, so it is not in its factory-reset state.
    #[error("This ring already belongs to another app. Factory-reset it first, or enter its existing key.")]
    NotFactoryReset,
    #[error("The ring did not accept the key: {0}")]
    Auth(String),
    #[error("The connection to the ring was lost.")]
    LinkLost,
    #[error("Unexpected answer from the ring: {0}")]
    Protocol(String),
    #[error("Could not read or save data: {0}")]
    Storage(String),
}

impl From<oura_store::Error> for CoreError {
    fn from(e: oura_store::Error) -> Self {
        CoreError::Storage(e.to_string())
    }
}

impl From<rusqlite::Error> for CoreError {
    fn from(e: rusqlite::Error) -> Self {
        CoreError::Storage(e.to_string())
    }
}

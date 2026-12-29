//! Bridges the callback-style Bluetooth link of the app to open_oura's [`Transport`].

use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use oura_link::transport::Transport;
use oura_link::Error;
use tokio::sync::broadcast;

/// Notifications buffered per request. The drain reads up to 4096 events in one request.
const CHANNEL_FRAMES: usize = 8192;

/// The app's side of the Bluetooth connection.
#[uniffi::export(with_foreign)]
pub trait RingLink: Send + Sync {
    /// Write one request to the ring. Must not wait for the ring's answer.
    fn write(&self, data: Vec<u8>);
}

pub(crate) struct Link {
    out: Arc<dyn RingLink>,
    /// `None` once the connection is gone.
    inbound: Mutex<Option<broadcast::Sender<Vec<u8>>>>,
}

impl Link {
    pub fn new(out: Arc<dyn RingLink>) -> Arc<Self> {
        let (tx, _) = broadcast::channel(CHANNEL_FRAMES);
        Arc::new(Self { out, inbound: Mutex::new(Some(tx)) })
    }

    pub fn receive(&self, frame: Vec<u8>) {
        if let Some(tx) = &*self.inbound.lock().unwrap() {
            // An error only means nobody is waiting for a notification right now.
            let _ = tx.send(frame);
        }
    }

    pub fn close(&self) {
        self.inbound.lock().unwrap().take();
    }

    pub fn is_closed(&self) -> bool {
        self.inbound.lock().unwrap().is_none()
    }
}

pub(crate) struct LinkTransport(pub Arc<Link>);

#[async_trait]
impl Transport for LinkTransport {
    async fn write(&self, data: &[u8]) -> oura_link::Result<()> {
        if self.0.is_closed() {
            return Err(Error::Ble("connection closed".into()));
        }
        self.0.out.write(data.to_vec());
        Ok(())
    }

    fn subscribe(&self) -> broadcast::Receiver<Vec<u8>> {
        match &*self.0.inbound.lock().unwrap() {
            Some(tx) => tx.subscribe(),
            // A receiver whose sender is gone reports "closed" at once.
            None => broadcast::channel(1).1,
        }
    }
}

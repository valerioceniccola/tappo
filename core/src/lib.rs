//! Tappo core: the WhatsApp connection (whatsapp-rust), the local message
//! store and the API the macOS app calls through UniFFI.

uniffi::setup_scaffolding!();

mod convert;
mod engine;
mod media;
mod store;
mod system;
mod types;

pub use engine::TappoCore;
pub use types::*;

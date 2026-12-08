//! iwez-proto: event and model types, `PaneFrame` v3 encode/decode (DESIGN §5) and the relay
//! protocol types (§11.2). No WezTerm dependency.

mod frame;
pub mod golden;
mod model;
pub mod relay;

pub use frame::*;
pub use model::*;
pub use relay::*;

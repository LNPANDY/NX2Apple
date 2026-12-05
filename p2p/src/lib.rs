//! Play and friends without an account: a key pair as the player, connections by key over iroh, and records on the
//! Mainline DHT. The plan is in fork/p2p.md.

mod identity;
mod node;

pub use identity::{Identity, friend_code, invite, read_invite};
pub use node::{ALPN, Node, Relays, Settings};

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("not a relay address: {0}")]
    Relay(String),
    #[error(transparent)]
    Bind(#[from] iroh::endpoint::BindError),
    #[error(transparent)]
    Connect(#[from] iroh::endpoint::ConnectError),
    #[error(transparent)]
    Connecting(#[from] iroh::endpoint::ConnectingError),
    #[error(transparent)]
    Connection(#[from] iroh::endpoint::ConnectionError),
}

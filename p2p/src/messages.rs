use serde::{Deserialize, Serialize};

pub const FRIENDS_ALPN: &[u8] = b"nx2a-online/friends/1";

/// What friends say to each other, one message per stream.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
pub enum Message {
    Request { name: String },
    Accept { name: String },
    Decline,
    Remove,
    Presence(Presence),
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
pub enum Presence {
    Offline,
    Online,
    /// `room`: the link of a room of the game this player hosts, for friends to join without asking.
    Playing {
        title_id: u64,
        game: String,
        room: Option<String>,
    },
}

pub(crate) const MAX_MESSAGE: usize = 4096;

impl Message {
    pub(crate) fn encode(&self) -> Vec<u8> {
        postcard::to_stdvec(self).expect("a message encodes")
    }

    pub(crate) fn decode(bytes: &[u8]) -> Option<Self> {
        postcard::from_bytes(bytes).ok()
    }
}

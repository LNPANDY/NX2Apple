use iroh::{EndpointId, SecretKey};

/// A player: a key pair made on the device. The public key is who they are, nothing is registered anywhere.
#[derive(Clone)]
pub struct Identity {
    secret: SecretKey,
}

impl Identity {
    pub fn generate() -> Self {
        Self {
            secret: SecretKey::generate(),
        }
    }

    pub fn from_bytes(bytes: &[u8; 32]) -> Self {
        Self {
            secret: SecretKey::from_bytes(bytes),
        }
    }

    pub fn to_bytes(&self) -> [u8; 32] {
        self.secret.to_bytes()
    }

    pub fn id(&self) -> EndpointId {
        self.secret.public()
    }

    pub fn friend_code(&self) -> String {
        friend_code(&self.id())
    }

    pub fn invite(&self) -> String {
        invite(&self.id())
    }

    pub(crate) fn secret(&self) -> &SecretKey {
        &self.secret
    }
}

const INVITE_PREFIX: &str = "nx2a-online://friend/";

/// Twelve digits read out loud to check that the right player was added. A fingerprint of the key, never a way to find
/// one: 39 bits are too few to stop someone making a key with a code they want.
pub fn friend_code(id: &EndpointId) -> String {
    let hash = blake3::hash(id.as_bytes());
    let bits = u64::from_le_bytes(hash.as_bytes()[..8].try_into().expect("eight bytes")) >> 25;
    let digits = format!("{bits:012}");
    format!("{}-{}-{}", &digits[..4], &digits[4..8], &digits[8..])
}

/// The link (or QR code) that adds a player as a friend: their whole public key.
pub fn invite(id: &EndpointId) -> String {
    format!("{INVITE_PREFIX}{}", id.to_z32())
}

pub fn read_invite(link: &str) -> Option<EndpointId> {
    EndpointId::from_z32(link.trim().strip_prefix(INVITE_PREFIX)?).ok()
}

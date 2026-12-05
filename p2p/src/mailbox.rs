use std::time::{SystemTime, UNIX_EPOCH};

use crypto_box::{PublicKey, SecretKey};
use iroh::{EndpointId, Signature};
use rand_core::{OsRng, RngCore};

use crate::{Error, Identity, RecordKey, Records};

/// How many records a player's mailbox has. Anyone can write to any of them, so a letter can be overwritten by
/// another one before it is read: the sender keeps trying directly as well.
pub const SLOTS: u8 = 4;

const CONTEXT: &[u8] = b"nx2a-online letter v2";
/// Older letters are dropped: a copy someone saved and publishes again later says nothing new.
pub const MAX_AGE: u64 = 30 * 24 * 60 * 60;
const SKEW: u64 = 24 * 60 * 60;

/// A signed message for a player who may be offline, sealed so that only they read it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Letter {
    pub from: EndpointId,
    /// When it was written, in seconds since 1970, as the sender signed it. The reader keeps the newest it has seen from each
    /// sender and drops anything not newer.
    pub sent: u64,
    pub body: Vec<u8>,
}

pub(crate) fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |t| t.as_secs())
}

fn slot(to: &EndpointId, index: u8) -> RecordKey {
    RecordKey::derive("mailbox v1", &[to.as_bytes().as_slice(), &[index]].concat())
}

fn signed(to: &EndpointId, sent: u64, body: &[u8]) -> Vec<u8> {
    [CONTEXT, to.as_bytes(), &sent.to_be_bytes(), body].concat()
}

impl Records {
    pub async fn post(&self, from: &Identity, to: EndpointId, body: &[u8]) -> Result<(), Error> {
        let sent = now();
        let signature = from.secret().sign(&signed(&to, sent, body));
        let letter = [from.id().as_bytes().as_slice(), &signature.to_bytes(), &sent.to_be_bytes(), body].concat();
        let recipient = PublicKey::from(to.as_verifying_key().to_montgomery().to_bytes());
        let sealed = recipient.seal(&mut OsRng, &letter).map_err(|_| Error::Seal)?;
        self.publish(&slot(&to, (OsRng.next_u32() % u32::from(SLOTS)) as u8), &sealed).await
    }

    /// The letters waiting for `me` that open, carry their sender's signature and are not older than MAX_AGE.
    pub async fn collect(&self, me: &Identity) -> Vec<Letter> {
        let secret = SecretKey::from(me.secret().as_signing_key().to_scalar_bytes());
        let mut letters = Vec::new();
        for index in 0..SLOTS {
            let Some(sealed) = self.read(&slot(&me.id(), index)).await else {
                continue;
            };
            let Ok(letter) = secret.unseal(&sealed) else {
                continue;
            };
            if let Some(letter) = read_letter(&me.id(), &letter, now()) {
                letters.push(letter);
            }
        }
        letters
    }
}

fn read_letter(to: &EndpointId, letter: &[u8], now: u64) -> Option<Letter> {
    let (from, rest) = letter.split_first_chunk::<32>()?;
    let (signature, rest) = rest.split_first_chunk::<64>()?;
    let (sent, body) = rest.split_first_chunk::<8>()?;
    let sent = u64::from_be_bytes(*sent);
    let from = EndpointId::from_bytes(from).ok()?;
    from.verify(&signed(to, sent, body), &Signature::from_bytes(signature)).ok()?;
    (sent + MAX_AGE >= now && sent <= now + SKEW).then(|| Letter { from, sent, body: body.to_vec() })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn letter(from: &Identity, to: &EndpointId, sent: u64, body: &[u8]) -> Vec<u8> {
        let signature = from.secret().sign(&signed(to, sent, body));
        [from.id().as_bytes().as_slice(), &signature.to_bytes(), &sent.to_be_bytes(), body].concat()
    }

    #[test]
    fn old_and_altered_letters_are_dropped() {
        let (from, to) = (Identity::generate(), Identity::generate().id());
        let now = 2_000_000_000;
        let fresh = letter(&from, &to, now - 60, b"hi");
        assert_eq!(read_letter(&to, &fresh, now), Some(Letter { from: from.id(), sent: now - 60, body: b"hi".to_vec() }));
        assert_eq!(read_letter(&to, &fresh, now + MAX_AGE), None, "a month later it is a replay");
        assert_eq!(read_letter(&to, &letter(&from, &to, now + 2 * SKEW, b"hi"), now), None, "from the future");
        let mut redated = fresh.clone();
        redated[96..104].copy_from_slice(&now.to_be_bytes());
        assert_eq!(read_letter(&to, &redated, now), None, "the time is signed");
    }
}

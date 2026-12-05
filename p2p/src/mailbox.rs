use crypto_box::{PublicKey, SecretKey};
use iroh::{EndpointId, Signature};
use rand_core::{OsRng, RngCore};

use crate::{Error, Identity, RecordKey, Records};

/// How many records a player's mailbox has. Anyone can write to any of them, so a letter can be overwritten by
/// another one before it is read: the sender keeps trying directly as well.
pub const SLOTS: u8 = 4;

const CONTEXT: &[u8] = b"nx2a-online letter v1";

/// A signed message for a player who may be offline, sealed so that only they read it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Letter {
    pub from: EndpointId,
    pub body: Vec<u8>,
}

fn slot(to: &EndpointId, index: u8) -> RecordKey {
    RecordKey::derive("mailbox v1", &[to.as_bytes().as_slice(), &[index]].concat())
}

fn signed(to: &EndpointId, body: &[u8]) -> Vec<u8> {
    [CONTEXT, to.as_bytes(), body].concat()
}

impl Records {
    pub async fn post(&self, from: &Identity, to: EndpointId, body: &[u8]) -> Result<(), Error> {
        let signature = from.secret().sign(&signed(&to, body));
        let letter = [from.id().as_bytes().as_slice(), &signature.to_bytes(), body].concat();
        let recipient = PublicKey::from(to.as_verifying_key().to_montgomery().to_bytes());
        let sealed = recipient
            .seal(&mut OsRng, &letter)
            .map_err(|_| Error::Seal)?;
        self.publish(
            &slot(&to, (OsRng.next_u32() % u32::from(SLOTS)) as u8),
            &sealed,
        )
        .await
    }

    /// The letters waiting for `me` that open and carry their sender's signature.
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
            if let Some(letter) = read_letter(&me.id(), &letter) {
                letters.push(letter);
            }
        }
        letters
    }
}

fn read_letter(to: &EndpointId, letter: &[u8]) -> Option<Letter> {
    let (from, rest) = letter.split_first_chunk::<32>()?;
    let (signature, body) = rest.split_first_chunk::<64>()?;
    let from = EndpointId::from_bytes(from).ok()?;
    from.verify(&signed(to, body), &Signature::from_bytes(signature))
        .ok()?;
    Some(Letter {
        from,
        body: body.to_vec(),
    })
}

use std::sync::Arc;

use iroh::EndpointId;

use crate::{Identity, Message, Node, RecordKey, Records, Relays, Settings};

#[derive(Debug, thiserror::Error, uniffi::Error)]
#[uniffi(flat_error)]
pub enum P2pError {
    #[error("not a player's key: {0}")]
    Key(String),
    #[error(transparent)]
    Inner(#[from] crate::Error),
}

#[derive(uniffi::Object)]
pub struct P2pPlayer {
    identity: Identity,
}

#[uniffi::export]
impl P2pPlayer {
    #[uniffi::constructor]
    pub fn generate() -> Arc<Self> {
        Arc::new(Self {
            identity: Identity::generate(),
        })
    }

    #[uniffi::constructor]
    pub fn from_secret(secret: Vec<u8>) -> Result<Arc<Self>, P2pError> {
        let bytes: [u8; 32] = secret
            .try_into()
            .map_err(|_| P2pError::Key("a secret key has 32 bytes".into()))?;
        Ok(Arc::new(Self {
            identity: Identity::from_bytes(&bytes),
        }))
    }

    pub fn secret(&self) -> Vec<u8> {
        self.identity.to_bytes().to_vec()
    }

    pub fn id(&self) -> String {
        self.identity.id().to_z32()
    }

    pub fn friend_code(&self) -> String {
        self.identity.friend_code()
    }

    pub fn invite(&self) -> String {
        self.identity.invite()
    }
}

/// The player an invite link names, None for anything else.
#[uniffi::export]
pub fn invite_player(link: String) -> Option<String> {
    crate::read_invite(&link).map(|id| id.to_z32())
}

#[uniffi::export]
pub fn player_friend_code(id: String) -> Result<String, P2pError> {
    Ok(crate::friend_code(&player(&id)?))
}

#[derive(uniffi::Record)]
pub struct P2pLetter {
    pub from: String,
    pub body: Vec<u8>,
}

#[derive(uniffi::Object)]
pub struct P2pRecords {
    records: Records,
}

#[uniffi::export(async_runtime = "tokio")]
impl P2pRecords {
    #[uniffi::constructor]
    pub async fn start() -> Result<Arc<Self>, P2pError> {
        Ok(Arc::new(Self {
            records: Records::start()?,
        }))
    }

    pub async fn open_room(
        &self,
        title_id: u64,
        passphrase: String,
        host: Arc<P2pPlayer>,
    ) -> Result<(), P2pError> {
        Ok(self
            .records
            .open_room(&RecordKey::room(title_id, &passphrase), host.identity.id())
            .await?)
    }

    pub async fn find_room(&self, title_id: u64, passphrase: String) -> Option<String> {
        self.records
            .find_room(&RecordKey::room(title_id, &passphrase))
            .await
            .map(|id| id.to_z32())
    }

    pub async fn post(
        &self,
        from: Arc<P2pPlayer>,
        to: String,
        body: Vec<u8>,
    ) -> Result<(), P2pError> {
        Ok(self
            .records
            .post(&from.identity, player(&to)?, &body)
            .await?)
    }

    pub async fn collect(&self, me: Arc<P2pPlayer>) -> Vec<P2pLetter> {
        let letters = self.records.collect(&me.identity).await;
        letters
            .into_iter()
            .map(|l| P2pLetter {
                from: l.from.to_z32(),
                body: l.body,
            })
            .collect()
    }
}

fn player(id: &str) -> Result<EndpointId, P2pError> {
    EndpointId::from_z32(id).map_err(|_| P2pError::Key(id.into()))
}

#[derive(uniffi::Object)]
pub struct P2pNode {
    node: Arc<Node>,
}

#[derive(uniffi::Record)]
pub struct P2pMessage {
    pub from: String,
    pub message: Message,
}

#[uniffi::export(async_runtime = "tokio")]
impl P2pNode {
    /// `relays`: where connections go when hole punching fails, n0's public relays when None, the given ones, or
    /// none at all for an empty list.
    #[uniffi::constructor]
    pub async fn start(
        player: Arc<P2pPlayer>,
        relays: Option<Vec<String>>,
    ) -> Result<Arc<Self>, P2pError> {
        let relays = match relays {
            None => Relays::Public,
            Some(urls) if urls.is_empty() => Relays::None,
            Some(urls) => Relays::Own(urls),
        };
        Ok(Arc::new(Self {
            node: Node::start(&player.identity, &Settings { relays, dht: true }).await?,
        }))
    }

    pub async fn send(&self, to: String, message: Message) -> Result<(), P2pError> {
        Ok(self.node.send(player(&to)?, &message).await?)
    }

    pub async fn next_message(&self) -> Option<P2pMessage> {
        let (from, message) = self.node.next_message().await?;
        Some(P2pMessage {
            from: from.to_z32(),
            message,
        })
    }

    pub async fn close(&self) {
        self.node.close().await;
    }
}

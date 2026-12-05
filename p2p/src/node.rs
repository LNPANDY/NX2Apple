use iroh::{
    Endpoint, EndpointAddr, RelayMap, RelayMode, RelayUrl,
    endpoint::{Connection, presets},
};
use iroh_mainline_address_lookup::DhtAddressLookup;

use crate::{Error, Identity};

pub const ALPN: &[u8] = b"nx2a-online/p2p/1";

/// Where connections go when hole punching fails.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum Relays {
    /// n0's public relays: free, rate-limited, meant for development and testing.
    #[default]
    Public,
    Own(Vec<String>),
    None,
}

#[derive(Clone, Debug)]
pub struct Settings {
    pub relays: Relays,
    /// Publish this player's addresses on the Mainline DHT and find others there.
    pub dht: bool,
}

impl Default for Settings {
    fn default() -> Self {
        Self { relays: Relays::Public, dht: true }
    }
}

pub struct Node {
    endpoint: Endpoint,
}

impl Node {
    pub async fn start(identity: &Identity, settings: &Settings) -> Result<Self, Error> {
        let mut builder = Endpoint::builder(presets::Minimal)
            .secret_key(identity.secret().clone())
            .alpns(vec![ALPN.to_vec()])
            .relay_mode(relay_mode(&settings.relays)?);
        if settings.dht {
            builder = builder.address_lookup(DhtAddressLookup::builder());
        }
        Ok(Self { endpoint: builder.bind().await? })
    }

    pub fn id(&self) -> iroh::EndpointId {
        self.endpoint.id()
    }

    pub fn addr(&self) -> EndpointAddr {
        self.endpoint.addr()
    }

    /// A player by key alone (found on the DHT), or with the addresses already known.
    pub async fn connect(&self, to: impl Into<EndpointAddr>) -> Result<Connection, Error> {
        Ok(self.endpoint.connect(to, ALPN).await?)
    }

    /// The next player who connects, None once the node is closed.
    pub async fn accept(&self) -> Option<Result<Connection, Error>> {
        let incoming = self.endpoint.accept().await?;
        Some(accept(incoming).await)
    }

    pub async fn close(&self) {
        self.endpoint.close().await;
    }
}

async fn accept(incoming: iroh::endpoint::Incoming) -> Result<Connection, Error> {
    Ok(incoming.accept()?.await?)
}

fn relay_mode(relays: &Relays) -> Result<RelayMode, Error> {
    Ok(match relays {
        Relays::Public => RelayMode::Default,
        Relays::None => RelayMode::Disabled,
        Relays::Own(urls) => RelayMode::Custom(
            urls.iter()
                .map(|url| url.parse::<RelayUrl>().map_err(|_| Error::Relay(url.clone())))
                .collect::<Result<RelayMap, _>>()?,
        ),
    })
}

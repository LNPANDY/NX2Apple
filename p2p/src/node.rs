use std::{collections::HashMap, sync::Arc, time::Duration};

use iroh::{
    Endpoint, EndpointAddr, EndpointId, RelayMap, RelayMode, RelayUrl,
    endpoint::{ConnectOptions, Connection, IdleTimeout, QuicTransportConfig, presets},
};
use iroh_mainline_address_lookup::DhtAddressLookup;
use tokio::sync::{Mutex, mpsc};

use crate::{
    Error, Identity,
    messages::{FRIENDS_ALPN, MAX_MESSAGE, Message},
};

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

/// This player on the network: reachable by their key, talking to other players' nodes.
pub struct Node {
    endpoint: Endpoint,
    links: Mutex<HashMap<EndpointId, Connection>>,
    messages: Mutex<mpsc::Receiver<(EndpointId, Message)>>,
    rooms: Rooms,
}

type Rooms = Arc<std::sync::Mutex<Option<mpsc::Sender<Connection>>>>;

/// The protocol of a room's traffic: the virtual LAN a game plays local wireless on (relay.rs).
pub const ROOM_ALPN: &[u8] = b"nx2a-online/room/1";

impl Node {
    pub async fn start(identity: &Identity, settings: &Settings) -> Result<Arc<Self>, Error> {
        let mut builder = Endpoint::builder(presets::Minimal)
            .secret_key(identity.secret().clone())
            .alpns(vec![FRIENDS_ALPN.to_vec(), ROOM_ALPN.to_vec()])
            .relay_mode(relay_mode(&settings.relays)?);
        if settings.dht {
            builder = builder.address_lookup(DhtAddressLookup::builder());
        }
        let endpoint = builder.bind().await?;
        let (sender, messages) = mpsc::channel(64);
        let rooms = Arc::new(std::sync::Mutex::new(None));
        tokio::spawn(accept(endpoint.clone(), sender, rooms.clone()));
        Ok(Arc::new(Self { endpoint, links: Mutex::default(), messages: Mutex::new(messages), rooms }))
    }

    pub fn id(&self) -> EndpointId {
        self.endpoint.id()
    }

    pub fn addr(&self) -> EndpointAddr {
        self.endpoint.addr()
    }

    /// A message to a player, by key alone (found on the DHT) or with addresses already known. The connection stays
    /// open for the next one.
    pub async fn send(&self, to: impl Into<EndpointAddr>, message: &Message) -> Result<(), Error> {
        let to = to.into();
        let connection = self.link(to.clone()).await?;
        if let Err(error) = write(&connection, message).await {
            self.links.lock().await.remove(&to.id);
            return Err(error);
        }
        Ok(())
    }

    /// The next message from another player, None once the node is closed.
    pub async fn next_message(&self) -> Option<(EndpointId, Message)> {
        self.messages.lock().await.recv().await
    }

    /// Room connections from other players go to `rooms` from now on (one room at a time).
    pub(crate) fn take_rooms(&self, rooms: Option<mpsc::Sender<Connection>>) {
        *self.rooms.lock().expect("rooms") = rooms;
    }

    /// A connection for a room: a keep-alive every second and 15 quiet seconds before it counts as gone (relay.rs).
    pub(crate) async fn connect_room(&self, to: impl Into<EndpointAddr>) -> Result<Connection, Error> {
        let config = QuicTransportConfig::builder()
            .keep_alive_interval(Duration::from_secs(1))
            .max_idle_timeout(Some(IdleTimeout::try_from(Duration::from_secs(15)).expect("15 s is a valid idle timeout")))
            .build();
        let options = ConnectOptions::new().with_transport_config(config);
        Ok(self.endpoint.connect_with_opts(to, ROOM_ALPN, options).await?.await?)
    }

    pub async fn close(&self) {
        self.endpoint.close().await;
    }

    async fn link(&self, to: EndpointAddr) -> Result<Connection, Error> {
        let mut links = self.links.lock().await;
        if let Some(connection) = links.get(&to.id).filter(|c| c.close_reason().is_none()) {
            return Ok(connection.clone());
        }
        let connection = self.endpoint.connect(to.clone(), FRIENDS_ALPN).await?;
        links.insert(to.id, connection.clone());
        Ok(connection)
    }
}

async fn write(connection: &Connection, message: &Message) -> Result<(), Error> {
    let mut stream = connection.open_uni().await?;
    stream.write_all(&message.encode()).await.map_err(|e| Error::Stream(e.to_string()))?;
    stream.finish().map_err(|e| Error::Stream(e.to_string()))?;
    Ok(())
}

async fn accept(endpoint: Endpoint, sender: mpsc::Sender<(EndpointId, Message)>, rooms: Rooms) {
    while let Some(incoming) = endpoint.accept().await {
        let sender = sender.clone();
        let rooms = rooms.clone();
        tokio::spawn(async move {
            let Ok(accepting) = incoming.accept() else {
                return;
            };
            let Ok(connection) = accepting.await else {
                return;
            };
            if connection.alpn() == FRIENDS_ALPN {
                read(connection, sender).await;
            } else if connection.alpn() == ROOM_ALPN {
                let room = rooms.lock().expect("rooms").clone();
                if let Some(room) = room {
                    let _ = room.send(connection).await;
                }
            }
        });
    }
}

async fn read(connection: Connection, sender: mpsc::Sender<(EndpointId, Message)>) {
    let from = connection.remote_id();
    while let Ok(mut stream) = connection.accept_uni().await {
        let Ok(bytes) = stream.read_to_end(MAX_MESSAGE).await else {
            continue;
        };
        if let Some(message) = Message::decode(&bytes) {
            if sender.send((from, message)).await.is_err() {
                return;
            }
        }
    }
}

fn relay_mode(relays: &Relays) -> Result<RelayMode, Error> {
    Ok(match relays {
        Relays::Public => RelayMode::Default,
        Relays::None => RelayMode::Disabled,
        Relays::Own(urls) => RelayMode::Custom(
            urls.iter().map(|url| url.parse::<RelayUrl>().map_err(|_| Error::Relay(url.clone()))).collect::<Result<RelayMap, _>>()?,
        ),
    })
}

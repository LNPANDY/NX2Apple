//! A room: the virtual LAN that local wireless plays on over the internet (fork/p2p.md, "The virtual LAN").
//!
//! The engine runs with DM_NETWORK=vlan and sends everything for the LAN to a port on 127.0.0.1 (net_vlan.h in patch 9001).
//! This side of that port carries it to the other players in the room over iroh. The host is the middle of the room: guests
//! connect to the host, the host forwards between guests and copies broadcasts to everyone. Each player's address on the LAN
//! comes from their key, so nobody hands addresses out.

use std::{
    collections::HashMap,
    net::{Ipv4Addr, SocketAddr},
    sync::{Arc, Mutex},
    time::Duration,
};

use bytes::Bytes;
use iroh::{EndpointAddr, endpoint::Connection};
use tokio::{
    io::{AsyncRead, AsyncWrite, AsyncWriteExt},
    net::{TcpListener, TcpStream, UdpSocket},
    sync::{Notify, mpsc},
    task::JoinSet,
};

use crate::{Error, Node};

/// The engine's header on 127.0.0.1 (net_vlan.h): 'N' 'V', kind, 0, address, port, local port.
const HEADER: usize = 12;
const DATA: u8 = 0;
const CONNECT: u8 = 1;
/// Between players: from, to, from port, to port, then the datagram or the connection's bytes.
const FRAME: usize = 12;
const MAX_DATAGRAM: usize = 65535;
/// How long a connection from the engine waits for the message naming where it goes.
const ANNOUNCE: Duration = Duration::from_secs(2);

pub const PREFIX: u8 = 16;
const BROADCAST: Ipv4Addr = Ipv4Addr::new(10, 13, 255, 255);

/// A player's address on the virtual LAN, from their key: 10.13.x.y.
pub fn lan_address(id: &iroh::EndpointId) -> Ipv4Addr {
    let hash = blake3::hash(id.as_bytes());
    let [x, y, ..] = *hash.as_bytes();
    Ipv4Addr::new(10, 13, x, 1 + y % 254)
}

fn broadcast(address: Ipv4Addr) -> bool {
    address == Ipv4Addr::BROADCAST || address == BROADCAST
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Frame {
    from: Ipv4Addr,
    to: Ipv4Addr,
    from_port: u16,
    to_port: u16,
}

impl Frame {
    fn bytes(&self, payload: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(FRAME + payload.len());
        out.extend_from_slice(&self.from.octets());
        out.extend_from_slice(&self.to.octets());
        out.extend_from_slice(&self.from_port.to_be_bytes());
        out.extend_from_slice(&self.to_port.to_be_bytes());
        out.extend_from_slice(payload);
        out
    }

    fn read(bytes: &[u8]) -> Option<(Self, &[u8])> {
        let (head, payload) = bytes.split_at_checked(FRAME)?;
        let frame = Self {
            from: Ipv4Addr::new(head[0], head[1], head[2], head[3]),
            to: Ipv4Addr::new(head[4], head[5], head[6], head[7]),
            from_port: u16::from_be_bytes([head[8], head[9]]),
            to_port: u16::from_be_bytes([head[10], head[11]]),
        };
        Some((frame, payload))
    }
}

fn header(kind: u8, address: Ipv4Addr, port: u16, local_port: u16) -> [u8; HEADER] {
    let mut out = [0; HEADER];
    out[..3].copy_from_slice(&[b'N', b'V', kind]);
    out[4..8].copy_from_slice(&address.octets());
    out[8..10].copy_from_slice(&port.to_be_bytes());
    out[10..12].copy_from_slice(&local_port.to_be_bytes());
    out
}

fn read_header(bytes: &[u8]) -> Option<(u8, Ipv4Addr, u16, u16)> {
    let head = bytes.get(..HEADER)?;
    if head[..2] != [b'N', b'V'] {
        return None;
    }
    let address = Ipv4Addr::new(head[4], head[5], head[6], head[7]);
    Some((
        head[2],
        address,
        u16::from_be_bytes([head[8], head[9]]),
        u16::from_be_bytes([head[10], head[11]]),
    ))
}

trait Pipe: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> Pipe for T {}

struct Shared {
    me: Ipv4Addr,
    hosting: bool,
    udp: UdpSocket,
    /// Guests by address at the host, the host at a guest.
    links: Mutex<HashMap<Ipv4Addr, Connection>>,
    /// Connections the engine announced, by the port they come from.
    announced: Mutex<HashMap<u16, (Ipv4Addr, u16)>>,
    announcements: Notify,
}

/// A room this player hosts or joined. The engine plays in it with `engine_env`.
pub struct Room {
    shared: Arc<Shared>,
    port: u16,
    node: Arc<Node>,
    tasks: Mutex<JoinSet<()>>,
}

impl Room {
    /// Opens a room on this player's node: other players join with this node's address.
    pub async fn host(node: Arc<Node>) -> Result<Arc<Self>, Error> {
        let room = Self::start(node.clone(), true).await?;
        let (sender, mut guests) = mpsc::channel(16);
        node.take_rooms(Some(sender));
        let shared = room.shared.clone();
        room.tasks.lock().expect("tasks").spawn(async move {
            let mut links = JoinSet::new();
            while let Some(connection) = guests.recv().await {
                let address = lan_address(&connection.remote_id());
                {
                    let mut guests = shared.links.lock().expect("links");
                    let taken = guests.get(&address).is_some_and(|c| {
                        c.close_reason().is_none() && c.remote_id() != connection.remote_id()
                    });
                    if address == shared.me || taken {
                        connection.close(1u32.into(), b"address taken");
                        continue;
                    }
                    guests.insert(address, connection.clone());
                }
                links.spawn(link(shared.clone(), address, connection));
            }
        });
        Ok(room)
    }

    /// Joins the room a player hosts.
    pub async fn join(node: Arc<Node>, host: impl Into<EndpointAddr>) -> Result<Arc<Self>, Error> {
        let connection = node.connect_room(host).await?;
        let room = Self::start(node, false).await?;
        let address = lan_address(&connection.remote_id());
        room.shared
            .links
            .lock()
            .expect("links")
            .insert(address, connection.clone());
        room.tasks
            .lock()
            .expect("tasks")
            .spawn(link(room.shared.clone(), address, connection));
        Ok(room)
    }

    async fn start(node: Arc<Node>, hosting: bool) -> Result<Arc<Self>, Error> {
        let me = lan_address(&node.id());
        let tcp = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
        let port = tcp.local_addr()?.port();
        let udp = UdpSocket::bind((Ipv4Addr::LOCALHOST, port)).await?;
        let shared = Arc::new(Shared {
            me,
            hosting,
            udp,
            links: Mutex::default(),
            announced: Mutex::default(),
            announcements: Notify::new(),
        });
        let mut tasks = JoinSet::new();
        tasks.spawn(engine_datagrams(shared.clone()));
        tasks.spawn(engine_connections(shared.clone(), tcp));
        Ok(Arc::new(Self {
            shared,
            port,
            node,
            tasks: Mutex::new(tasks),
        }))
    }

    /// This player's address on the virtual LAN.
    pub fn address(&self) -> Ipv4Addr {
        self.shared.me
    }

    /// The port on 127.0.0.1 the engine sends the LAN's traffic to.
    pub fn port(&self) -> u16 {
        self.port
    }

    /// DM_NETWORK, DM_VLAN_IP and DM_VLAN_RELAY for the engine.
    pub fn engine_env(&self) -> Vec<(String, String)> {
        vec![
            ("DM_NETWORK".into(), "vlan".into()),
            ("DM_VLAN_IP".into(), format!("{}/{PREFIX}", self.shared.me)),
            ("DM_VLAN_RELAY".into(), format!("127.0.0.1:{}", self.port)),
        ]
    }

    /// The other players this side of the room talks to: guests at the host, the host at a guest.
    pub fn players(&self) -> Vec<iroh::EndpointId> {
        let links = self.shared.links.lock().expect("links");
        links
            .values()
            .filter(|c| c.close_reason().is_none())
            .map(|c| c.remote_id())
            .collect()
    }

    pub fn close(&self) {
        if self.shared.hosting {
            self.node.take_rooms(None);
        }
        self.tasks.lock().expect("tasks").abort_all();
        for (_, connection) in self.shared.links.lock().expect("links").drain() {
            connection.close(0u32.into(), b"room closed");
        }
    }
}

impl Drop for Room {
    fn drop(&mut self) {
        self.close();
    }
}

impl Shared {
    /// Where a frame goes next, besides the engine here.
    fn next(&self, to: Ipv4Addr, came_from: Option<Ipv4Addr>) -> Vec<Connection> {
        let links = self.links.lock().expect("links");
        if !self.hosting {
            return if came_from.is_none() {
                links.values().cloned().collect()
            } else {
                Vec::new()
            };
        }
        if broadcast(to) {
            return links
                .iter()
                .filter(|(a, _)| Some(**a) != came_from)
                .map(|(_, c)| c.clone())
                .collect();
        }
        links
            .get(&to)
            .filter(|_| Some(to) != came_from)
            .cloned()
            .into_iter()
            .collect()
    }

    /// A datagram on the LAN, from the engine here (came_from None) or from another player.
    async fn datagram(&self, frame: Frame, payload: &[u8], came_from: Option<Ipv4Addr>) {
        if came_from.is_some() && (frame.to == self.me || broadcast(frame.to)) {
            let mut out = header(DATA, frame.from, frame.from_port, 0).to_vec();
            out.extend_from_slice(payload);
            let _ = self
                .udp
                .send_to(&out, (Ipv4Addr::LOCALHOST, frame.to_port))
                .await;
        }
        if frame.to == self.me {
            return;
        }
        let bytes = Bytes::from(frame.bytes(payload));
        for connection in self.next(frame.to, came_from) {
            if connection
                .max_datagram_size()
                .is_some_and(|max| bytes.len() <= max)
            {
                let _ = connection.send_datagram(bytes.clone());
            } else {
                let bytes = bytes.clone();
                tokio::spawn(async move {
                    let Ok(mut stream) = connection.open_uni().await else {
                        return;
                    };
                    if stream.write_all(&bytes).await.is_ok() {
                        let _ = stream.finish();
                    }
                });
            }
        }
    }

    /// A connection on the LAN: to the engine here, or on to the player it is for.
    async fn open(&self, frame: Frame, came_from: Option<Ipv4Addr>) -> Option<Box<dyn Pipe>> {
        if frame.to == self.me {
            let mut tcp = TcpStream::connect((Ipv4Addr::LOCALHOST, frame.to_port))
                .await
                .ok()?;
            tcp.set_nodelay(true).ok()?;
            tcp.write_all(&header(CONNECT, frame.from, frame.from_port, 0))
                .await
                .ok()?;
            return Some(Box::new(tcp));
        }
        if broadcast(frame.to) {
            return None;
        }
        let connection = self.next(frame.to, came_from).into_iter().next()?;
        let (mut send, recv) = connection.open_bi().await.ok()?;
        send.write_all(&frame.bytes(&[])).await.ok()?;
        Some(Box::new(tokio::io::join(recv, send)))
    }

    async fn announced(&self, port: u16) -> Option<(Ipv4Addr, u16)> {
        let wait = async {
            loop {
                let notified = self.announcements.notified();
                if let Some(to) = self.announced.lock().expect("announced").remove(&port) {
                    return to;
                }
                notified.await;
            }
        };
        tokio::time::timeout(ANNOUNCE, wait).await.ok()
    }
}

async fn engine_datagrams(shared: Arc<Shared>) {
    let mut buffer = vec![0; MAX_DATAGRAM];
    loop {
        let Ok((size, from)) = shared.udp.recv_from(&mut buffer).await else {
            continue;
        };
        let SocketAddr::V4(from) = from else { continue };
        if !from.ip().is_loopback() {
            continue;
        }
        let Some((kind, to, to_port, local_port)) = read_header(&buffer[..size]) else {
            continue;
        };
        match kind {
            DATA => {
                let frame = Frame {
                    from: shared.me,
                    to,
                    from_port: from.port(),
                    to_port,
                };
                shared.datagram(frame, &buffer[HEADER..size], None).await;
            }
            CONNECT => {
                shared
                    .announced
                    .lock()
                    .expect("announced")
                    .insert(local_port, (to, to_port));
                shared.announcements.notify_waiters();
            }
            _ => {}
        }
    }
}

async fn engine_connections(shared: Arc<Shared>, listener: TcpListener) {
    while let Ok((tcp, from)) = listener.accept().await {
        let shared = shared.clone();
        tokio::spawn(async move {
            if !from.ip().is_loopback() {
                return;
            }
            let Some((to, to_port)) = shared.announced(from.port()).await else {
                return;
            };
            let _ = tcp.set_nodelay(true);
            let frame = Frame {
                from: shared.me,
                to,
                from_port: from.port(),
                to_port,
            };
            let Some(mut other) = shared.open(frame, None).await else {
                return;
            };
            let mut tcp = tcp;
            let _ = tokio::io::copy_bidirectional(&mut tcp, &mut other).await;
        });
    }
}

/// Everything another player sends: datagrams, datagrams too big for one, and connections.
async fn link(shared: Arc<Shared>, address: Ipv4Addr, connection: Connection) {
    let sender = |frame: Frame| {
        if shared.hosting {
            Frame {
                from: address,
                ..frame
            }
        } else {
            frame
        }
    };
    let datagrams = async {
        while let Ok(bytes) = connection.read_datagram().await {
            if let Some((frame, payload)) = Frame::read(&bytes) {
                shared.datagram(sender(frame), payload, Some(address)).await;
            }
        }
    };
    let streams = async {
        while let Ok(mut stream) = connection.accept_uni().await {
            let shared = shared.clone();
            tokio::spawn(async move {
                let Ok(bytes) = stream.read_to_end(FRAME + MAX_DATAGRAM).await else {
                    return;
                };
                let Some((frame, payload)) = Frame::read(&bytes) else {
                    return;
                };
                let frame = if shared.hosting {
                    Frame {
                        from: address,
                        ..frame
                    }
                } else {
                    frame
                };
                shared.datagram(frame, payload, Some(address)).await;
            });
        }
    };
    let connections = async {
        while let Ok((send, mut recv)) = connection.accept_bi().await {
            let shared = shared.clone();
            let mut head = [0; FRAME];
            tokio::spawn(async move {
                if recv.read_exact(&mut head).await.is_err() {
                    return;
                }
                let Some((frame, _)) = Frame::read(&head) else {
                    return;
                };
                let frame = if shared.hosting {
                    Frame {
                        from: address,
                        ..frame
                    }
                } else {
                    frame
                };
                let Some(mut other) = shared.open(frame, Some(address)).await else {
                    return;
                };
                let mut stream = tokio::io::join(recv, send);
                let _ = tokio::io::copy_bidirectional(&mut stream, &mut other).await;
            });
        }
    };
    tokio::join!(datagrams, streams, connections);
    let mut links = shared.links.lock().expect("links");
    if links
        .get(&address)
        .is_some_and(|c| c.stable_id() == connection.stable_id())
    {
        links.remove(&address);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frames_read_back() {
        let frame = Frame {
            from: Ipv4Addr::new(10, 13, 1, 2),
            to: BROADCAST,
            from_port: 11452,
            to_port: 11452,
        };
        let bytes = frame.bytes(b"scan");
        assert_eq!(Frame::read(&bytes), Some((frame, &b"scan"[..])));
        assert_eq!(Frame::read(&bytes[..11]), None);
    }

    #[test]
    fn headers_match_the_engine() {
        let bytes = header(CONNECT, Ipv4Addr::new(10, 13, 0, 2), 0x2cbc, 0x1234);
        assert_eq!(
            bytes,
            [b'N', b'V', 1, 0, 10, 13, 0, 2, 0x2c, 0xbc, 0x12, 0x34]
        );
        assert_eq!(
            read_header(&bytes),
            Some((CONNECT, Ipv4Addr::new(10, 13, 0, 2), 0x2cbc, 0x1234))
        );
    }
}

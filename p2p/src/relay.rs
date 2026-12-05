//! A room: the virtual LAN that local wireless plays on over the internet (fork/p2p.md, "Internet play for local-wireless games").
//!
//! The engine runs with DM_NETWORK=vlan and sends everything for the LAN to a port on 127.0.0.1 (net_vlan.h in patch 9001).
//! This side of that port carries it to the other players in the room over iroh. The host is the middle of the room: guests
//! connect to the host, the host forwards between guests and copies broadcasts to everyone. Each player's address on the LAN
//! comes from their key, so nobody hands addresses out.
//!
//! Short outages are part of the internet. A room connection sends a keep-alive every second and gives up after 15 quiet seconds,
//! and QUIC rides out lost packets and path changes below that, so a blip is invisible to the game. When a guest's connection does
//! end, the guest dials the host again by itself with a growing wait, under the same address on the LAN, and the host keeps the
//! guest's place in the roster for a minute, marked as not connected. A datagram meant for a player who is away is lost, as on
//! real wireless. A TCP connection of the game rides a stream of the QUIC connection, so it survives what QUIC survives, and ends
//! with it otherwise: the game then sees it closed, as when a console walks out of range.

use std::{
    collections::{HashMap, VecDeque},
    net::{Ipv4Addr, SocketAddr},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU16, Ordering},
    },
    time::{Duration, Instant},
};

use bytes::Bytes;
use futures_lite::StreamExt;
use iroh::{
    EndpointAddr, EndpointId,
    endpoint::{Connection, ConnectionError},
};
use serde::{Deserialize, Serialize};
use tokio::{
    io::{AsyncRead, AsyncWrite},
    net::{TcpListener, TcpSocket, UdpSocket},
    sync::{Notify, mpsc},
    task::JoinSet,
};

use crate::{Error, Node};

/// The engine's header on 127.0.0.1 (net_vlan.h): 'N' 'V', kind, 0, address, port, local port.
const HEADER: usize = 12;
const DATA: u8 = 0;
const CONNECT: u8 = 1;
const HELLO: u8 = 2;
/// A line about the room for the game's log, after the header (net_vlan.h).
const LOG: u8 = 3;
const LOG_MAX: usize = 400;
/// The lines kept for an engine that says hello later (the room opens before the game starts).
const LOG_KEPT: usize = 64;
/// Between players: from, to, from port, to port, then the datagram or the connection's bytes.
const FRAME: usize = 12;
const MAX_DATAGRAM: usize = 65535;
/// How long a connection from the engine waits for the message naming where it goes.
const ANNOUNCE: Duration = Duration::from_secs(2);
/// What a unidirectional stream between players carries, in its first byte.
const STREAM_FRAME: u8 = 0;
const STREAM_CONTROL: u8 = 1;
const MAX_CONTROL: usize = 16 * 1024;
/// Close codes the host uses on purpose: a guest does not dial again after them.
const CLOSED: u32 = 0;
const TAKEN: u32 = 1;
/// How long the host keeps the place of a guest whose link dropped.
pub const KEEP_PLACE: Duration = Duration::from_secs(60);
const RETRY_FIRST: Duration = Duration::from_millis(250);
const RETRY_MOST: Duration = Duration::from_secs(4);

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
    Some((head[2], address, u16::from_be_bytes([head[8], head[9]]), u16::from_be_bytes([head[10], head[11]])))
}

/// A player in the room as everyone sees it: the host tells the guests whenever it changes.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Member {
    pub id: [u8; 32],
    pub name: String,
    pub host: bool,
    /// False while their link is down and the room keeps their place.
    pub connected: bool,
}

#[derive(Serialize, Deserialize)]
enum Control {
    /// A guest's name, sent each time it connects.
    Hello { name: String },
    /// Everyone in the room, from the host.
    Roster(Vec<Member>),
}

struct Guest {
    id: EndpointId,
    name: String,
    dropped: Option<Instant>,
}

trait Pipe: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> Pipe for T {}

struct Shared {
    me: Ipv4Addr,
    id: EndpointId,
    name: String,
    hosting: bool,
    /// The room as the host last told it (a guest), or as it is (the host, see `roster`).
    members: Mutex<Vec<Member>>,
    /// The host's guests by address, kept a while after their link drops. Locked after `links`, never before.
    guests: Mutex<HashMap<Ipv4Addr, Guest>>,
    /// The host closed the room, or refused this guest.
    ended: AtomicBool,
    udp: UdpSocket,
    /// Guests by address at the host, the host at a guest.
    links: Mutex<HashMap<Ipv4Addr, Connection>>,
    /// Connections the engine announced, by the port they come from.
    announced: Mutex<HashMap<u16, (Ipv4Addr, u16)>>,
    announcements: Notify,
    /// The engine's inbox, where a connection is named before it is made. 0 until the engine says hello.
    inbox: AtomicU16,
    /// What happened in the room, for the game's log: names, addresses on the LAN, paths and reasons, never keys.
    events: Mutex<VecDeque<String>>,
}

/// A room this player hosts or joined. The engine plays in it with `engine_env`.
pub struct Room {
    shared: Arc<Shared>,
    port: u16,
    node: Arc<Node>,
    tasks: Mutex<JoinSet<()>>,
}

impl Room {
    /// Opens a room on this player's node: other players join with this node's address. `name` is how they see this player.
    pub async fn host(node: Arc<Node>, name: String) -> Result<Arc<Self>, Error> {
        let room = Self::start(node.clone(), true, name).await?;
        room.shared.say(format!("opened a room as {} ({})", room.shared.me, room.shared.name));
        let (sender, mut guests) = mpsc::channel(16);
        node.take_rooms(Some(sender));
        let shared = room.shared.clone();
        let mut tasks = room.tasks.lock().expect("tasks");
        tasks.spawn(async move {
            let mut links = JoinSet::new();
            while let Some(connection) = guests.recv().await {
                let id = connection.remote_id();
                let address = lan_address(&id);
                {
                    let mut links = shared.links.lock().expect("links");
                    let mut guests = shared.guests.lock().expect("guests");
                    let live = links.get(&address).is_some_and(|c| c.close_reason().is_none() && c.remote_id() != id);
                    let kept = guests.get(&address).is_some_and(|g| g.id != id);
                    if address == shared.me || live || kept {
                        connection.close(TAKEN.into(), b"address taken");
                        continue;
                    }
                    links.insert(address, connection.clone());
                    let guest = guests.entry(address).or_insert(Guest { id, name: String::new(), dropped: None });
                    guest.dropped = None;
                }
                shared.publish();
                let shared = shared.clone();
                links.spawn(async move {
                    link(shared.clone(), address, connection.clone()).await;
                    let gone = !shared.links.lock().expect("links").contains_key(&address);
                    if gone {
                        let name = shared.guests.lock().expect("guests").get_mut(&address).map(|guest| {
                            guest.dropped = Some(Instant::now());
                            guest.name.clone()
                        });
                        let reason = connection.close_reason().map(|r| r.to_string()).unwrap_or_default();
                        shared.say(format!(
                            "{} lost the link ({reason}), keeping their place for {} s",
                            name.unwrap_or_default(),
                            KEEP_PLACE.as_secs()
                        ));
                        shared.publish();
                    }
                });
            }
        });
        let shared = room.shared.clone();
        tasks.spawn(async move {
            loop {
                tokio::time::sleep(Duration::from_secs(1)).await;
                let expired: Vec<String> = {
                    let mut guests = shared.guests.lock().expect("guests");
                    let gone: Vec<Ipv4Addr> =
                        guests.iter().filter(|(_, g)| g.dropped.is_some_and(|at| at.elapsed() >= KEEP_PLACE)).map(|(a, _)| *a).collect();
                    gone.iter().filter_map(|a| guests.remove(a)).map(|g| g.name).collect()
                };
                for name in &expired {
                    shared.say(format!("{name} left the room (away for {} s)", KEEP_PLACE.as_secs()));
                }
                if !expired.is_empty() {
                    shared.publish();
                }
            }
        });
        drop(tasks);
        Ok(room)
    }

    /// Joins the room a player hosts, and stays in it across outages until it closes. `name` is how the others see this player.
    pub async fn join(node: Arc<Node>, host: impl Into<EndpointAddr>, name: String) -> Result<Arc<Self>, Error> {
        let host = host.into();
        let connection = node.connect_room(host.clone()).await?;
        let room = Self::start(node.clone(), false, name).await?;
        let address = lan_address(&connection.remote_id());
        room.shared.say(format!("joined the room of {address} as {} ({})", room.shared.me, room.shared.name));
        room.shared.links.lock().expect("links").insert(address, connection.clone());
        room.tasks.lock().expect("tasks").spawn(guest(room.shared.clone(), node, host, address, connection));
        Ok(room)
    }

    async fn start(node: Arc<Node>, hosting: bool, name: String) -> Result<Arc<Self>, Error> {
        let me = lan_address(&node.id());
        let tcp = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
        let port = tcp.local_addr()?.port();
        let udp = UdpSocket::bind((Ipv4Addr::LOCALHOST, port)).await?;
        let name: String = name.trim().chars().take(32).collect();
        let shared = Arc::new(Shared {
            me,
            id: node.id(),
            members: Mutex::new(vec![Member { id: *node.id().as_bytes(), name: name.clone(), host: hosting, connected: true }]),
            name,
            guests: Mutex::default(),
            ended: AtomicBool::new(false),
            hosting,
            udp,
            links: Mutex::default(),
            announced: Mutex::default(),
            announcements: Notify::new(),
            inbox: AtomicU16::new(0),
            events: Mutex::default(),
        });
        let mut tasks = JoinSet::new();
        tasks.spawn(engine_datagrams(shared.clone()));
        tasks.spawn(engine_connections(shared.clone(), tcp));
        Ok(Arc::new(Self { shared, port, node, tasks: Mutex::new(tasks) }))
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

    /// Everyone in the room, this player included, the host first. At a guest whose link is down, the others show as not connected.
    pub fn members(&self) -> Vec<Member> {
        if self.shared.hosting {
            return self.shared.roster();
        }
        let up = self.shared.links.lock().expect("links").values().any(|c| c.close_reason().is_none());
        let mut members = self.shared.members.lock().expect("members").clone();
        for member in members.iter_mut().filter(|m| m.id != *self.shared.id.as_bytes()) {
            member.connected &= up && !self.ended();
        }
        members
    }

    /// The host closed the room or turned this guest away: it will not come back.
    pub fn ended(&self) -> bool {
        self.shared.ended.load(Ordering::Relaxed)
    }

    pub fn close(&self) {
        if !self.shared.links.lock().expect("links").is_empty() || self.shared.hosting {
            self.shared.say(if self.shared.hosting { "closed the room".into() } else { "left the room".into() });
        }
        if self.shared.hosting {
            self.node.take_rooms(None);
        }
        self.tasks.lock().expect("tasks").abort_all();
        for (_, connection) in self.shared.links.lock().expect("links").drain() {
            connection.close(CLOSED.into(), b"room closed");
        }
    }
}

impl Drop for Room {
    fn drop(&mut self) {
        self.close();
    }
}

impl Shared {
    /// A line about the room for the game's log, kept for an engine that starts later.
    fn say(&self, line: String) {
        let mut line = line;
        while line.len() > LOG_MAX {
            line.pop();
        }
        {
            let mut events = self.events.lock().expect("events");
            if events.len() == LOG_KEPT {
                events.pop_front();
            }
            events.push_back(line.clone());
        }
        self.tell_engine(&line);
    }

    fn tell_engine(&self, line: &str) {
        let inbox = self.inbox.load(Ordering::Relaxed);
        if inbox != 0 {
            let mut out = header(LOG, Ipv4Addr::UNSPECIFIED, 0, 0).to_vec();
            out.extend_from_slice(line.as_bytes());
            let _ = self.udp.try_send_to(&out, (Ipv4Addr::LOCALHOST, inbox).into());
        }
    }

    /// Who is at the other end of a link, for the log.
    fn who(&self, address: Ipv4Addr) -> String {
        if !self.hosting {
            return "the host".into();
        }
        match self.guests.lock().expect("guests").get(&address) {
            Some(guest) if !guest.name.is_empty() => format!("{} ({address})", guest.name),
            _ => address.to_string(),
        }
    }

    /// The room as it is, at the host: the host, then the guests it has or keeps.
    fn roster(&self) -> Vec<Member> {
        let links = self.links.lock().expect("links");
        let guests = self.guests.lock().expect("guests");
        let mut members = vec![Member { id: *self.id.as_bytes(), name: self.name.clone(), host: true, connected: true }];
        let mut others: Vec<_> = guests
            .iter()
            .map(|(address, g)| Member {
                id: *g.id.as_bytes(),
                name: g.name.clone(),
                host: false,
                connected: links.get(address).is_some_and(|c| c.close_reason().is_none()),
            })
            .collect();
        others.sort_by(|a, b| a.name.cmp(&b.name).then(a.id.cmp(&b.id)));
        members.extend(others);
        members
    }

    /// Tells every guest who is in the room (the host only).
    fn publish(&self) {
        if !self.hosting {
            return;
        }
        let roster = self.roster();
        *self.members.lock().expect("members") = roster.clone();
        let message = Control::Roster(roster);
        for connection in self.links.lock().expect("links").values().filter(|c| c.close_reason().is_none()) {
            send_control(connection.clone(), &message);
        }
    }

    fn control(&self, address: Ipv4Addr, message: Control) {
        match message {
            Control::Hello { name } if self.hosting => {
                let name: String = name.trim().chars().take(32).collect();
                let back = self.guests.lock().expect("guests").get_mut(&address).map(|guest| {
                    let back = !guest.name.is_empty();
                    guest.name = name.clone();
                    back
                });
                if let Some(back) = back {
                    self.say(format!("{name} {} ({address})", if back { "is back" } else { "joined" }));
                }
                self.publish();
            }
            Control::Roster(members) if !self.hosting => *self.members.lock().expect("members") = members,
            _ => {}
        }
    }

    /// Where a frame goes next, besides the engine here.
    fn next(&self, to: Ipv4Addr, came_from: Option<Ipv4Addr>) -> Vec<Connection> {
        let links = self.links.lock().expect("links");
        if !self.hosting {
            return if came_from.is_none() { links.values().cloned().collect() } else { Vec::new() };
        }
        if broadcast(to) {
            return links.iter().filter(|(a, _)| Some(**a) != came_from).map(|(_, c)| c.clone()).collect();
        }
        links.get(&to).filter(|_| Some(to) != came_from).cloned().into_iter().collect()
    }

    /// A datagram on the LAN, from the engine here (came_from None) or from another player.
    async fn datagram(&self, frame: Frame, payload: &[u8], came_from: Option<Ipv4Addr>) {
        if came_from.is_some() && (frame.to == self.me || broadcast(frame.to)) {
            let mut out = header(DATA, frame.from, frame.from_port, 0).to_vec();
            out.extend_from_slice(payload);
            let _ = self.udp.send_to(&out, (Ipv4Addr::LOCALHOST, frame.to_port)).await;
        }
        if frame.to == self.me {
            return;
        }
        let bytes = Bytes::from(frame.bytes(payload));
        for connection in self.next(frame.to, came_from) {
            if connection.max_datagram_size().is_some_and(|max| bytes.len() <= max) {
                let _ = connection.send_datagram(bytes.clone());
            } else {
                let bytes = bytes.clone();
                tokio::spawn(async move {
                    let Ok(mut stream) = connection.open_uni().await else {
                        return;
                    };
                    if stream.write_all(&[STREAM_FRAME]).await.is_ok() && stream.write_all(&bytes).await.is_ok() {
                        let _ = stream.finish();
                    }
                });
            }
        }
    }

    /// A connection on the LAN: to the engine here, or on to the player it is for.
    async fn open(&self, frame: Frame, came_from: Option<Ipv4Addr>) -> Option<Box<dyn Pipe>> {
        if frame.to == self.me {
            let inbox = self.inbox.load(Ordering::Relaxed);
            if inbox == 0 {
                return None;
            }
            let socket = TcpSocket::new_v4().ok()?;
            socket.bind((Ipv4Addr::LOCALHOST, 0).into()).ok()?;
            let port = socket.local_addr().ok()?.port();
            let notice = header(CONNECT, frame.from, frame.from_port, port);
            self.udp.send_to(&notice, (Ipv4Addr::LOCALHOST, inbox)).await.ok()?;
            let tcp = socket.connect((Ipv4Addr::LOCALHOST, frame.to_port).into()).await.ok()?;
            tcp.set_nodelay(true).ok()?;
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
                let frame = Frame { from: shared.me, to, from_port: from.port(), to_port };
                shared.datagram(frame, &buffer[HEADER..size], None).await;
            }
            CONNECT => {
                shared.announced.lock().expect("announced").insert(local_port, (to, to_port));
                shared.announcements.notify_waiters();
            }
            HELLO => {
                shared.inbox.store(from.port(), Ordering::Relaxed);
                let events: Vec<String> = shared.events.lock().expect("events").iter().cloned().collect();
                for line in events {
                    shared.tell_engine(&line);
                }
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
            let frame = Frame { from: shared.me, to, from_port: from.port(), to_port };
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
        if shared.hosting { Frame { from: address, ..frame } } else { frame }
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
                let Ok(bytes) = stream.read_to_end(1 + FRAME + MAX_DATAGRAM).await else {
                    return;
                };
                match bytes.split_first() {
                    Some((&STREAM_FRAME, rest)) => {
                        let Some((frame, payload)) = Frame::read(rest) else {
                            return;
                        };
                        let frame = if shared.hosting { Frame { from: address, ..frame } } else { frame };
                        shared.datagram(frame, payload, Some(address)).await;
                    }
                    Some((&STREAM_CONTROL, rest)) if rest.len() <= MAX_CONTROL => {
                        if let Ok(message) = postcard::from_bytes(rest) {
                            shared.control(address, message);
                        }
                    }
                    _ => {}
                }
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
                let frame = if shared.hosting { Frame { from: address, ..frame } } else { frame };
                let Some(mut other) = shared.open(frame, Some(address)).await else {
                    return;
                };
                let mut stream = tokio::io::join(recv, send);
                let _ = tokio::io::copy_bidirectional(&mut stream, &mut other).await;
            });
        }
    };
    let paths = async {
        let mut paths = connection.paths_stream();
        let mut last = None;
        while let Some(list) = paths.next().await {
            let relay = list.iter().find(|p| p.is_selected()).map(|p| p.is_relay());
            if relay.is_some() && relay != last {
                last = relay;
                let how = if relay == Some(true) { "through a relay" } else { "direct" };
                shared.say(format!("path to {}: {how}", shared.who(address)));
            }
        }
    };
    tokio::join!(datagrams, streams, connections, paths);
    let mut links = shared.links.lock().expect("links");
    if links.get(&address).is_some_and(|c| c.stable_id() == connection.stable_id()) {
        links.remove(&address);
    }
}

fn send_control(connection: Connection, message: &Control) {
    let Ok(bytes) = postcard::to_stdvec(message) else { return };
    tokio::spawn(async move {
        let Ok(mut stream) = connection.open_uni().await else {
            return;
        };
        if stream.write_all(&[STREAM_CONTROL]).await.is_ok() && stream.write_all(&bytes).await.is_ok() {
            let _ = stream.finish();
        }
    });
}

/// The host closed the room or refused this guest: no point dialling again.
fn on_purpose(connection: &Connection) -> bool {
    matches!(connection.close_reason(), Some(ConnectionError::ApplicationClosed(close))
        if [u64::from(CLOSED), u64::from(TAKEN)].contains(&close.error_code.into_inner()))
}

/// A guest's side of the room: its link to the host, and a new one each time it drops, until the host closes the room.
async fn guest(shared: Arc<Shared>, node: Arc<Node>, host: EndpointAddr, address: Ipv4Addr, mut connection: Connection) {
    loop {
        shared.links.lock().expect("links").insert(address, connection.clone());
        send_control(connection.clone(), &Control::Hello { name: shared.name.clone() });
        link(shared.clone(), address, connection.clone()).await;
        let reason = connection.close_reason().map(|r| r.to_string()).unwrap_or_default();
        if on_purpose(&connection) {
            shared.say(format!("the room ended: {reason}"));
            shared.ended.store(true, Ordering::Relaxed);
            return;
        }
        shared.say(format!("lost the link to the host ({reason}), reconnecting"));
        let mut wait = RETRY_FIRST;
        let lost = Instant::now();
        connection = loop {
            tokio::time::sleep(wait).await;
            match node.connect_room(host.clone()).await {
                Ok(connection) => break connection,
                Err(_) => wait = (wait * 2).min(RETRY_MOST),
            }
        };
        shared.say(format!("back in the room after {:.1} s", lost.elapsed().as_secs_f32()));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frames_read_back() {
        let frame = Frame { from: Ipv4Addr::new(10, 13, 1, 2), to: BROADCAST, from_port: 11452, to_port: 11452 };
        let bytes = frame.bytes(b"scan");
        assert_eq!(Frame::read(&bytes), Some((frame, &b"scan"[..])));
        assert_eq!(Frame::read(&bytes[..11]), None);
    }

    #[test]
    fn headers_match_the_engine() {
        let bytes = header(CONNECT, Ipv4Addr::new(10, 13, 0, 2), 0x2cbc, 0x1234);
        assert_eq!(bytes, [b'N', b'V', 1, 0, 10, 13, 0, 2, 0x2c, 0xbc, 0x12, 0x34]);
        assert_eq!(read_header(&bytes), Some((CONNECT, Ipv4Addr::new(10, 13, 0, 2), 0x2cbc, 0x1234)));
    }

    use crate::{Identity, Relays, Settings};

    async fn node() -> Arc<Node> {
        Node::start(&Identity::generate(), &Settings { relays: Relays::None, dht: false }).await.unwrap()
    }

    async fn until(what: &str, mut done: impl FnMut() -> bool) {
        let deadline = Instant::now() + Duration::from_secs(20);
        while !done() {
            assert!(Instant::now() < deadline, "timed out waiting: {what}");
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    }

    fn seen(room: &Room) -> Vec<(String, bool, bool)> {
        room.members().into_iter().map(|m| (m.name, m.host, m.connected)).collect()
    }

    fn everyone(connected: bool) -> Vec<(String, bool, bool)> {
        vec![("Mio".into(), true, true), ("Kaito".into(), false, connected)]
    }

    #[tokio::test]
    async fn everyone_sees_who_is_in_the_room() {
        let (host_node, guest_node) = (node().await, node().await);
        let host = Room::host(host_node.clone(), "Mio".into()).await.unwrap();
        let guest = Room::join(guest_node, host_node.addr(), "  Kaito ".into()).await.unwrap();
        until("the roster at the host", || seen(&host) == everyone(true)).await;
        until("the roster at the guest", || seen(&guest) == everyone(true)).await;
    }

    #[tokio::test]
    async fn a_guest_comes_back_after_its_link_is_cut() {
        let (host_node, guest_node) = (node().await, node().await);
        let host = Room::host(host_node.clone(), "Mio".into()).await.unwrap();
        let guest = Room::join(guest_node.clone(), host_node.addr(), "Kaito".into()).await.unwrap();
        until("the guest joined", || seen(&host) == everyone(true)).await;

        let cut = host.shared.links.lock().unwrap().values().next().cloned().unwrap();
        cut.close(2u32.into(), b"cut");
        until("a new link", || {
            let links = host.shared.links.lock().unwrap();
            links.values().any(|c| c.stable_id() != cut.stable_id() && c.close_reason().is_none())
        })
        .await;
        until("the guest is back in the roster", || seen(&host) == everyone(true) && seen(&guest) == everyone(true)).await;
        assert!(!guest.ended());
        assert_eq!(guest.address(), lan_address(&guest_node.id()), "the same address on the LAN");

        // and the LAN carries datagrams again: the guest's engine to the host's
        let at_host = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let at_guest = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let mut out = header(DATA, host.address(), at_host.local_addr().unwrap().port(), 0).to_vec();
        out.extend_from_slice(b"again");
        let mut buffer = [0; 64];
        let got = tokio::time::timeout(Duration::from_secs(10), async {
            loop {
                at_guest.send_to(&out, (Ipv4Addr::LOCALHOST, guest.port())).await.unwrap();
                if let Ok(Ok((size, _))) = tokio::time::timeout(Duration::from_millis(200), at_host.recv_from(&mut buffer)).await {
                    return size;
                }
            }
        })
        .await
        .expect("a datagram after the reconnect");
        assert_eq!(&buffer[HEADER..got], b"again");
        assert_eq!(read_header(&buffer[..got]).map(|h| h.1), Some(guest.address()));
    }

    #[tokio::test]
    async fn the_host_keeps_the_place_of_a_guest_who_dropped() {
        let (host_node, guest_node) = (node().await, node().await);
        let host = Room::host(host_node.clone(), "Mio".into()).await.unwrap();
        let guest = Room::join(guest_node.clone(), host_node.addr(), "Kaito".into()).await.unwrap();
        until("the guest joined", || seen(&host) == everyone(true)).await;
        guest.tasks.lock().unwrap().abort_all();
        guest_node.close().await;
        until("the guest shows as away, still in the room", || seen(&host) == everyone(false)).await;
    }

    #[tokio::test]
    async fn a_closed_room_ends_for_its_guests() {
        let (host_node, guest_node) = (node().await, node().await);
        let host = Room::host(host_node.clone(), "Mio".into()).await.unwrap();
        let guest = Room::join(guest_node, host_node.addr(), "Kaito".into()).await.unwrap();
        until("the guest joined", || seen(&guest) == everyone(true)).await;
        host.close();
        until("the room ended", || guest.ended()).await;
        assert_eq!(seen(&guest)[0], ("Mio".into(), true, false));
    }

    /// The lines an engine's inbox hears, read until one contains `want`.
    async fn hear(inbox: &UdpSocket, want: &str, heard: &mut Vec<String>) {
        let mut buffer = [0; 1024];
        let deadline = Instant::now() + Duration::from_secs(20);
        while !heard.iter().any(|l| l.contains(want)) {
            assert!(Instant::now() < deadline, "never heard {want:?}, only {heard:?}");
            if let Ok(Ok((size, _))) = tokio::time::timeout(Duration::from_millis(200), inbox.recv_from(&mut buffer)).await {
                if read_header(&buffer[..size]).map(|h| h.0) == Some(LOG) {
                    heard.push(String::from_utf8_lossy(&buffer[HEADER..size]).into_owned());
                }
            }
        }
    }

    #[tokio::test]
    async fn the_game_log_hears_about_the_room() {
        let (host_node, guest_node) = (node().await, node().await);
        let host = Room::host(host_node.clone(), "Mio".into()).await.unwrap();
        let guest = Room::join(guest_node, host_node.addr(), "Kaito".into()).await.unwrap();
        until("the guest joined", || seen(&host) == everyone(true)).await;

        // an engine that starts after the room hears what happened before, then what happens next
        let (at_host, at_guest) =
            (UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap(), UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap());
        for (inbox, room) in [(&at_host, &host), (&at_guest, &guest)] {
            let hello = header(HELLO, Ipv4Addr::UNSPECIFIED, 0, inbox.local_addr().unwrap().port());
            inbox.send_to(&hello, (Ipv4Addr::LOCALHOST, room.port())).await.unwrap();
        }
        let (mut host_lines, mut guest_lines) = (Vec::new(), Vec::new());
        hear(&at_host, "opened a room as", &mut host_lines).await;
        hear(&at_host, "Kaito joined", &mut host_lines).await;
        hear(&at_guest, "joined the room of", &mut guest_lines).await;

        let cut = host.shared.links.lock().unwrap().values().next().cloned().unwrap();
        cut.close(2u32.into(), b"cut");
        hear(&at_guest, "lost the link to the host", &mut guest_lines).await;
        hear(&at_guest, "back in the room", &mut guest_lines).await;
        hear(&at_host, "Kaito is back", &mut host_lines).await;
        let all = [host_lines, guest_lines].concat();
        assert!(all.iter().all(|l| !l.contains(&host_node.id().to_z32())), "no keys in the log: {all:?}");
    }
}

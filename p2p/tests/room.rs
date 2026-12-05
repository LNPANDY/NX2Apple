//! Rooms with fake engines: sockets on 127.0.0.1 that speak net_vlan.h's header to the room's port, as patch 9001 does.

use std::{net::Ipv4Addr, sync::Arc, time::Duration};

use nxp2p::{Identity, Node, Relays, Room, Settings, lan_address};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpSocket, UdpSocket},
    time::timeout,
};

const DATA: u8 = 0;
const CONNECT: u8 = 1;
const HELLO: u8 = 2;
/// Lines about the room for the game's log, which the inbox also gets.
const LOG: u8 = 3;

fn header(kind: u8, address: Ipv4Addr, port: u16, local_port: u16) -> Vec<u8> {
    let mut out = vec![b'N', b'V', kind, 0];
    out.extend_from_slice(&address.octets());
    out.extend_from_slice(&port.to_be_bytes());
    out.extend_from_slice(&local_port.to_be_bytes());
    out
}

fn read(bytes: &[u8]) -> (u8, Ipv4Addr, u16) {
    assert_eq!(&bytes[..2], b"NV");
    (bytes[2], Ipv4Addr::new(bytes[4], bytes[5], bytes[6], bytes[7]), u16::from_be_bytes([bytes[8], bytes[9]]))
}

async fn node() -> Arc<Node> {
    Node::start(&Identity::generate(), &Settings { relays: Relays::None, dht: false }).await.unwrap()
}

async fn room(players: usize) -> (Arc<Room>, Vec<Arc<Room>>) {
    let host = node().await;
    let room = Room::host(host.clone(), "Host".into()).await.unwrap();
    let mut guests = Vec::new();
    for _ in 1..players {
        guests.push(Room::join(node().await, host.addr(), format!("Guest {}", guests.len() + 1)).await.unwrap());
    }
    timeout(Duration::from_secs(10), async {
        while room.members().iter().filter(|m| m.connected).count() < players {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("everyone joined");
    (room, guests)
}

/// The engine's socket on the LAN: sends through the room's port, keeps sending until the other side answers.
struct Engine {
    socket: UdpSocket,
    room: u16,
}

impl Engine {
    async fn new(room: &Room) -> Self {
        Self { socket: UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap(), room: room.port() }
    }

    fn port(&self) -> u16 {
        self.socket.local_addr().unwrap().port()
    }

    async fn send(&self, to: Ipv4Addr, port: u16, payload: &[u8]) {
        let mut out = header(DATA, to, port, self.port());
        out.extend_from_slice(payload);
        self.socket.send_to(&out, (Ipv4Addr::LOCALHOST, self.room)).await.unwrap();
    }

    async fn receive(&self) -> (Ipv4Addr, u16, Vec<u8>) {
        let mut buffer = vec![0; 70000];
        let (size, from) = timeout(Duration::from_secs(10), self.socket.recv_from(&mut buffer)).await.expect("a datagram").unwrap();
        assert_eq!(from.port(), self.room, "datagrams come from the room's port");
        let (kind, address, port) = read(&buffer[..size]);
        assert_eq!(kind, DATA);
        (address, port, buffer[12..size].to_vec())
    }
}

#[tokio::test]
async fn datagrams_cross_a_room() {
    let (host, guests) = room(2).await;
    let guest = &guests[0];
    let (at_host, at_guest) = (Engine::new(&host).await, Engine::new(guest).await);

    at_guest.send(Ipv4Addr::BROADCAST, at_host.port(), b"scan").await;
    assert_eq!(at_host.receive().await, (guest.address(), at_guest.port(), b"scan".to_vec()));

    at_host.send(guest.address(), at_guest.port(), b"here").await;
    assert_eq!(at_guest.receive().await, (host.address(), at_host.port(), b"here".to_vec()));

    let big = vec![7; 20000];
    at_guest.send(host.address(), at_host.port(), &big).await;
    assert_eq!(at_host.receive().await, (guest.address(), at_guest.port(), big));
}

#[tokio::test]
async fn the_host_forwards_between_guests() {
    let (host, guests) = room(3).await;
    let (one, two) = (Engine::new(&guests[0]).await, Engine::new(&guests[1]).await);
    one.send(guests[1].address(), two.port(), b"hello").await;
    assert_eq!(two.receive().await, (guests[0].address(), one.port(), b"hello".to_vec()));

    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
    let listening = listener.local_addr().unwrap().port();
    let inbox = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
    let hello = header(HELLO, Ipv4Addr::UNSPECIFIED, 0, inbox.local_addr().unwrap().port());
    inbox.send_to(&hello, (Ipv4Addr::LOCALHOST, guests[1].port())).await.unwrap();
    let tcp = TcpSocket::new_v4().unwrap();
    tcp.bind((Ipv4Addr::LOCALHOST, 0).into()).unwrap();
    let from = tcp.local_addr().unwrap().port();
    one.socket.send_to(&header(CONNECT, guests[1].address(), listening, from), (Ipv4Addr::LOCALHOST, guests[0].port())).await.unwrap();
    let mut out = tcp.connect((Ipv4Addr::LOCALHOST, guests[0].port()).into()).await.unwrap();

    let mut notice = [0; 512];
    let (size, relay) = loop {
        let (size, relay) = timeout(Duration::from_secs(10), inbox.recv_from(&mut notice)).await.expect("a notice").unwrap();
        if notice[2] != LOG {
            break (size, relay);
        }
    };
    assert_eq!((size, relay.port()), (12, guests[1].port()), "the room names the connection in the inbox first");
    assert_eq!(read(&notice), (CONNECT, guests[0].address(), from));
    let (mut inbound, peer) = timeout(Duration::from_secs(10), listener.accept()).await.expect("a connection").unwrap();
    assert_eq!(peer.port(), u16::from_be_bytes([notice[10], notice[11]]), "from the port the notice named");

    out.write_all(b"ping").await.unwrap();
    let mut got = [0; 4];
    inbound.read_exact(&mut got).await.unwrap();
    assert_eq!(&got, b"ping");
    inbound.write_all(b"pong").await.unwrap();
    out.read_exact(&mut got).await.unwrap();
    assert_eq!(&got, b"pong");
    drop(host);
}

#[test]
fn an_address_comes_from_the_key() {
    let id = Identity::generate().id();
    let address = lan_address(&id);
    assert_eq!(address, lan_address(&id));
    assert_eq!(address.octets()[..2], [10, 13]);
    assert!(!matches!(address.octets()[3], 0 | 255));
}

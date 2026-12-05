use nxp2p::{Identity, Node, Relays, Settings, friend_code, read_invite};

fn local() -> Settings {
    Settings { relays: Relays::None, dht: false }
}

#[test]
fn an_identity_survives_its_bytes() {
    let player = Identity::generate();
    let again = Identity::from_bytes(&player.to_bytes());
    assert_eq!(again.id(), player.id());
    assert_eq!(again.friend_code(), player.friend_code());
}

#[test]
fn a_friend_code_is_twelve_digits_in_three_groups() {
    let code = Identity::generate().friend_code();
    let groups: Vec<_> = code.split('-').collect();
    assert_eq!(groups.len(), 3, "{code}");
    assert!(groups.iter().all(|g| g.len() == 4 && g.bytes().all(|b| b.is_ascii_digit())), "{code}");
}

#[test]
fn an_invite_gives_back_the_key() {
    let player = Identity::generate();
    assert_eq!(read_invite(&player.invite()), Some(player.id()));
    assert_eq!(read_invite(&format!("  {}\n", player.invite())), Some(player.id()));
    assert_eq!(read_invite("nx2a-online://friend/not-a-key"), None);
    assert_eq!(read_invite(&player.id().to_z32()), None);
    assert_eq!(friend_code(&player.id()), player.friend_code());
}

#[test]
fn a_relay_must_be_an_address() {
    let settings = Settings { relays: Relays::Own(vec!["not a url".into()]), dht: false };
    let started = tokio::runtime::Runtime::new().unwrap().block_on(Node::start(&Identity::generate(), &settings));
    assert!(matches!(started, Err(nxp2p::Error::Relay(url)) if url == "not a url"));
}

#[tokio::test]
async fn two_players_talk_directly() {
    let host = Node::start(&Identity::generate(), &local()).await.unwrap();
    let guest = Node::start(&Identity::generate(), &local()).await.unwrap();

    let addr = host.addr();
    let guest_id = guest.id();
    let accepted = tokio::spawn(async move {
        let connection = host.accept().await.unwrap().unwrap();
        assert_eq!(connection.remote_id(), guest_id);
        let datagram = connection.read_datagram().await.unwrap();
        let (mut send, mut recv) = connection.accept_bi().await.unwrap();
        let line = recv.read_to_end(64).await.unwrap();
        send.write_all(&[datagram.as_ref(), &line].concat()).await.unwrap();
        send.finish().unwrap();
        connection.closed().await;
        host.close().await;
    });

    let connection = guest.connect(addr).await.unwrap();
    connection.send_datagram(b"ping ".to_vec().into()).unwrap();
    let (mut send, mut recv) = connection.open_bi().await.unwrap();
    send.write_all(b"hello").await.unwrap();
    send.finish().unwrap();
    assert_eq!(recv.read_to_end(64).await.unwrap(), b"ping hello");
    connection.close(0u32.into(), b"done");
    accepted.await.unwrap();
    guest.close().await;
}

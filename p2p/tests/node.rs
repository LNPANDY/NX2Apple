use nxp2p::{Identity, Message, Node, Presence, Relays, Settings, friend_code, read_invite};

fn local() -> Settings {
    Settings {
        relays: Relays::None,
        dht: false,
    }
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
    assert!(
        groups
            .iter()
            .all(|g| g.len() == 4 && g.bytes().all(|b| b.is_ascii_digit())),
        "{code}"
    );
}

#[test]
fn an_invite_gives_back_the_key() {
    let player = Identity::generate();
    assert_eq!(read_invite(&player.invite()), Some(player.id()));
    assert_eq!(
        read_invite(&format!("  {}\n", player.invite())),
        Some(player.id())
    );
    assert_eq!(read_invite("nx2a-online://friend/not-a-key"), None);
    assert_eq!(read_invite(&player.id().to_z32()), None);
    assert_eq!(friend_code(&player.id()), player.friend_code());
}

#[test]
fn a_relay_must_be_an_address() {
    let settings = Settings {
        relays: Relays::Own(vec!["not a url".into()]),
        dht: false,
    };
    let started = tokio::runtime::Runtime::new()
        .unwrap()
        .block_on(Node::start(&Identity::generate(), &settings));
    assert!(matches!(started, Err(nxp2p::Error::Relay(url)) if url == "not a url"));
}

#[tokio::test]
async fn friends_send_each_other_messages() {
    let (sakura_id, haru_id) = (Identity::generate(), Identity::generate());
    let sakura = Node::start(&sakura_id, &local()).await.unwrap();
    let haru = Node::start(&haru_id, &local()).await.unwrap();

    sakura
        .send(
            haru.addr(),
            &Message::Request {
                name: "Sakura".into(),
            },
        )
        .await
        .unwrap();
    assert_eq!(
        haru.next_message().await,
        Some((
            sakura.id(),
            Message::Request {
                name: "Sakura".into()
            }
        ))
    );

    haru.send(
        sakura.addr(),
        &Message::Accept {
            name: "Haru".into(),
        },
    )
    .await
    .unwrap();
    assert_eq!(
        sakura.next_message().await,
        Some((
            haru.id(),
            Message::Accept {
                name: "Haru".into()
            }
        ))
    );

    let playing = Message::Presence(Presence::Playing {
        title_id: 0x0100_0000_0000_1000,
        game: "Kart".into(),
    });
    sakura.send(haru.addr(), &playing).await.unwrap();
    sakura
        .send(haru.addr(), &Message::Presence(Presence::Offline))
        .await
        .unwrap();
    assert_eq!(haru.next_message().await, Some((sakura.id(), playing)));
    assert_eq!(
        haru.next_message().await,
        Some((sakura.id(), Message::Presence(Presence::Offline)))
    );

    sakura.close().await;
    haru.close().await;
}

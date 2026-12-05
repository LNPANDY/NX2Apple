use n0_mainline::Testnet;
use nxp2p::{Identity, RecordKey, Records};

#[tokio::test]
async fn a_room_is_found_by_its_game_and_passphrase_only() {
    let testnet = Testnet::new(5).await.unwrap();
    let host = Records::with_bootstrap(&testnet.bootstrap).unwrap();
    let guest = Records::with_bootstrap(&testnet.bootstrap).unwrap();
    let player = Identity::generate();

    host.open_room(
        &RecordKey::room(0x0100_0000_0000_1000, "Blue Shell"),
        player.id(),
    )
    .await
    .unwrap();

    assert_eq!(
        guest
            .find_room(&RecordKey::room(0x0100_0000_0000_1000, "  blue   shell "))
            .await,
        Some(player.id())
    );
    assert_eq!(
        guest
            .find_room(&RecordKey::room(0x0100_0000_0000_1000, "red shell"))
            .await,
        None
    );
    assert_eq!(
        guest
            .find_room(&RecordKey::room(0x0100_0000_0000_2000, "blue shell"))
            .await,
        None
    );
}

#[tokio::test]
async fn the_newest_record_wins() {
    let testnet = Testnet::new(5).await.unwrap();
    let records = Records::with_bootstrap(&testnet.bootstrap).unwrap();
    let room = RecordKey::room(1, "again");
    let (first, second) = (Identity::generate(), Identity::generate());

    records.open_room(&room, first.id()).await.unwrap();
    records.open_room(&room, second.id()).await.unwrap();

    assert_eq!(records.find_room(&room).await, Some(second.id()));
}

#[tokio::test]
async fn a_letter_waits_for_its_reader_only() {
    let testnet = Testnet::new(5).await.unwrap();
    let records = Records::with_bootstrap(&testnet.bootstrap).unwrap();
    let (sender, reader, other) = (
        Identity::generate(),
        Identity::generate(),
        Identity::generate(),
    );

    records
        .post(&sender, reader.id(), b"friend request")
        .await
        .unwrap();

    let letters = records.collect(&reader).await;
    assert_eq!(
        letters,
        vec![nxp2p::Letter {
            from: sender.id(),
            body: b"friend request".to_vec()
        }]
    );
    assert!(records.collect(&other).await.is_empty());
    assert!(records.collect(&sender).await.is_empty());
}

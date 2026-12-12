use peer_notes_core::{hash_file, init, offer, pair, send, serve};
use std::{
    net::{SocketAddr, TcpListener},
    path::Path,
    time::Duration,
};

fn free_port() -> SocketAddr {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.local_addr().unwrap()
}

#[tokio::test]
async fn paired_peers_transfer_and_reject_untrusted_peer() {
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    let stranger = tempfile::tempdir().unwrap();
    init(a.path()).unwrap();
    init(b.path()).unwrap();
    init(stranger.path()).unwrap();
    let addr = free_port();
    let a_addr = free_port();
    let a_offer = offer(a.path(), "A", &a_addr.to_string()).unwrap();
    let b_offer = offer(b.path(), "B", &addr.to_string()).unwrap();
    let b_peer = pair(a.path(), &b_offer).unwrap();
    pair(b.path(), &a_offer).unwrap();
    let source = a.path().join("lecture.txt");
    tokio::fs::write(&source, b"offline notes\n").await.unwrap();
    let b_dir = b.path().to_path_buf();
    let server = tokio::spawn(async move { serve(&b_dir, addr, false).await });
    tokio::time::sleep(Duration::from_millis(100)).await;
    let digest = send(a.path(), &b_peer.fingerprint, &source, None)
        .await
        .unwrap();
    assert_eq!(
        digest,
        hash_file(&b.path().join("inbox/lecture.txt"))
            .await
            .unwrap()
    );
    // Duplicate delivery is idempotent and never overwrites an existing file.
    send(a.path(), &b_peer.fingerprint, &source, None)
        .await
        .unwrap();
    let stranger_peer = pair(stranger.path(), &b_offer).unwrap();
    assert!(
        send(stranger.path(), &stranger_peer.fingerprint, &source, None)
            .await
            .is_err()
    );
    assert!(Path::new(&b.path().join("inbox/lecture.txt")).exists());
    server.abort();
}

#[tokio::test]
async fn sender_retries_after_server_appears() {
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    init(a.path()).unwrap();
    init(b.path()).unwrap();
    let addr = free_port();
    let b_peer = pair(a.path(), &offer(b.path(), "B", &addr.to_string()).unwrap()).unwrap();
    pair(
        b.path(),
        &offer(a.path(), "A", &free_port().to_string()).unwrap(),
    )
    .unwrap();
    let source = a.path().join("retry.txt");
    tokio::fs::write(&source, b"resume after disconnect")
        .await
        .unwrap();
    let a_dir = a.path().to_path_buf();
    let fp = b_peer.fingerprint;
    let transfer = tokio::spawn(async move { send(&a_dir, &fp, &source, None).await });
    tokio::time::sleep(Duration::from_millis(150)).await;
    let b_dir = b.path().to_path_buf();
    let server = tokio::spawn(async move { serve(&b_dir, addr, false).await });
    transfer.await.unwrap().unwrap();
    assert!(b.path().join("inbox/retry.txt").exists());
    server.abort();
}

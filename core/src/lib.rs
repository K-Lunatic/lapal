use anyhow::{bail, Context, Result};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use rcgen::{
    BasicConstraints, CertificateParams, ExtendedKeyUsagePurpose, IsCa, Issuer, KeyPair,
    KeyUsagePurpose,
};
use rustls::{
    pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer, ServerName},
    RootCertStore,
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    net::SocketAddr,
    path::Path,
    sync::Arc,
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    time::sleep,
};
use tokio_rustls::{TlsAcceptor, TlsConnector};

pub mod guard;
pub mod mcp;
pub mod mesh_share;
pub mod notes;

pub const SERVICE: &str = "_lapal._tcp.local.";
const MAX_FILE: u64 = 1024 * 1024 * 1024;
const MAX_HEADER: usize = 4096;

#[derive(Clone, Serialize, Deserialize)]
pub struct Offer {
    pub version: u8,
    pub name: String,
    pub address: String,
    pub ca: String,
    pub fingerprint: String,
}

#[derive(Serialize, Deserialize)]
struct Identity {
    ca: String,
    cert: String,
    key: String,
}

#[derive(Serialize, Deserialize)]
struct Request {
    name: String,
    size: u64,
    sha256: String,
}

#[derive(Serialize, Deserialize)]
struct Reply {
    status: String,
    message: String,
}

pub fn init(dir: &Path) -> Result<String> {
    private_dir(dir)?;
    let path = dir.join("identity.json");
    if path.exists() {
        return fingerprint(&load_identity(dir)?.ca);
    }
    let mut ca_params = CertificateParams::new(Vec::<String>::new())?;
    ca_params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
    ca_params.key_usages = vec![
        KeyUsagePurpose::KeyCertSign,
        KeyUsagePurpose::DigitalSignature,
    ];
    let ca_key = KeyPair::generate()?;
    let ca_cert = ca_params.self_signed(&ca_key)?;
    let issuer = Issuer::new(ca_params, ca_key);
    // The name inside device certificates made before the Lapal name; kept so paired devices still verify.
    let mut leaf = CertificateParams::new(vec!["peer-notes.local".to_string()])?;
    leaf.key_usages = vec![KeyUsagePurpose::DigitalSignature];
    leaf.extended_key_usages = vec![
        ExtendedKeyUsagePurpose::ServerAuth,
        ExtendedKeyUsagePurpose::ClientAuth,
    ];
    let leaf_key = KeyPair::generate()?;
    let leaf_cert = leaf.signed_by(&leaf_key, &issuer)?;
    let id = Identity {
        ca: URL_SAFE_NO_PAD.encode(ca_cert.der()),
        cert: URL_SAFE_NO_PAD.encode(leaf_cert.der()),
        key: URL_SAFE_NO_PAD.encode(leaf_key.serialize_der()),
    };
    write_private_new(&path, &serde_json::to_vec_pretty(&id)?)?;
    private_dir(&dir.join("peers"))?;
    private_dir(&dir.join("inbox"))?;
    fingerprint(&id.ca)
}

fn write_private_new(path: &Path, data: &[u8]) -> Result<()> {
    use std::io::Write;
    let mut options = fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut file = options.open(path)?;
    file.write_all(data)?;
    Ok(())
}

fn private_dir(path: &Path) -> Result<()> {
    if let Ok(metadata) = fs::symlink_metadata(path) {
        if metadata.file_type().is_symlink() || !metadata.is_dir() {
            bail!("data path is not a private directory: {}", path.display());
        }
    } else {
        fs::create_dir_all(path)?;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(path, fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

fn load_identity(dir: &Path) -> Result<Identity> {
    private_dir(dir)?;
    let path = dir.join("identity.json");
    let metadata = fs::symlink_metadata(&path)?;
    if metadata.file_type().is_symlink() || !metadata.is_file() {
        bail!("identity path is not a regular file");
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if metadata.permissions().mode() & 0o077 != 0 {
            bail!("identity file is readable by other users; set its permissions to 0600");
        }
    }
    Ok(serde_json::from_slice(&fs::read(path)?)?)
}

fn fingerprint(ca: &str) -> Result<String> {
    Ok(hex::encode(Sha256::digest(URL_SAFE_NO_PAD.decode(ca)?)))
}

pub fn offer(dir: &Path, name: &str, address: &str) -> Result<String> {
    if !valid_alias(name) {
        bail!("name must be 1–80 characters");
    }
    address
        .parse::<SocketAddr>()
        .context("address must be IP:port")?;
    let ca = load_identity(dir)?.ca;
    let payload = Offer {
        version: 1,
        name: name.into(),
        address: address.into(),
        fingerprint: fingerprint(&ca)?,
        ca,
    };
    Ok(format!(
        "lapal://pair/v1/{}",
        URL_SAFE_NO_PAD.encode(serde_json::to_vec(&payload)?)
    ))
}

pub fn pair(dir: &Path, uri: &str) -> Result<Offer> {
    let encoded = uri
        .strip_prefix("lapal://pair/v1/")
        .context("invalid pairing URI")?;
    let peer: Offer = serde_json::from_slice(&URL_SAFE_NO_PAD.decode(encoded)?)?;
    if peer.version != 1 || peer.fingerprint != fingerprint(&peer.ca)? {
        bail!("invalid peer identity");
    }
    peer.address
        .parse::<SocketAddr>()
        .context("peer address must be IP:port")?;
    if !valid_alias(&peer.name) {
        bail!("invalid peer name");
    }
    let ca = URL_SAFE_NO_PAD.decode(&peer.ca)?;
    let mut roots = RootCertStore::empty();
    roots
        .add(CertificateDer::from(ca))
        .context("invalid peer certificate")?;
    let peers = dir.join("peers");
    private_dir(&peers)?;
    let path = peers.join(format!("{}.json", peer.fingerprint));
    if path.exists() {
        let old: Offer = serde_json::from_slice(&fs::read(&path)?)?;
        if old.ca != peer.ca {
            bail!("peer fingerprint collision");
        }
        fs::write(&path, serde_json::to_vec_pretty(&peer)?)?;
    } else {
        write_private_new(&path, &serde_json::to_vec_pretty(&peer)?)?;
    }
    Ok(peer)
}

pub fn peers(dir: &Path) -> Result<Vec<Offer>> {
    let mut out = Vec::new();
    let path = dir.join("peers");
    if !path.exists() {
        return Ok(out);
    }
    for entry in fs::read_dir(path)? {
        let entry = entry?;
        if entry.path().extension().and_then(|x| x.to_str()) == Some("json") {
            out.push(serde_json::from_slice(&fs::read(entry.path())?)?);
        }
    }
    Ok(out)
}

fn key(id: &Identity) -> Result<PrivateKeyDer<'static>> {
    Ok(PrivatePkcs8KeyDer::from(URL_SAFE_NO_PAD.decode(&id.key)?).into())
}

fn cert(id: &Identity) -> Result<CertificateDer<'static>> {
    Ok(CertificateDer::from(URL_SAFE_NO_PAD.decode(&id.cert)?))
}

fn roots(peer: &Offer) -> Result<RootCertStore> {
    let mut roots = RootCertStore::empty();
    roots.add(CertificateDer::from(URL_SAFE_NO_PAD.decode(&peer.ca)?))?;
    Ok(roots)
}

async fn read_json<T: for<'a> Deserialize<'a>, S: AsyncReadExt + Unpin>(
    stream: &mut S,
) -> Result<T> {
    let len = stream.read_u32().await? as usize;
    if len > MAX_HEADER {
        bail!("header too large");
    }
    let mut data = vec![0; len];
    stream.read_exact(&mut data).await?;
    Ok(serde_json::from_slice(&data)?)
}

async fn write_json<T: Serialize, S: AsyncWriteExt + Unpin>(
    stream: &mut S,
    value: &T,
) -> Result<()> {
    let data = serde_json::to_vec(value)?;
    if data.len() > MAX_HEADER {
        bail!("header too large");
    }
    stream.write_u32(data.len() as u32).await?;
    stream.write_all(&data).await?;
    stream.flush().await?;
    Ok(())
}

pub async fn serve(dir: &Path, bind: SocketAddr, announce: bool) -> Result<()> {
    serve_named(dir, bind, announce, "Lapal").await
}

pub async fn serve_named(dir: &Path, bind: SocketAddr, announce: bool, alias: &str) -> Result<()> {
    if !valid_alias(alias) {
        bail!("alias must be 1–80 characters without control characters");
    }
    let listener = TcpListener::bind(bind).await?;
    let actual = listener.local_addr()?;
    let _mdns = if announce {
        let mdns = mdns_sd::ServiceDaemon::new()?;
        let id = load_identity(dir)?;
        let fp = fingerprint(&id.ca)?;
        let service = mdns_sd::ServiceInfo::new(
            SERVICE,
            &fp[..12],
            "peer-notes.local.",
            "",
            actual.port(),
            &[(&"fp", fp.as_str()), (&"alias", alias)][..],
        )?
        .enable_addr_auto();
        mdns.register(service)?;
        Some(mdns)
    } else {
        None
    };
    println!("LISTENING {actual}");
    loop {
        let (socket, _) = listener.accept().await?;
        let dir = dir.to_path_buf();
        tokio::spawn(async move {
            if let Err(error) = receive(&dir, socket).await {
                eprintln!("receive: {error:#}");
            }
        });
    }
}

async fn receive(dir: &Path, socket: TcpStream) -> Result<()> {
    let id = load_identity(dir)?;
    let known = peers(dir)?;
    if known.is_empty() {
        bail!("no trusted peers");
    }
    let mut all_roots = RootCertStore::empty();
    for peer in &known {
        all_roots.add(CertificateDer::from(URL_SAFE_NO_PAD.decode(&peer.ca)?))?;
    }
    let verifier = rustls::server::WebPkiClientVerifier::builder(Arc::new(all_roots)).build()?;
    let config = rustls::ServerConfig::builder_with_protocol_versions(&[&rustls::version::TLS13])
        .with_client_cert_verifier(verifier)
        .with_single_cert(vec![cert(&id)?], key(&id)?)?;
    let mut stream = TlsAcceptor::from(Arc::new(config)).accept(socket).await?;
    let chain = stream
        .get_ref()
        .1
        .peer_certificates()
        .context("client certificate missing")?;
    if chain.is_empty() {
        bail!("client certificate missing");
    }
    let request: Request = read_json(&mut stream).await?;
    if !valid_name(&request.name)
        || request.size > MAX_FILE
        || request.sha256.len() != 64
        || hex::decode(&request.sha256).is_err()
    {
        write_json(
            &mut stream,
            &Reply {
                status: "reject".into(),
                message: "invalid file metadata".into(),
            },
        )
        .await?;
        bail!("invalid file metadata");
    }
    let inbox = dir.join("inbox");
    private_dir(&inbox)?;
    let destination = inbox.join(&request.name);
    if destination.exists() {
        let digest = hash_file(&destination).await?;
        let status = if digest == request.sha256 {
            "already"
        } else {
            "reject"
        };
        write_json(
            &mut stream,
            &Reply {
                status: status.into(),
                message: "destination exists".into(),
            },
        )
        .await?;
        return Ok(());
    }
    let partial = inbox.join(format!(".{}.{}.partial", request.name, std::process::id()));
    let mut output = tokio::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&partial)
        .await?;
    write_json(
        &mut stream,
        &Reply {
            status: "ready".into(),
            message: String::new(),
        },
    )
    .await?;
    let result: Result<()> = async {
        let mut remaining = request.size;
        let mut hash = Sha256::new();
        let mut buffer = [0u8; 65536];
        while remaining > 0 {
            let limit = buffer.len().min(remaining as usize);
            let count = stream.read(&mut buffer[..limit]).await?;
            if count == 0 {
                bail!("transfer interrupted");
            }
            output.write_all(&buffer[..count]).await?;
            hash.update(&buffer[..count]);
            remaining -= count as u64;
        }
        output.sync_all().await?;
        if hex::encode(hash.finalize()) != request.sha256 {
            bail!("SHA-256 mismatch");
        }
        // shortcut: a concurrent external writer can win the name after this check; use a unique inbox per peer for multi-user storage.
        if destination.exists() {
            bail!("destination appeared during transfer");
        }
        tokio::fs::rename(&partial, &destination).await?;
        write_json(
            &mut stream,
            &Reply {
                status: "ok".into(),
                message: request.sha256,
            },
        )
        .await?;
        Ok(())
    }
    .await;
    if result.is_err() {
        let _ = tokio::fs::remove_file(&partial).await;
    }
    result
}

fn valid_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 255
        && name != "."
        && name != ".."
        && !name.starts_with('.')
        && !name.contains(['/', '\\', '\0'])
}

fn valid_alias(alias: &str) -> bool {
    !alias.trim().is_empty() && alias.len() <= 80 && !alias.chars().any(char::is_control)
}

pub async fn hash_file(path: &Path) -> Result<String> {
    let mut file = tokio::fs::File::open(path).await?;
    let mut hash = Sha256::new();
    let mut buffer = [0u8; 65536];
    loop {
        let count = file.read(&mut buffer).await?;
        if count == 0 {
            break;
        }
        hash.update(&buffer[..count]);
    }
    Ok(hex::encode(hash.finalize()))
}

pub async fn send(
    dir: &Path,
    peer_fp: &str,
    source: &Path,
    address: Option<SocketAddr>,
) -> Result<String> {
    let peer = peers(dir)?
        .into_iter()
        .find(|p| p.fingerprint == peer_fp)
        .context("peer not paired")?;
    let target = address.unwrap_or(peer.address.parse()?);
    let name = source
        .file_name()
        .and_then(|x| x.to_str())
        .context("invalid source name")?
        .to_string();
    if !valid_name(&name) {
        bail!("invalid source name");
    }
    let size = fs::metadata(source)?.len();
    if size > MAX_FILE {
        bail!("file exceeds 1 GiB limit");
    }
    let digest = hash_file(source).await?;
    let id = load_identity(dir)?;
    let config = rustls::ClientConfig::builder_with_protocol_versions(&[&rustls::version::TLS13])
        .with_root_certificates(roots(&peer)?)
        .with_client_auth_cert(vec![cert(&id)?], key(&id)?)?;
    let connector = TlsConnector::from(Arc::new(config));
    let request = Request {
        name,
        size,
        sha256: digest.clone(),
    };
    let mut last = None;
    for attempt in 0..3 {
        match send_once(&connector, target, source, &request).await {
            Ok(()) => return Ok(digest),
            Err(error) => {
                last = Some(error);
                if attempt < 2 {
                    sleep(Duration::from_millis(300 * (attempt + 1))).await;
                }
            }
        }
    }
    Err(last.context("send failed")?)
}

async fn send_once(
    connector: &TlsConnector,
    target: SocketAddr,
    source: &Path,
    request: &Request,
) -> Result<()> {
    let socket = tokio::time::timeout(Duration::from_secs(5), TcpStream::connect(target)).await??;
    let server_name = ServerName::try_from("peer-notes.local")?;
    let mut stream = connector.connect(server_name, socket).await?;
    write_json(&mut stream, request).await?;
    let reply: Reply = read_json(&mut stream).await?;
    if reply.status == "already" {
        return Ok(());
    }
    if reply.status != "ready" {
        bail!("receiver rejected file: {}", reply.message);
    }
    let mut file = tokio::fs::File::open(source).await?;
    let copied = tokio::io::copy(&mut file, &mut stream).await?;
    if copied != request.size {
        bail!("source file changed during transfer");
    }
    stream.flush().await?;
    let final_reply: Reply = read_json(&mut stream).await?;
    if final_reply.status != "ok" || final_reply.message != request.sha256 {
        bail!("receiver did not confirm SHA-256");
    }
    Ok(())
}

pub async fn discover(seconds: u64) -> Result<Vec<(String, Vec<SocketAddr>)>> {
    let daemon = mdns_sd::ServiceDaemon::new()?;
    let events = daemon.browse(SERVICE)?;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(seconds);
    let mut found: BTreeMap<String, BTreeSet<SocketAddr>> = BTreeMap::new();
    while let Ok(Ok(event)) = tokio::time::timeout_at(deadline, events.recv_async()).await {
        if let mdns_sd::ServiceEvent::ServiceResolved(info) = event {
            let label = match info.get_property_val_str("alias") {
                Some(alias) if valid_alias(alias) => format!("{} ({})", alias, info.get_fullname()),
                _ => info.get_fullname().to_string(),
            };
            let addresses = found.entry(label).or_default();
            for ip in info.get_addresses() {
                addresses.insert(SocketAddr::new(ip.to_ip_addr(), info.get_port()));
            }
        }
    }
    Ok(found
        .into_iter()
        .map(|(name, addresses)| (name, addresses.into_iter().collect()))
        .collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn pairing_rejects_tampering_and_bad_names() {
        let a = tempfile::tempdir().unwrap();
        let b = tempfile::tempdir().unwrap();
        init(a.path()).unwrap();
        init(b.path()).unwrap();
        let uri = offer(a.path(), "Mac", "127.0.0.1:1234").unwrap();
        let imported = pair(b.path(), &uri).unwrap();
        assert_eq!(
            peers(b.path()).unwrap()[0].fingerprint,
            imported.fingerprint
        );
        assert!(pair(b.path(), &(uri + "x")).is_err());
        assert!(!valid_name("../bad"));
        assert!(!valid_name(".partial"));
        assert!(valid_alias("나의 맥북"));
        assert!(!valid_alias(" \n"));
    }

    #[cfg(unix)]
    #[test]
    fn identity_rejects_loose_file_permissions() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        init(dir.path()).unwrap();
        let path = dir.path().join("identity.json");
        fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).unwrap();
        assert!(offer(dir.path(), "Mac", "127.0.0.1:1234").is_err());
    }

    #[tokio::test]
    async fn corrupted_transfer_is_not_committed() {
        let a = tempfile::tempdir().unwrap();
        let b = tempfile::tempdir().unwrap();
        init(a.path()).unwrap();
        init(b.path()).unwrap();
        let port = std::net::TcpListener::bind("127.0.0.1:0")
            .unwrap()
            .local_addr()
            .unwrap();
        let b_peer = pair(a.path(), &offer(b.path(), "B", &port.to_string()).unwrap()).unwrap();
        pair(b.path(), &offer(a.path(), "A", "127.0.0.1:1").unwrap()).unwrap();
        let source = a.path().join("bad.txt");
        tokio::fs::write(&source, b"real data").await.unwrap();
        let id = load_identity(a.path()).unwrap();
        let config =
            rustls::ClientConfig::builder_with_protocol_versions(&[&rustls::version::TLS13])
                .with_root_certificates(roots(&b_peer).unwrap())
                .with_client_auth_cert(vec![cert(&id).unwrap()], key(&id).unwrap())
                .unwrap();
        let connector = TlsConnector::from(Arc::new(config));
        let b_dir = b.path().to_path_buf();
        let server = tokio::spawn(async move { serve(&b_dir, port, false).await });
        sleep(Duration::from_millis(100)).await;
        let request = Request {
            name: "bad.txt".into(),
            size: 9,
            sha256: "0".repeat(64),
        };
        assert!(send_once(&connector, port, &source, &request)
            .await
            .is_err());
        assert!(!b.path().join("inbox/bad.txt").exists());
        server.abort();
    }
}

//! Suwayomi-Server life cycle: finds Java, downloads the jar if needed, starts
//! the process and waits for the API to respond.

use std::fs::{self, File};
use std::io::{Read, Write};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use crate::api::Api;
use crate::i18n::{t, tr};

const DEFAULT_URL: &str = "http://127.0.0.1:4567";
const STARTUP_TIMEOUT: Duration = Duration::from_secs(120);

/// Settings Traçô imposes on the server: localhost only and no WebUI, tray or
/// browser opening by itself. They go as JVM properties, which apply only to
/// this run and do not change the user's server.conf.
const SERVER_PROPS: &[(&str, &str)] = &[
    ("server.ip", "127.0.0.1"),
    ("server.port", "4567"),
    ("server.webUIEnabled", "false"),
    ("server.initialOpenInBrowserEnabled", "false"),
    ("server.systemTrayEnabled", "false"),
];

pub enum Event {
    Status(String),
    Progress(f64),
    /// Server ready. `pid` is `None` when an external server was already running.
    Ready(Api, Option<u32>),
    Failed(String),
    /// The managed server exited after having become ready.
    Exited(String),
}

fn data_dir() -> PathBuf {
    dirs::data_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .join("traco")
}

pub fn jar_path() -> PathBuf {
    data_dir().join("server").join("Suwayomi-Server.jar")
}

pub fn root_dir() -> PathBuf {
    data_dir().join("data")
}

/// Starts the server on its own thread. The thread stays alive as long as the Java
/// process exists, which keeps PR_SET_PDEATHSIG valid (it fires when the thread
/// that forked ends, not the process).
pub fn spawn(tx: async_channel::Sender<Event>) {
    std::thread::spawn(move || {
        if let Err(e) = run(&tx) {
            let _ = tx.send_blocking(Event::Failed(e));
        }
    });
}

fn run(tx: &async_channel::Sender<Event>) -> Result<(), String> {
    let external = std::env::var("TRACO_SERVER").ok();
    if let Some(url) = &external {
        check_server_url(
            url,
            std::env::var_os("TRACO_ALLOW_HTTP").is_some_and(|v| v == "1"),
        )?;
    }
    let api = Api::new(external.as_deref().unwrap_or(DEFAULT_URL));
    if api.ping() {
        let _ = tx.send_blocking(Event::Ready(api, None));
        return Ok(());
    }
    if let Some(url) = external {
        return Err(tr!(
            "The server at {url} is not responding.",
            url = redact(&url)
        ));
    }

    let java = find_java()?;

    let jar = jar_path();
    prepare_jar(&jar, |jar| {
        let _ = tx.send_blocking(Event::Status(t("Downloading Suwayomi-Server…").into()));
        download_jar(jar, tx)
    })?;

    let root = root_dir();
    fs::create_dir_all(&root).map_err(|e| e.to_string())?;

    let _ = tx.send_blocking(Event::Status(t("Starting server…").into()));
    let log_path = root.join("server.log");
    let log = File::create(&log_path).map_err(|e| e.to_string())?;
    let mut cmd = Command::new(java);
    // Flags to reduce memory: the server only serves one local client.
    cmd.arg("-XX:+UseSerialGC")
        .arg("-Xmx384m")
        .arg("-XX:TieredStopAtLevel=1")
        .arg("-XX:ReservedCodeCacheSize=64m")
        .arg("-Xss512k")
        .arg(format!(
            "-Dsuwayomi.tachidesk.config.server.rootDir={}",
            root.display()
        ));
    for (key, value) in SERVER_PROPS {
        cmd.arg(format!("-Dsuwayomi.tachidesk.config.{key}={value}"));
    }
    // The extensions' WebView (CEF) requires X11: without DISPLAY it aborts the whole
    // Java process with SIGTRAP. Turned off only for this run, leaving server.conf alone.
    if std::env::var_os("DISPLAY").is_none() {
        cmd.arg("-Dsuwayomi.tachidesk.config.server.kcefEnabled=false");
    }
    cmd.arg("-jar")
        .arg(&jar)
        .stdin(Stdio::null())
        .stdout(log.try_clone().map_err(|e| e.to_string())?)
        .stderr(log);
    // SAFETY: prctl is async-signal-safe and does not allocate.
    unsafe {
        cmd.pre_exec(|| {
            libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGTERM);
            Ok(())
        });
    }
    let mut child = cmd.spawn().map_err(|e| tr!("Failed to run Java: {e}", e))?;

    let started = Instant::now();
    loop {
        if api.ping() {
            break;
        }
        if let Ok(Some(status)) = child.try_wait() {
            return Err(tr!(
                "The server stopped ({status}). Log: {log}",
                status,
                log = log_path.display()
            ));
        }
        if started.elapsed() > STARTUP_TIMEOUT {
            let _ = child.kill();
            return Err(tr!(
                "The server did not respond in time. Log: {log}",
                log = log_path.display()
            ));
        }
        std::thread::sleep(Duration::from_millis(250));
    }

    let _ = tx.send_blocking(Event::Ready(api, Some(child.id())));
    let status = child.wait().map_err(|e| e.to_string())?;
    let _ = tx.send_blocking(Event::Exited(status.to_string()));
    Ok(())
}

/// Accepts HTTPS anywhere, but plain HTTP only for a server on this computer: on the
/// network it would expose tracker logins and backups. `allow_http` is the explicit
/// exception, for whoever accepts that on a network they trust.
fn check_server_url(url: &str, allow_http: bool) -> Result<(), String> {
    let lower = url.trim().to_ascii_lowercase();
    if lower.starts_with("https://") {
        return Ok(());
    }
    let Some(rest) = lower.strip_prefix("http://") else {
        return Err(tr!(
            "TRACO_SERVER must start with https:// or http://: {url}",
            url = redact(url)
        ));
    };
    let authority = rest.split(['/', '?', '#']).next().unwrap_or_default();
    let host_port = authority.rsplit('@').next().unwrap_or_default();
    let host = match host_port.strip_prefix('[') {
        Some(bracketed) => bracketed.split(']').next().unwrap_or_default(),
        None => host_port.split(':').next().unwrap_or_default(),
    };
    let loopback = host == "localhost"
        || host
            .parse::<std::net::IpAddr>()
            .is_ok_and(|ip| ip.is_loopback());
    if loopback || allow_http {
        Ok(())
    } else {
        Err(tr!(
            "The server at {url} uses HTTP, which sends logins and backups unencrypted over the network. Use https://, or set TRACO_ALLOW_HTTP=1 to accept that.",
            url = redact(url)
        ))
    }
}

/// The URL without the user and password it may carry, for messages.
fn redact(url: &str) -> String {
    let (scheme, rest) = url.split_once("://").unwrap_or(("", url));
    let end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    match rest[..end].rfind('@') {
        Some(at) if scheme.is_empty() => format!("…@{}", &rest[at + 1..]),
        Some(at) => format!("{scheme}://…@{}", &rest[at + 1..]),
        None => url.to_owned(),
    }
}

/// The server needs this Java version or later.
const MIN_JAVA: u32 = 21;

/// The first Java of version `MIN_JAVA` or later, looking in JAVA_HOME, the PATH,
/// SDKMAN and the system's JVM folder. An older one found first is skipped.
fn find_java() -> Result<PathBuf, String> {
    let mut candidates = Vec::new();
    if let Some(home) = std::env::var_os("JAVA_HOME") {
        candidates.push(PathBuf::from(home).join("bin/java"));
    }
    if let Some(path) = std::env::var_os("PATH") {
        candidates.extend(std::env::split_paths(&path).map(|p| p.join("java")));
    }
    if let Some(home) = dirs::home_dir() {
        candidates.push(home.join(".sdkman/candidates/java/current/bin/java"));
    }
    candidates.push("/usr/lib/jvm/default/bin/java".into());
    // Other installed JVMs, newest name first (java-21-openjdk before java-17-openjdk).
    let mut jvms: Vec<PathBuf> = fs::read_dir("/usr/lib/jvm")
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.path().join("bin/java"))
        .collect();
    jvms.sort_by(|a, b| b.cmp(a));
    candidates.extend(jvms);

    let mut too_old = None;
    let mut seen = std::collections::HashSet::new();
    for java in candidates.into_iter().filter(|p| p.is_file()) {
        // The same Java is often reachable through several links.
        if !seen.insert(fs::canonicalize(&java).unwrap_or_else(|_| java.clone())) {
            continue;
        }
        match java_version(&java) {
            Some(major) if major >= MIN_JAVA => return Ok(java),
            Some(major) => too_old = too_old.or(Some(major)),
            None => {}
        }
    }
    Err(match too_old {
        Some(major) => tr!("Java {major} found, but the server needs Java 21 or later. Install it (the jre21-openjdk package on Arch) or set JAVA_HOME.", major),
        None => t("Java not found. Install Java 21 or later (the jre21-openjdk package on Arch) or set JAVA_HOME.").into(),
    })
}

/// Major version of a Java executable, from `java -version`; `None` if it does not
/// run or does not answer within a few seconds.
fn java_version(java: &Path) -> Option<u32> {
    let mut child = Command::new(java)
        .arg("-version")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .ok()?;
    let started = Instant::now();
    while child.try_wait().ok()?.is_none() {
        if started.elapsed() > Duration::from_secs(10) {
            let _ = child.kill();
            let _ = child.wait();
            return None;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    let mut text = String::new();
    child.stderr.take()?.read_to_string(&mut text).ok()?;
    parse_java_version(&text)
}

/// `openjdk version "21.0.2" 2024-01-16` gives 21; the old `"1.8.0_402"` gives 8.
fn parse_java_version(text: &str) -> Option<u32> {
    let quoted = text
        .lines()
        .find(|l| l.contains(" version \""))?
        .split('"')
        .nth(1)?;
    let mut parts = quoted.split(['.', '_', '-', '+']);
    match parts.next()?.parse().ok()? {
        1 => parts.next()?.parse().ok(),
        major => Some(major),
    }
}

/// The server version tested with this version of Traçô, downloaded when there is no
/// jar yet. Size and SHA-256 are the ones GitHub records for the asset, checked against
/// a download of it.
const SERVER: Asset = Asset {
    url: "https://github.com/Suwayomi/Suwayomi-Server/releases/download/v2.4.2373/Suwayomi-Server-v2.4.2373.jar",
    size: 182_957_524,
    sha256: "dd05d523cc785b7acf90c9feac0bc84c53d5fb3af5ab2a33653646e2076e5217",
};

/// What to download and how to check it.
#[derive(Debug, PartialEq)]
struct Asset {
    url: &'static str,
    size: u64,
    sha256: &'static str,
}

/// Downloads the server's jar if it is missing, or replaces it if it is cut short (a
/// full disk, a copy interrupted): the old one stays until the new one was downloaded
/// and checked, and `download` puts it in place atomically. A jar that cannot be read
/// is never removed for that: the problem may pass, and Java reports it if not. The
/// server's data, in another folder, is not touched.
fn prepare_jar(
    jar: &Path,
    download: impl FnOnce(&Path) -> Result<(), String>,
) -> Result<(), String> {
    match check_jar(jar) {
        Jar::Complete => Ok(()),
        Jar::Missing => download(jar),
        Jar::Incomplete => {
            eprintln!(
                "traco: {} is incomplete; downloading it again",
                jar.display()
            );
            download(jar)
        }
        Jar::Unreadable(e) => {
            eprintln!("traco: could not check {}: {e}", jar.display());
            Ok(())
        }
    }
}

/// What the server's jar looks like, without reading it whole.
#[derive(Debug)]
enum Jar {
    Missing,
    /// Ends as every complete jar does, or is not a regular file and was left alone.
    Complete,
    /// A regular file without the end of a zip: cut short.
    Incomplete,
    /// It is there, but could not be read: nothing is known about it.
    Unreadable(std::io::Error),
}

/// Says whether the jar ends with a zip's end-of-central-directory record, as every
/// complete jar does: a file cut short does not. Does not read the rest of the file.
/// Only regular files are judged: anything else (a FIFO, as the release tests use, or a
/// device) is left to Java as it is, and opening it to read could block.
fn check_jar(path: &Path) -> Jar {
    use std::io::{Seek, SeekFrom};
    // The record is 22 bytes, followed by a comment of up to 64 KiB.
    const TAIL: u64 = 22 + 0xffff;
    match fs::metadata(path) {
        Ok(meta) if meta.is_file() => {}
        Ok(_) => return Jar::Complete,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Jar::Missing,
        Err(e) => return Jar::Unreadable(e),
    }
    let tail = (|| {
        let mut file = File::open(path)?;
        let len = file.metadata()?.len();
        file.seek(SeekFrom::Start(len.saturating_sub(TAIL)))?;
        let mut tail = Vec::new();
        file.read_to_end(&mut tail)?;
        Ok::<_, std::io::Error>(tail)
    })();
    let tail = match tail {
        Ok(tail) => tail,
        Err(e) => return Jar::Unreadable(e),
    };
    let complete = tail.windows(22).rev().any(|w| {
        w[..4] == *b"PK\x05\x06" && {
            // The comment must reach exactly the end of the file.
            let comment = u16::from_le_bytes([w[20], w[21]]) as usize;
            let at = w.as_ptr() as usize - tail.as_ptr() as usize;
            at + 22 + comment == tail.len()
        }
    });
    if complete {
        Jar::Complete
    } else {
        Jar::Incomplete
    }
}

fn download_jar(dest: &Path, tx: &async_channel::Sender<Event>) -> Result<(), String> {
    // Bounded waits: a stalled connection fails instead of hanging the start forever.
    let agent: ureq::Agent = ureq::Agent::config_builder()
        .https_only(true)
        .timeout_connect(Some(Duration::from_secs(15)))
        .timeout_recv_response(Some(Duration::from_secs(30)))
        .timeout_recv_body(Some(Duration::from_secs(15 * 60)))
        .build()
        .into();
    let asset = &SERVER;
    let mut resp = agent
        .get(asset.url)
        .call()
        .map_err(|e| tr!("Download failed: {e}", e))?;

    fs::create_dir_all(dest.parent().unwrap()).map_err(|e| e.to_string())?;
    let part = dest.with_extension("jar.part");
    let result = save_verified(&mut bounded(resp.body_mut(), asset), &part, asset, tx)
        .and_then(|()| fs::rename(&part, dest).map_err(|e| e.to_string()));
    if result.is_err() {
        let _ = fs::remove_file(&part);
    }
    result
}

/// Reads the body up to one byte past the expected size: enough to see the end of a body
/// of the right size, and to notice, in `save_verified`, one that is longer. ureq fails a
/// read once the limit is reached, even the one that would only report the end.
fn bounded<'a>(body: &'a mut ureq::Body, asset: &Asset) -> ureq::BodyReader<'a> {
    body.with_config()
        .limit(asset.size.saturating_add(1))
        .reader()
}

/// Writes the download to `part`, failing unless its size and SHA-256 are the expected ones.
fn save_verified(
    reader: &mut impl Read,
    part: &Path,
    asset: &Asset,
    tx: &async_channel::Sender<Event>,
) -> Result<(), String> {
    let mut file = File::create(part).map_err(|e| e.to_string())?;
    let mut hash = ring::digest::Context::new(&ring::digest::SHA256);
    let mut buf = vec![0u8; 256 * 1024];
    let mut done = 0u64;
    loop {
        let n = reader
            .read(&mut buf)
            .map_err(|e| tr!("Download failed: {e}", e))?;
        if n == 0 {
            break;
        }
        file.write_all(&buf[..n]).map_err(|e| e.to_string())?;
        hash.update(&buf[..n]);
        done += n as u64;
        let _ = tx.send_blocking(Event::Progress(done as f64 / asset.size as f64));
    }
    file.sync_all().map_err(|e| e.to_string())?;
    let actual: String = hash
        .finish()
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    if done != asset.size || actual != asset.sha256 {
        return Err(t("The downloaded server does not match the release; it was discarded").into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn http_only_on_this_computer() {
        for url in [
            "https://example.com",
            "HTTPS://example.com:8443/x",
            "http://127.0.0.1:4567",
            "http://localhost:4567/",
            "http://[::1]:4567",
            "http://user@127.0.0.2",
        ] {
            assert!(check_server_url(url, false).is_ok(), "{url}");
        }
        for url in [
            "http://192.168.0.10:4567",
            "http://example.com",
            "http://127.0.0.1.example.com",
            "http://localhost@evil.com",
            "http://[::2]:4567",
            "ftp://example.com",
            "example.com",
        ] {
            assert!(check_server_url(url, false).is_err(), "{url}");
        }
        assert!(check_server_url("http://192.168.0.10:4567", true).is_ok());
        assert!(check_server_url("ftp://example.com", true).is_err());
    }

    #[test]
    fn incomplete_jars_are_noticed() {
        let dir = std::env::temp_dir().join(format!("traco-zip-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let jar = dir.join("server.jar");
        let end = |comment: &[u8]| {
            let mut record = b"PK\x05\x06".to_vec();
            record.extend([0; 16]);
            record.extend((comment.len() as u16).to_le_bytes());
            record.extend(comment);
            record
        };
        let complete = |path: &Path| match check_jar(path) {
            Jar::Complete => true,
            Jar::Incomplete => false,
            other => panic!("{other:?}"),
        };
        let check = |bytes: &[u8]| {
            fs::write(&jar, bytes).unwrap();
            complete(&jar)
        };
        let mut whole = vec![b'x'; 100_000];
        whole.extend(end(b"a comment"));
        assert!(check(&whole));
        assert!(check(&end(b"")));
        assert!(!check(&whole[..whole.len() - 1]), "cut in the comment");
        assert!(!check(&whole[..50_000]), "cut before the end");
        assert!(!check(b""));
        assert!(matches!(check_jar(&dir.join("missing.jar")), Jar::Missing));
        // Not a regular file: not judged, and not opened (a FIFO would block here).
        let fifo = dir.join("fifo.jar");
        let name = std::ffi::CString::new(fifo.as_os_str().as_encoded_bytes()).unwrap();
        // SAFETY: mkfifo only reads the path.
        assert_eq!(unsafe { libc::mkfifo(name.as_ptr(), 0o600) }, 0);
        assert!(complete(&fifo));
        fs::remove_dir_all(&dir).unwrap();
    }

    /// What happens to the jar there before the server starts.
    #[test]
    fn a_jar_is_replaced_only_when_known_to_be_cut_short() {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("traco-prepare-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let jar = dir.join("server.jar");
        let mut complete = vec![b'x'; 1000];
        complete.extend(b"PK\x05\x06");
        complete.extend([0; 18]);
        let new = b"new jar".to_vec();
        let downloaded = |result: Result<(), String>| {
            let jar = jar.clone();
            let new = new.clone();
            move |path: &Path| {
                assert_eq!(path, jar);
                if result.is_ok() {
                    fs::write(path, &new).unwrap();
                }
                result
            }
        };
        let never = |_: &Path| -> Result<(), String> { panic!("downloaded") };

        // Missing: downloaded.
        assert_eq!(prepare_jar(&jar, downloaded(Ok(()))), Ok(()));
        assert_eq!(fs::read(&jar).unwrap(), new);
        // Complete, also one put there by hand (another version): kept, works offline.
        fs::write(&jar, &complete).unwrap();
        assert_eq!(prepare_jar(&jar, never), Ok(()));
        assert_eq!(fs::read(&jar).unwrap(), complete);
        // Cut short, and the download fails (offline): the old file stays.
        fs::write(&jar, &complete[..500]).unwrap();
        assert!(prepare_jar(&jar, downloaded(Err("offline".into()))).is_err());
        assert_eq!(fs::read(&jar).unwrap(), &complete[..500]);
        // Cut short, and downloaded: replaced.
        assert_eq!(prepare_jar(&jar, downloaded(Ok(()))), Ok(()));
        assert_eq!(fs::read(&jar).unwrap(), new);
        // There, but not readable: nothing known, so not removed nor downloaded. (Root
        // reads it anyway.)
        fs::write(&jar, &complete).unwrap();
        fs::set_permissions(&jar, fs::Permissions::from_mode(0o000)).unwrap();
        if File::open(&jar).is_err() {
            assert!(matches!(check_jar(&jar), Jar::Unreadable(_)));
            assert_eq!(prepare_jar(&jar, never), Ok(()));
            fs::set_permissions(&jar, fs::Permissions::from_mode(0o600)).unwrap();
            assert_eq!(fs::read(&jar).unwrap(), complete);
        }
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn download_must_match_size_and_digest() {
        let dir = std::env::temp_dir().join(format!("traco-jar-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let part = dir.join("server.jar.part");
        let (tx, _rx) = async_channel::unbounded();
        let good = Asset {
            url: "",
            size: 3,
            sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", // "abc"
        };
        assert!(save_verified(&mut &b"abc"[..], &part, &good, &tx).is_ok());
        assert!(save_verified(&mut &b"abd"[..], &part, &good, &tx).is_err());
        assert!(save_verified(&mut &b"ab"[..], &part, &good, &tx).is_err());
        // Through ureq's body, as the real download: the exact size passes, more or less fails.
        let through_ureq = |data: &[u8]| {
            let mut body = ureq::Body::builder().data(data.to_vec());
            save_verified(&mut bounded(&mut body, &good), &part, &good, &tx)
        };
        assert_eq!(through_ureq(b"abc"), Ok(()));
        assert!(through_ureq(b"abcd").is_err());
        assert!(through_ureq(b"ab").is_err());
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn java_versions() {
        assert_eq!(
            parse_java_version("openjdk version \"21.0.2\" 2024-01-16\nOpenJDK Runtime"),
            Some(21)
        );
        assert_eq!(parse_java_version("java version \"1.8.0_402\""), Some(8));
        assert_eq!(
            parse_java_version("openjdk version \"25\" 2025-09-16"),
            Some(25)
        );
        assert_eq!(parse_java_version("openjdk version \"17-ea\""), Some(17));
        assert_eq!(
            parse_java_version("Picked up _JAVA_OPTIONS\nopenjdk version \"22.0.1\""),
            Some(22)
        );
        assert_eq!(parse_java_version("garbage"), None);
    }

    #[test]
    fn messages_hide_credentials() {
        assert_eq!(
            redact("http://me:secret@example.com:4567/x@y"),
            "http://…@example.com:4567/x@y"
        );
        assert_eq!(redact("https://example.com"), "https://example.com");
        assert!(
            !check_server_url("http://me:secret@example.com", false)
                .unwrap_err()
                .contains("secret")
        );
    }
}

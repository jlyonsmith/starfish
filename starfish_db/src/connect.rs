//! Building a database connection without putting the password on a command
//! line.
//!
//! A URL passed as an argument shows up in `ps` output for every user on the
//! machine, and in shell history. These helpers keep the password in a file
//! that only its owner can read, and keep it out of the log once it is loaded.
//!
//! A SQLite database has no password, so for one the file itself is the
//! secret: the `hosts` table holds the keys agents authenticate with. These
//! helpers refuse a database file other users can read.

use anyhow::{Context, bail};
use std::path::{Path, PathBuf};
use url::Url;

/// Which database a URL points at, decided by its scheme.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Backend {
    Postgres,
    Sqlite,
}

impl Backend {
    /// The backend a URL selects, or an error naming the schemes there are.
    pub fn of(url: &Url) -> anyhow::Result<Self> {
        match url.scheme() {
            "postgresql" | "postgres" => Ok(Backend::Postgres),
            "sqlite" => Ok(Backend::Sqlite),
            other => bail!(
                "Unsupported database URL scheme '{other}'; use postgresql://host/db or \
                 sqlite:///path/to/starfish.db"
            ),
        }
    }
}

/// The file a `sqlite:` URL names.
///
/// Mirrors how Toasty's driver reads the URL, which takes the path and nothing
/// else. That makes `sqlite://starfish.db` — two slashes — a database at the
/// empty path with a host of `starfish.db`, so a host is refused rather than
/// letting that mistake through. `:memory:` is refused too: the controller and
/// `starfish-admin` are separate processes and would each get their own empty
/// database.
pub fn sqlite_path(url: &Url) -> anyhow::Result<PathBuf> {
    if url.host_str().is_some_and(|host| !host.is_empty()) {
        bail!(
            "The SQLite URL '{url}' has a host; use sqlite:///absolute/path or sqlite:relative/path"
        );
    }

    let path = percent_encoding::percent_decode_str(url.path())
        .decode_utf8_lossy()
        .into_owned();

    if path.is_empty() {
        bail!("The SQLite URL '{url}' does not name a file");
    }

    if path == ":memory:" {
        bail!(
            "An in-memory SQLite database cannot be shared between the controller and \
             starfish-admin; name a file instead"
        );
    }

    Ok(PathBuf::from(path))
}

/// Hosts where an unencrypted connection never leaves the machine, so there is
/// nothing for TLS to protect against.
const LOCAL_HOSTS: [&str; 3] = ["localhost", "127.0.0.1", "::1"];

/// The `sslmode` values that authenticate the server rather than merely
/// encrypting the connection.
const VERIFIED_SSL_MODES: [&str; 2] = ["verify-ca", "verify-full"];

/// Builds the URL to connect with, taking the password from `password_file` if
/// one was given.
///
/// A password already in `url` is left alone, so an existing setup keeps
/// working, but a file takes precedence over it.
///
/// For a SQLite URL this also makes sure the database file is private: it is
/// created mode 0600 if it does not exist yet, and refused if anyone outside
/// its owner and group can reach it. A password file is refused outright,
/// since SQLite would silently ignore it.
pub fn connection_url(url: &Url, password_file: Option<&Path>) -> anyhow::Result<Url> {
    if Backend::of(url)? == Backend::Sqlite {
        if password_file.is_some() {
            bail!("A password file was given for a SQLite database, which has no password");
        }

        secure_sqlite_file(&sqlite_path(url)?)?;

        return Ok(url.clone());
    }

    let Some(path) = password_file else {
        return Ok(url.clone());
    };

    let password = read_password(path)?;
    let mut url = url.clone();

    // `set_password` percent encodes, so a password holding `@`, `/` or `:`
    // cannot break the URL apart.
    url.set_password(Some(&password))
        .map_err(|()| anyhow::anyhow!("Unable to put a password into '{}'", redact(&url)))?;

    Ok(url)
}

/// The URL with any password removed, safe to log.
pub fn redact(url: &Url) -> String {
    if url.password().is_none() {
        return url.to_string();
    }

    let mut url = url.clone();

    // Failing to redact would mean logging the password, so the whole URL is
    // dropped rather than risk it.
    if url.set_password(Some("REDACTED")).is_err() {
        return "<unprintable database URL>".to_string();
    }

    url.to_string()
}

/// A warning about connecting to a remote database without verifying it, or
/// `None` when there is nothing to say.
///
/// `sslmode` defaults to `prefer`, which uses TLS when the server offers it but
/// accepts plaintext and never checks who it is talking to. That is worth
/// pointing out rather than leaving to be discovered.
pub fn tls_warning(url: &Url) -> Option<String> {
    // A SQLite database is a local file, with no connection to protect.
    if Backend::of(url).ok()? != Backend::Postgres {
        return None;
    }

    let host = url.host_str()?;

    if LOCAL_HOSTS.contains(&host) {
        return None;
    }

    let ssl_mode = url
        .query_pairs()
        .find(|(key, _)| key == "sslmode")
        .map(|(_, value)| value.into_owned())
        .unwrap_or_else(|| "prefer".to_string());

    if VERIFIED_SSL_MODES.contains(&ssl_mode.as_str()) {
        return None;
    }

    Some(format!(
        "Connecting to '{host}' with sslmode={ssl_mode}, which does not verify the server. \
         Add ?sslmode=verify-full&sslrootcert=system to the URL, or sslrootcert=<path> for an \
         internal CA."
    ))
}

/// Creates the SQLite database file if it is missing, so it starts out mode
/// 0600 rather than whatever the umask makes of SQLite's 0644, and refuses an
/// existing one that other users can reach.
///
/// The group is allowed in, because a deployment where `starfish-admin` and
/// the controller run as different users shares the file through a group.
fn secure_sqlite_file(path: &Path) -> anyhow::Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};

        // `create_new` so an existing file is never truncated; losing the
        // race to another process creating it just means checking theirs.
        match std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(path)
        {
            Ok(_) => return Ok(()),
            Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => {}
            // The file may well exist, behind a directory this user cannot
            // enter; say who can, and why this login cannot.
            Err(err) if err.kind() == std::io::ErrorKind::PermissionDenied => {
                let mut message = format!("Unable to open the SQLite database {}", path.display());
                if let Some(hint) = crate::access::explain(path) {
                    message.push_str("\n\n");
                    message.push_str(&hint);
                }
                return Err(err).context(message);
            }
            Err(err) => {
                return Err(err).with_context(|| {
                    format!("Unable to create the SQLite database {}", path.display())
                });
            }
        }

        let mode = std::fs::metadata(path)
            .with_context(|| format!("Unable to read the SQLite database {}", path.display()))?
            .permissions()
            .mode();

        // The file holds every agent's key, so anyone who can read it can
        // impersonate any host.
        if mode & 0o007 != 0 {
            bail!(
                "The SQLite database {} is mode {:o}; other users must not be able to reach it \
                 (chmod 660)",
                path.display(),
                mode & 0o777
            );
        }
    }

    #[cfg(not(unix))]
    let _ = path;

    Ok(())
}

/// Reads a password from a file, insisting nobody else can read it.
fn read_password(path: &Path) -> anyhow::Result<String> {
    let metadata = std::fs::metadata(path)
        .with_context(|| format!("Unable to read the password file {}", path.display()))?;

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;

        let mode = metadata.permissions().mode();

        // A password readable by the group or by everyone is not a secret, and
        // silently going along with it defeats the point of the file.
        if mode & 0o077 != 0 {
            bail!(
                "The password file {} is mode {:o}; it must not be readable by anyone else (chmod 600)",
                path.display(),
                mode & 0o777
            );
        }
    }

    let password = std::fs::read_to_string(path)
        .with_context(|| format!("Unable to read the password file {}", path.display()))?;

    // A trailing newline is what any editor leaves behind, and is not part of
    // the password.
    let password = password.trim_end_matches(['\n', '\r']);

    if password.is_empty() {
        bail!("The password file {} is empty", path.display());
    }

    Ok(password.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn url(s: &str) -> Url {
        Url::parse(s).unwrap()
    }

    #[test]
    fn leaves_a_url_alone_when_there_is_no_password_file() {
        let original = url("postgresql://starfish@db.example.com/starfish");

        assert_eq!(connection_url(&original, None).unwrap(), original);
    }

    #[test]
    fn takes_the_password_from_a_file() {
        let dir = tempdir();
        let path = dir.join("password");

        write_private(&path, "hunter2\n");

        let url = connection_url(
            &url("postgresql://starfish@db.example.com/starfish"),
            Some(&path),
        )
        .unwrap();

        assert_eq!(url.password(), Some("hunter2"));
    }

    #[test]
    fn encodes_a_password_that_would_otherwise_break_the_url() {
        let dir = tempdir();
        let path = dir.join("password");

        write_private(&path, "p@ss:w/ord");

        let url = connection_url(
            &url("postgresql://starfish@db.example.com/starfish"),
            Some(&path),
        )
        .unwrap();

        // Round tripping through the string form is what actually matters,
        // since that is what gets handed to the driver.
        let reparsed = Url::parse(url.as_str()).unwrap();

        assert_eq!(reparsed.password(), Some("p%40ss%3Aw%2Ford"));
        assert_eq!(reparsed.host_str(), Some("db.example.com"));
    }

    #[test]
    fn refuses_a_password_file_others_can_read() {
        let dir = tempdir();
        let path = dir.join("password");

        write_private(&path, "hunter2");
        set_mode(&path, 0o644);

        let err = connection_url(&url("postgresql://db/starfish"), Some(&path)).unwrap_err();

        assert!(
            format!("{err:#}").contains("chmod 600"),
            "unexpected error: {err:#}"
        );
    }

    #[test]
    fn refuses_an_empty_password_file() {
        let dir = tempdir();
        let path = dir.join("password");

        write_private(&path, "\n");

        assert!(connection_url(&url("postgresql://db/starfish"), Some(&path)).is_err());
    }

    #[test]
    fn keeps_the_password_out_of_the_redacted_form() {
        let redacted = redact(&url(
            "postgresql://starfish:hunter2@db.example.com/starfish",
        ));

        assert!(!redacted.contains("hunter2"), "{redacted}");
        assert!(redacted.contains("db.example.com"), "{redacted}");
    }

    #[test]
    fn says_nothing_about_a_url_with_no_password() {
        let plain = "postgresql://starfish@db.example.com/starfish";

        assert_eq!(redact(&url(plain)), plain);
    }

    #[test]
    fn warns_about_an_unverified_remote_connection() {
        assert!(tls_warning(&url("postgresql://db.example.com/starfish")).is_some());
        assert!(
            tls_warning(&url("postgresql://db.example.com/starfish?sslmode=require")).is_some()
        );
        assert!(
            tls_warning(&url("postgresql://db.example.com/starfish?sslmode=disable")).is_some()
        );
    }

    #[test]
    fn says_nothing_about_a_verified_or_local_connection() {
        assert!(
            tls_warning(&url(
                "postgresql://db.example.com/starfish?sslmode=verify-full&sslrootcert=system"
            ))
            .is_none()
        );
        assert!(tls_warning(&url("postgresql://localhost:5432/starfish")).is_none());
        assert!(tls_warning(&url("postgresql://127.0.0.1:5432/starfish")).is_none());
    }

    #[test]
    fn tells_the_backends_apart() {
        assert_eq!(
            Backend::of(&url("postgresql://db/starfish")).unwrap(),
            Backend::Postgres
        );
        assert_eq!(
            Backend::of(&url("postgres://db/starfish")).unwrap(),
            Backend::Postgres
        );
        assert_eq!(
            Backend::of(&url("sqlite:///var/lib/starfish/starfish.db")).unwrap(),
            Backend::Sqlite
        );
        assert!(Backend::of(&url("mysql://db/starfish")).is_err());
    }

    #[test]
    fn reads_absolute_and_relative_sqlite_paths() {
        assert_eq!(
            sqlite_path(&url("sqlite:///var/lib/starfish/starfish.db")).unwrap(),
            PathBuf::from("/var/lib/starfish/starfish.db")
        );
        assert_eq!(
            sqlite_path(&url("sqlite:starfish.db")).unwrap(),
            PathBuf::from("starfish.db")
        );
        assert_eq!(
            sqlite_path(&url("sqlite:///tmp/with%20space.db")).unwrap(),
            PathBuf::from("/tmp/with space.db")
        );
    }

    #[test]
    fn refuses_a_sqlite_url_with_a_host() {
        let err = sqlite_path(&url("sqlite://starfish.db")).unwrap_err();

        assert!(format!("{err:#}").contains("sqlite:///"), "{err:#}");
    }

    #[test]
    fn refuses_an_in_memory_sqlite_database() {
        assert!(sqlite_path(&url("sqlite::memory:")).is_err());
    }

    #[test]
    fn says_nothing_about_tls_for_sqlite() {
        assert!(tls_warning(&url("sqlite:///var/lib/starfish/starfish.db")).is_none());
    }

    #[test]
    fn refuses_a_password_file_for_sqlite() {
        let dir = tempdir();
        let password = dir.join("password");

        write_private(&password, "hunter2");

        let db = url(&format!("sqlite://{}", dir.join("pw.db").display()));

        assert!(connection_url(&db, Some(&password)).is_err());
    }

    #[test]
    fn creates_a_missing_sqlite_database_privately() {
        use std::os::unix::fs::PermissionsExt;

        let dir = tempdir();
        let path = dir.join("new.db");

        let _ = std::fs::remove_file(&path);

        connection_url(&url(&format!("sqlite://{}", path.display())), None).unwrap();

        let mode = std::fs::metadata(&path).unwrap().permissions().mode();

        assert_eq!(mode & 0o777, 0o600);
    }

    #[test]
    fn accepts_a_sqlite_database_shared_with_a_group() {
        let dir = tempdir();
        let path = dir.join("group.db");

        write_private(&path, "");
        set_mode(&path, 0o660);

        assert!(connection_url(&url(&format!("sqlite://{}", path.display())), None).is_ok());
    }

    #[test]
    fn refuses_a_sqlite_database_others_can_read() {
        let dir = tempdir();
        let path = dir.join("open.db");

        write_private(&path, "");
        set_mode(&path, 0o644);

        let err = connection_url(&url(&format!("sqlite://{}", path.display())), None).unwrap_err();

        assert!(format!("{err:#}").contains("chmod 660"), "{err:#}");
    }

    fn tempdir() -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "starfish-db-test-{}-{:?}",
            std::process::id(),
            std::thread::current().id()
        ));

        std::fs::create_dir_all(&dir).unwrap();

        dir
    }

    fn write_private(path: &Path, contents: &str) {
        std::fs::write(path, contents).unwrap();
        set_mode(path, 0o600);
    }

    fn set_mode(path: &Path, mode: u32) {
        use std::os::unix::fs::PermissionsExt;

        std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).unwrap();
    }
}

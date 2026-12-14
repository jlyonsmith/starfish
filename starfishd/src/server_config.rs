use log::LevelFilter;
use serde::{Deserialize, Serialize};
use std::net::SocketAddr;
use std::path::PathBuf;
use url::Url;

/// Listens on every interface by default: agents connect from across the local
/// network, so binding to loopback would leave the controller unreachable.
const DEFAULT_LISTEN: &str = "0.0.0.0:9600";

const DEFAULT_ADMIN_SOCKET: &str = "/run/starfishd.sock";

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct ServerConfig {
    /// The database holding the configuration: `postgresql://host/db` or
    /// `sqlite:///path/to/starfish.db`. Required: there is no database a
    /// controller could sensibly guess at.
    #[serde(default)]
    pub database_url: Option<Url>,

    /// The old name for `database_url`, still read so an existing config file
    /// keeps working. A separate field rather than a serde alias, because a
    /// file using one name and a command line using the other would otherwise
    /// be a duplicate field rather than the command line winning.
    #[serde(default, skip_serializing)]
    pub sql_server: Option<Url>,

    /// File holding the database password, so it never appears in `ps` output
    /// or shell history. Takes precedence over a password in `database_url`.
    /// PostgreSQL only; refused for SQLite, which has no password.
    #[serde(default)]
    pub password_file: Option<PathBuf>,

    /// Address the agent WebSocket server listens on.
    #[serde(default = "default_listen")]
    pub listen: SocketAddr,

    /// PEM certificate chain to serve agents over TLS. Agents connect over
    /// plain `ws://` when this and `tls_key` are both unset.
    #[serde(default)]
    pub tls_cert: Option<PathBuf>,

    /// PEM private key matching `tls_cert`.
    #[serde(default)]
    pub tls_key: Option<PathBuf>,

    /// Unix domain socket `starfish_admin` sends commands to.
    #[serde(default = "default_admin_socket")]
    pub admin_socket: PathBuf,

    /// Group whose members may use the administration socket. Without one the
    /// socket is mode 0600 and only the controller's own user can reach it.
    #[serde(default)]
    pub admin_socket_group: Option<String>,

    #[serde(default = "default_log_level")]
    pub log_level: LevelFilter,
}

impl ServerConfig {
    /// The URL to connect to the database with, and a warning to log if the
    /// connection will not be verified.
    pub fn connection(&self) -> anyhow::Result<(url::Url, Option<String>)> {
        let configured = self
            .database_url
            .as_ref()
            .or(self.sql_server.as_ref())
            .ok_or_else(|| {
                anyhow::anyhow!("No database is configured; set database_url or pass --database")
            })?;

        let url = starfish_db::connection_url(configured, self.password_file.as_deref())?;
        let warning = starfish_db::tls_warning(&url);

        Ok((url, warning))
    }

    /// The certificate and key to serve TLS with, or `None` to serve plain
    /// `ws://`.
    ///
    /// Configuring one without the other is a mistake worth stopping for
    /// rather than quietly falling back to an unencrypted listener.
    pub fn tls(&self) -> anyhow::Result<Option<(&PathBuf, &PathBuf)>> {
        match (&self.tls_cert, &self.tls_key) {
            (Some(cert), Some(key)) => Ok(Some((cert, key))),
            (None, None) => Ok(None),
            (Some(_), None) => anyhow::bail!("A TLS certificate was given with no matching key"),
            (None, Some(_)) => anyhow::bail!("A TLS key was given with no matching certificate"),
        }
    }
}

fn default_listen() -> SocketAddr {
    DEFAULT_LISTEN.parse().expect("the default listen address")
}

fn default_admin_socket() -> PathBuf {
    PathBuf::from(DEFAULT_ADMIN_SOCKET)
}

fn default_log_level() -> LevelFilter {
    LevelFilter::Info
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::server_args::ServerArgs;
    use clap::Parser;
    use figment::{
        Figment,
        providers::{Format, Serialized, Toml},
    };

    /// Merges the way `main` does, file first and command line on top.
    fn config(file: &str, args: &[&str]) -> ServerConfig {
        let args =
            ServerArgs::try_parse_from(std::iter::once("starfishd").chain(args.iter().copied()))
                .unwrap();

        Figment::new()
            .merge(Toml::string(file))
            .merge(Serialized::defaults(&args))
            .extract()
            .unwrap()
    }

    fn url_of(config: &ServerConfig) -> String {
        config.connection().unwrap().0.to_string()
    }

    #[test]
    fn still_reads_the_old_sql_server_key() {
        let config = config(r#"sql_server = "postgresql://localhost/old""#, &[]);

        assert_eq!(url_of(&config), "postgresql://localhost/old");
    }

    #[test]
    fn the_command_line_beats_the_old_key_in_the_file() {
        let config = config(
            r#"sql_server = "postgresql://localhost/old""#,
            &["--database", "postgresql://localhost/new"],
        );

        assert_eq!(url_of(&config), "postgresql://localhost/new");
    }

    #[test]
    fn the_old_flag_still_works() {
        let config = config("", &["--sql-server", "postgresql://localhost/flag"]);

        assert_eq!(url_of(&config), "postgresql://localhost/flag");
    }

    #[test]
    fn the_new_key_beats_the_old_one_in_the_same_file() {
        let config = config(
            "sql_server = \"postgresql://localhost/old\"\n\
             database_url = \"postgresql://localhost/new\"",
            &[],
        );

        assert_eq!(url_of(&config), "postgresql://localhost/new");
    }

    #[test]
    fn insists_on_a_database() {
        assert!(config("", &[]).connection().is_err());
    }
}

use anyhow::Context;
use clap::Parser;

mod admin_args;
mod commands;

use admin_args::*;

const DEFAULT_DATABASE_URL: &str = "postgresql://localhost:5432/starfish";

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    // Exits 0 for help and version, and 2 for a usage error, so a script running
    // under `set -e` stops at a bad argument rather than carrying on.
    let args = AdminArgs::parse();

    // Refreshing only talks to the controller, so it does not need, and should
    // not insist on, a working database connection.
    if let Command::Refresh { hostname } = &args.command {
        return commands::refresh::run(&args.socket, hostname.as_deref()).await;
    }

    let database_url = starfish_db::connection_url(
        &configured_database(args.database_url.as_ref())?,
        args.password_file.as_deref(),
    )?;

    if let Some(warning) = starfish_db::tls_warning(&database_url) {
        eprintln!("warning: {warning}");
    }

    let mut db = toasty::Db::builder()
        .models(toasty::models!(starfish_db::*))
        .connect(database_url.as_ref())
        .await
        .with_context(|| {
            format!(
                "Unable to connect to {}",
                starfish_db::redact(&database_url)
            )
        })?;

    match &args.command {
        Command::InitDb => {
            db.push_schema()
                .await
                .context("Unable to create the database schema")?;

            println!("Database schema created");
        }
        Command::User { op } => commands::user::run(&mut db, op).await?,
        Command::HostGroup { op } => commands::host_group::run(&mut db, op).await?,
        Command::Host { op } => commands::host::run(&mut db, op).await?,
        Command::Refresh { .. } => unreachable!("handled before connecting to the database"),
    }

    Ok(())
}

/// The database to use: `--database` or `STARFISH_DATABASE_URL` if given, then
/// the older `STARFISH_SQL_SERVER`, then a local PostgreSQL.
///
/// The fallback is done here rather than by clap, which reads only one
/// environment variable per argument.
fn configured_database(given: Option<&url::Url>) -> anyhow::Result<url::Url> {
    if let Some(url) = given {
        return Ok(url.clone());
    }

    let url =
        std::env::var("STARFISH_SQL_SERVER").unwrap_or_else(|_| DEFAULT_DATABASE_URL.to_string());

    url::Url::parse(&url).with_context(|| format!("Unable to parse the database URL '{url}'"))
}

# Developing Starfish

How to build, run and test Starfish, and why it is built the way it is. For installing and using it, see [README.md](README.md).

## How it works

```mermaid
flowchart LR
    admin["starfish_admin<br/>(CLI)"]
    db[("PostgreSQL<br/>or SQLite")]
    ctl["starfishd<br/>(controller)"]
    a1["starfish_agent<br/>(host)"]
    a2["starfish_agent<br/>(host)"]

    admin -- "reads and writes" --> db
    admin -- "refresh, over a<br/>Unix socket" --> ctl
    ctl -- "reads" --> db
    ctl <-- "ws/wss, MessagePack" --> a1
    ctl <-- "ws/wss, MessagePack" --> a2
    a1 -- "sudo, on a pipe" --> h1["starfish-sync<br/>(root)"]
    a2 -- "sudo, on a pipe" --> h2["starfish-sync<br/>(root)"]
```

Data flows one way. The database is the source of truth. The controller reads it and pushes each host's configuration to its agent, and the agent applies it. Only reports come back.

The workspace has six crates:

| Crate | Binary | Role |
| --- | --- | --- |
| `starfish_db` | | [Toasty](https://docs.rs/toasty) models (`User`, `SshKey`, `HostGroup`, `HostGroupUser`, `Host`) and connection helpers: password files, URL redaction, `sslmode` warnings, SQLite path and file mode checks. |
| `starfish_msg` | | The wire protocol: controller/agent messages, admin socket messages, `AgentKey`. |
| `starfishd` | `starfishd` | The controller. Connects to the database, serves agents over a WebSocket, and listens on a Unix socket for `refresh`. |
| `starfish_agent` | `starfish-agent` | Runs on each host as the unprivileged `starfish` account. Connects, heartbeats, and hands each configuration to the helper. Never touches the database or changes the host itself. |
| `starfish_sync` | `starfish-sync` | The privileged helper, run as root through `sudo`. Reads a `HostConfig` on stdin, writes a `SyncReport` on stdout, takes no arguments. |
| `starfish_admin` | `starfish-admin` | The CLI. Talks to the database directly, and to the controller only for `refresh`. |

Other directories:

| Path | Contents |
| --- | --- |
| `deploy/` | systemd units, sudoers rules, tmpfiles entry, `roles.sql`, and the `.deb` maintainer scripts in `deploy/deb/` |
| `scripts/` | `install-agent.sh` and `install-controller.sh`, which the packages run; `build-deb.sh`; `test-systemd.sh`; `upgrade-agent.fish` |
| `docker/` | `Dockerfile.build`, the Linux cross compilation image; `Dockerfile.test`, the Ubuntu image the helper is tested in |
| `lima/` | The VM definition `test-systemd` uses |

## Prerequisites

On macOS:

```sh
brew install just colima docker lima sd
colima start
```

Install Rust with [rustup](https://rustup.rs) and [`stampver`](https://crates.io/crates/stampver) for releases. `just test-db` and `just test-systemd` need a local PostgreSQL that the `postgres` user can connect to.

## Building

```sh
cargo build                 # debug, for this machine
cargo clippy
cargo fmt

just build-macos            # release, aarch64-apple-darwin, native
just build-linux-arm64      # release, aarch64-unknown-linux-gnu, in Docker
just build-linux-amd64      # release, x86_64-unknown-linux-gnu, in Docker
just build-all              # all three
```

Release binaries land in `target/<triple>/release`.

The Linux builds run in `docker/Dockerfile.build` on Colima, which bind mounts the working tree and keeps the crates.io registry in a named volume. The image picks its cross compiler from the VM's architecture, so one Linux target is always native. The other needs a `gcc-*-linux-gnu` and its `libc6-dev-*-cross`. The compiler only recommends the headers, and without them `ring` and the bundled SQLite build against the wrong `/usr/include`.

macOS is a native build, because cross compiling to Darwin needs the macOS SDK.

`starfish_db`'s `tabled` feature is off by default, so `cargo build -p starfishd` does not compile `tabled`. A `--workspace` build unifies features and does.

## Running locally

The controller and admin tool run on macOS. The agent's helper needs Ubuntu, so run agents in the Lima VM (see `test-systemd` below) or on a real host.

```sh
export STARFISH_DATABASE_URL=sqlite:///tmp/starfish.db
A=./target/debug/starfish-admin

$A init-db
$A user add ada --first-name Ada --last-name Lovelace \
    --email ada@example.com --ssh-key "laptop:ssh-ed25519 AAAAC3Nz..."
$A host-group add web
$A host-group add-user web --alias ada --sudoer --security-group developers
$A host add web-1 --host-group web       # prints the agent key

./target/debug/starfishd --config /nonexistent --database "$STARFISH_DATABASE_URL" \
    --admin-socket /tmp/starfish.sock

$A --socket /tmp/starfish.sock refresh
```

Use `postgresql://localhost:5432/starfish` instead of the SQLite URL to run against PostgreSQL. `createdb starfish` first.

## Testing

```sh
just test           # everything needing nothing external
just test-db        # the controller end to end, against PostgreSQL
just test-ubuntu    # the privileged helper, against Ubuntu in Docker
just test-systemd   # the agent and its installer, under systemd in a Lima VM
just test-all       # the last three

cargo test -p <crate> <name>    # one test, by substring
```

**`test`** runs the unit tests and the controller's `end_to_end` test. `starfish_sync` is tested against `FakeSystem`, so the sync logic and validation run on macOS. `end_to_end` starts the real `starfishd` and drives it as an agent and as the admin tool, against a SQLite file in the temporary directory.

**`test-db`** runs `end_to_end` against PostgreSQL. It **drops and recreates** the database in `STARFISH_TEST_DATABASE_URL` (default `postgresql://localhost:5432/starfish_test`).

**`test-ubuntu`** runs `starfish-sync` as root in `ubuntu:24.04`. `FakeSystem` cannot catch what `shadow` refuses to write, so this is the only test of the half that changes a host. It checks with `getent`, `id` and `stat` that:

- a user gets the right home, shell, full name and groups,
- `authorized_keys` is `ada:ada 600` in a `.ssh` at `700`,
- a second run reports everything `Unchanged`,
- sudo is granted and revoked through `starfish-sudo`, and `sudo -n` works,
- a group the controller never sent survives, while membership of one it did send is removed,
- a system account and an option-like name are refused, and nothing gets uid 0,
- the `starfish` account can run `starfish-sync` through `sudo -n` and cannot run `useradd`.

**`test-systemd`** runs the controller on the Mac and the agent in a Lima VM with real systemd. It installs with the shipped `scripts/install-agent.sh`, the only automated coverage of either installer. It checks that the unit starts, that the agent is unprivileged, that the sandbox settings are as intended, and that a real account with working sudo appears. The VM is kept between runs. Remove it with `limactl delete -f starfish-test`.

The Docker and VM suites skip unless `STARFISH_TEST_DOCKER` is set, which the `just` recipes do.

## Packaging and releasing

```sh
just release [incrPatch|incrMinor|incrMajor]   # version, test-all, tag, push, build Linux
just bundle                                    # .deb packages into scratch/publish
just publish                                   # upload to a draft GitHub release
```

`just release` runs `stampver`, which writes the version from `version.json5` into the four binary crates. Do not edit those versions by hand. It then runs `test-all`, so it needs Docker, Lima and PostgreSQL. It commits, tags, pushes and cross compiles both Linux targets.

`just bundle` runs `scripts/build-deb.sh` in the build image, because macOS has no `dpkg-deb`. It packages whatever is already in `target/<triple>/release`. It produces `starfish-{agent,controller}-<tag>-{aarch64,x86_64}.deb`. Only the control file uses Debian's `arm64`/`amd64`.

`just publish` uploads the packages to a **draft** release, replacing any already there. Write the notes on GitHub and publish from there.

### How the packages work

A package is a carrier for its installer. It stages the binaries, units, sudoers files and install script in `/usr/lib/starfish-{agent,controller}`, and `postinst` runs the script from there. The script copies everything to the paths the units and sudoers rules name, the same as a manual install. dpkg does not own those copies, so `postrm` deletes them.

`postinst` runs the script `--non-interactive` when the configuration file exists, interactively when there is a terminal, and with `STARFISH_INSTALL_ARGS` otherwise. It never fails, because a failed `postinst` leaves dpkg half-configured. dpkg runs it from `/`, so the installers look for a relative path (or `~/`) in the working directory and then in the home directory of `$SUDO_USER`, and read paths with readline so Tab completes from there.

The installers are convergent. Every file is compared before it is written, and the service restarts only when its configuration, unit or binary changed. A second run reports nothing changed.

## Design notes

### The privilege split

All decisions about what to change are made as root, inside `starfish-sync`. The agent only relays. The sudoers rule is one line naming the helper with no arguments, so there is nothing to glob. Allowing `useradd`, `usermod` or `gpasswd` directly would let the agent choose their arguments, which is equivalent to root.

The helper re-validates everything, because it cannot trust the controller or the database. It checks the name charset, uid ≥ 1000, no `:` `,` `=` or newline in a full name (what `shadow` refuses), and key paths under the home `getent` reports.

`/usr/local/lib/starfish` and the helper must be root owned and not writable by `starfish`, or the agent could replace the binary that root runs.

### Host changes

`sync.rs` changes the host only through the `System` trait. The `Ubuntu` implementation runs `useradd`, `usermod`, `userdel`, `chfn`, `gpasswd`, `getent` and `id`. Tests use `FakeSystem`. Keep new host operations behind the trait.

The trait has no `groupadd`, `groupdel` or `groupmod`. Groups are administered outside Starfish, and the capability is absent so it cannot be used by accident. Membership uses `gpasswd`, because `usermod --groups` replaces the whole supplementary list and would drop unmanaged groups.

### The managed tag

Every account Starfish creates carries `STARFISH-<db user id>` in the last field of its `GECOS`:

```text
ada:x:1001:1001:Ada Lovelace,,,,STARFISH-42:/home/ada:/bin/bash
```

The separator is a hyphen because `shadow` refuses `:`, `,` and `=` in a `GECOS` field. The field is written with `chfn`, one sub-field at a time, because `usermod --comment` cannot write the comma before the tag. So `create_user` runs `useradd --comment <full name>` and then tags. A failure between the two leaves an untagged account, which the next sync adopts.

The tag makes the following possible:

- **Deletion.** `sync::sync` deletes, with `userdel --remove`, every tagged account whose id is not in the configuration. Untagged accounts nothing names are never touched or reported.
- **Renames.** `sync::rename_if_needed` finds the account by id and runs `usermod --login`, keeping the uid and home. The private group keeps the old name, since renaming it would need `groupmod`. That is why `authorized_keys` is chowned to `<user>:` rather than `<user>:<user>`.
- **Adoption.** An untagged account that the configuration names is tagged and managed, so that an upgrade onto hosts whose accounts predate tagging keeps managing them. The cost is that a local account sharing an alias is taken over, so `sync_user` warns each time.

If `managed_users()` fails, the sync carries on with an empty list rather than concluding every account is gone.

### Groups and sudo

The set of groups a host is sent is the union of its host group's members' `security_groups`, a `text[]` column on `host_group_users` (JSON text on SQLite). Membership is removed only for groups sent, plus `SUDO_GROUP`. So when nobody lists a group any more, it drops out of the configuration and stale memberships stay. Fixing that would mean giving `host_groups` its own declared group list.

A configured group the host lacks is `Status::Missing`, not `Failed`. It is warned about once for the group and once per affected user, on the helper's stderr, which the agent logs. `Missing` carries it to the controller's log.

Sudo is `starfish-sudo` (`system::SUDO_GROUP`), not Ubuntu's `sudo`. Managed accounts have no password and could never satisfy `%sudo ALL=(ALL:ALL) ALL`. `deploy/starfish-sudoers` gives `starfish-sudo` `NOPASSWD: ALL`. The agent installer creates the group, and a sync only looks for it when a configuration has a sudoer. `system::LEGACY_SUDO_GROUP` (`sudo`) is managed for removal only, so an upgrade moves old sudoers off it.

Every user and group is attempted independently and reported as `Created`, `Updated`, `Unchanged`, `Removed`, `Missing` or `Failed`. `Missing` applies to groups only. `Created` and `Removed` apply to users only. A `Removed` entry is named for the login the host had. `log_sync_report` warns on every `Removed` and `Missing`.

### Wire protocol

Messages are MessagePack, encoded with `to_vec_named`, so fields match by name and adding one does not break an older peer. A new enum variant does, and needs a `PROTOCOL_VERSION` bump. `Status::Missing` took it to 2 and `Status::Removed` to 3. The agent's `Hello` carries the version. WebSockets frame messages. The Unix socket does not, so `frame::{read,write}` add a big-endian `u32` length prefix.

The configuration generation counter is seeded from the wall clock, so an agent reconnecting after a controller restart never sees a generation below one it already applied.

Agents reconnect with a 1 to 60 second doubling backoff. After a rejected key the backoff keeps growing rather than resetting. The controller caps a requested heartbeat interval at an hour, so a broken agent cannot declare itself healthy indefinitely, and adds 60 seconds of grace before a host counts as overdue.

### Database access

`deploy/roles.sql` creates three roles:

| Role | Can |
| --- | --- |
| `starfish_owner` | Own the database and tables. Used only by `init-db`. |
| `starfishd` | `SELECT` everything, and `UPDATE` `contacted_at`, `next_heartbeat_at` and `updated_at` on `hosts` |
| `starfish_admins` | `SELECT`, `INSERT`, `UPDATE`, `DELETE` on every table. A group role with one login per person. |

Any new controller write breaks a least-privilege deployment. SQLite has no roles, so there the controller and the admin group can write everything. Do not let that hide a new controller write.

`roles.sql` is re-runnable and takes the psql variables `db_name`, `owner_password` and `controller_password`. An empty password leaves a role's existing one alone. It must run after the schema exists. The installer feeds it on stdin with `\set`, because `psql -c` does not interpolate variables, `-v` would show passwords in `ps`, and the `postgres` account may not be able to read the script's directory.

The schema is created by `push_schema` on first use, not migrated. A model change needs the tables altered by hand.

PostgreSQL's default `sslmode=prefer` neither guarantees encryption nor verifies the server. `sslrootcert` is required with `verify-ca` and `verify-full`, because the driver does not fall back to `~/.postgresql/root.crt`. `system` uses the OS trust store.

A SQLite file holds every agent key. `connect::secure_sqlite_file` creates a missing file mode `0600` and refuses one with any "other" permission bit. Group access is allowed, because that is how the admin group shares it. `sqlite::memory:` is refused, because the controller and admin tool are separate processes. `sqlite://name` is refused because `name` is a host, not a path. `/var/lib/starfish` is setgid `2770`, so a journal an administrator creates keeps the group. The unit opens it with `ReadWritePaths=` rather than `StateDirectory=`, which would reset the group on every start.

### systemd units

The agent's sandbox cannot be tightened. The helper inherits the unit's namespace, so each of these silently breaks account management:

| Setting | Breaks |
| --- | --- |
| `ProtectHome=yes` | Writing `authorized_keys` |
| `ProtectSystem=strict` | `useradd` locking `/etc/passwd` |
| `NoNewPrivileges=yes` | `sudo` |

`test-systemd` pins all three off. The controller changes nothing on the host, so its unit uses `ProtectSystem=strict`, `ProtectHome=yes`, `NoNewPrivileges=yes` and an empty `CapabilityBoundingSet`. That is why TLS files under `/home` are copied into `/etc/starfish`.

`/run` is root only, so the controller's socket is in `RuntimeDirectory=starfishd` at `/run/starfishd/starfishd.sock`. `deploy/starfishd.tmpfiles` links `/run/starfishd.sock` to it on every boot, so `starfish-admin` finds it at its default path.

The controller hands its socket to `admin_socket_group` with `chown`, which the kernel only allows for a group the process is in. The installer therefore writes a `SupplementaryGroups=` drop-in. Without it the controller fails on the socket and restarts forever.

### Configuration

`starfishd` and `starfish-agent` merge a TOML file and the command line with figment, command line winning. `database_url` / `--database` was once `sql_server` / `--sql-server`, which are still read. `sql_server` is a separate field rather than a serde alias, so that a file with one name and a command line with the other does not become a duplicate-field error. Both binaries use `single-instance`, which is why `end_to_end` is a single test.

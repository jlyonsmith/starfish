# Starfish

Starfish manages user accounts on a fleet of Ubuntu or Debian hosts from one database. For each host it maintains:

- **Accounts.** It creates, renames and deletes them. Each account has a home directory, `/bin/bash` and no password.
- **SSH keys.** Each user's `~/.ssh/authorized_keys` holds exactly the keys in the database.
- **Sudo.** Users granted sudo get password-less `sudo` through the `starfish-sudo` group.
- **Group membership.** Users are added to and removed from existing Linux groups.

You record people, keys and access in the database with `starfish-admin`. A controller, `starfishd`, sends each host its configuration over a WebSocket. An agent on each host, `starfish-agent`, applies it.

Starfish does not set passwords, and it does not create or delete Linux groups.

- [Concepts](#concepts)
- [Install the controller](#install-the-controller)
- [Add hosts](#add-hosts)
- [Reference](#reference)

Building and testing Starfish yourself is covered in [DEVELOPER.md](DEVELOPER.md).

## Concepts

| Term | Meaning |
| --- | --- |
| **User** | A person. Their alias is their login name on every host. They have any number of SSH keys. |
| **Host group** | A set of hosts, and the users who get accounts on all of them. |
| **Membership** | A user in a host group, with sudo or not, and a list of Linux groups to join on its hosts. |
| **Host** | A machine running the agent. It belongs to one host group, and authenticates with a 16-character agent key. |

## Install the controller

The controller runs on one Ubuntu or Debian machine with systemd, on `aarch64` or `x86_64`. Agents connect to it on port 9600, so open that port to your hosts.

### 1. Choose a database

| | PostgreSQL | SQLite |
| --- | --- | --- |
| Server needed | Yes, local or remote | No |
| Controller's access | Read everything, write only heartbeat times | Read and write everything |
| Who can administer | Anyone with a database login in `starfish_admins`, from any machine | Members of the admin group, on the controller's machine |

Anyone who can write to the database can give themselves sudo on every host. With PostgreSQL, a compromised controller cannot do that. With SQLite, it can. Use PostgreSQL unless a single machine with a few trusted administrators is all you need. There is no tool to move data between the two.

For a local PostgreSQL, install it first:

```sh
sudo apt install postgresql
```

### 2. Choose `ws://` or `wss://`

Agents connect over a WebSocket. Without TLS (`ws://`), agent keys and each host's configuration cross the network unencrypted, and an attacker on the network can impersonate the controller and give themselves accounts. Use `wss://` unless every host is on a network you trust.

For `wss://` the controller needs a certificate and its private key, as local PEM files. Get them in one of these two ways.

#### Certbot

Use this when the controller has a public DNS name. Agents trust the certificate without any setup.

1. Get the certificate. `--standalone` needs port 80 reachable from the internet. Use a DNS plugin otherwise.

   ```sh
   sudo apt install certbot
   sudo certbot certonly --standalone -d starfish.example.com
   ```

2. The controller runs as the `starfishd` account, which cannot read `/etc/letsencrypt`. Create the account now, as the installer would, and a deploy hook that opens the certificate to it after every renewal:

   ```sh
   sudo adduser --system --group --no-create-home --shell /usr/sbin/nologin starfishd
   sudo tee /etc/letsencrypt/renewal-hooks/deploy/starfishd.sh > /dev/null <<'EOF'
   #!/bin/sh
   chgrp starfishd /etc/letsencrypt/live /etc/letsencrypt/archive
   chmod 0750 /etc/letsencrypt/live /etc/letsencrypt/archive
   chgrp starfishd /etc/letsencrypt/archive/*/privkey*.pem
   chmod 0640 /etc/letsencrypt/archive/*/privkey*.pem
   # Restarts the controller only if it is running; it is not yet on first use.
   systemctl try-reload-or-restart starfishd 2> /dev/null || true
   EOF
   sudo chmod 0755 /etc/letsencrypt/renewal-hooks/deploy/starfishd.sh
   sudo /etc/letsencrypt/renewal-hooks/deploy/starfishd.sh
   ```

3. When installing, give these paths:

   ```text
   /etc/letsencrypt/live/starfish.example.com/fullchain.pem
   /etc/letsencrypt/live/starfish.example.com/privkey.pem
   ```

   The controller then reads them where they are, and renewals need no further steps.

#### Private CA

Use this for an internal name, or when you don't want a public certificate. Every agent must be given the CA's certificate when it is installed.

1. Create the CA once, on a machine you trust. Keep `ca.key` secret. Anyone holding it can impersonate the controller.

   ```sh
   openssl req -x509 -new -noenc -newkey ec -pkeyopt ec_paramgen_curve:P-256 \
       -keyout ca.key -out ca.crt -days 3650 -subj "/CN=Starfish CA" \
       -addext "basicConstraints=critical,CA:TRUE" \
       -addext "keyUsage=critical,keyCertSign,cRLSign"
   ```

2. Issue the controller's certificate. The DNS name must be the one agents will use in the controller URL.

   ```sh
   openssl req -new -noenc -newkey ec -pkeyopt ec_paramgen_curve:P-256 \
       -keyout server.key -out server.csr -subj "/CN=starfish.example.com"
   printf 'subjectAltName=DNS:starfish.example.com\nextendedKeyUsage=serverAuth\nbasicConstraints=critical,CA:FALSE\n' \
       > server.ext
   openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial \
       -out server.crt -days 825 -extfile server.ext
   ```

3. Copy `server.crt` and `server.key` to your home directory on the controller and give their names when installing; a relative path is looked for in your home directory, and Tab completes it. The installer copies them into `/etc/starfish`, because the controller cannot read files under `/home`. To replace them later, run the installer again with `--tls-cert` and `--tls-key`.

4. Make `ca.crt` available to the agents. Either copy it to each host, or publish it at an `https://` URL, for example behind Cloudflare. It is a public certificate, not a secret. Note its fingerprint, which the agent installer prints for you to compare:

   ```sh
   openssl x509 -noout -fingerprint -sha256 -in ca.crt
   ```

### 3. Install

Releases are on [GitHub](https://github.com/jlyonsmith/starfish/releases), as `starfish-controller-<version>-<arch>.deb` and `starfish-agent-<version>-<arch>.deb`. `<arch>` is what `uname -m` prints.

The commands below install the latest release. To install a specific one, set `VERSION` to its tag from the releases page, such as `v0.7.0`, instead of looking it up.

```sh
# Latest release.  For a specific one, set it instead: VERSION=v0.7.0
VERSION=$(basename "$(curl -fsSLo /dev/null -w '%{url_effective}' https://github.com/jlyonsmith/starfish/releases/latest)")
curl -fsSLO "https://github.com/jlyonsmith/starfish/releases/download/$VERSION/starfish-controller-$VERSION-$(uname -m).deb"
sudo apt install "./starfish-controller-$VERSION-$(uname -m).deb"
```

The package runs `/usr/lib/starfish-controller/install-controller.sh`. It asks for:

- the database: `postgresql` or `sqlite`, and for PostgreSQL its host, port and database name,
- the address to listen on (default `0.0.0.0:9600`),
- the TLS certificate and key (leave blank for `ws://`),
- the admin group (default `starfish-admins`), whose members can run `starfish-admin refresh`. With SQLite they can also run every other `starfish-admin` command.

Then it creates the `starfishd` account, the database and schema, the database roles and their passwords, the configuration in `/etc/starfish/starfishd.conf`, and starts the `starfishd` service.

For an unattended install, pass the options in `STARFISH_INSTALL_ARGS`, with absolute paths:

```sh
sudo STARFISH_INSTALL_ARGS="--sqlite --tls-cert /etc/letsencrypt/live/starfish.example.com/fullchain.pem --tls-key /etc/letsencrypt/live/starfish.example.com/privkey.pem" \
    apt install "./starfish-controller-$VERSION-$(uname -m).deb"
```

Check that it is running:

```sh
journalctl -u starfishd -f
```

### 4. Set up administrators

Add each administrator to the admin group. They must log in again to pick up the group.

```sh
sudo usermod -aG starfish-admins <user>
```

**SQLite.** Group membership is all they need. Run `starfish-admin` on the controller's machine:

```sh
export STARFISH_DATABASE_URL=sqlite:///var/lib/starfish/starfish.db
```

**PostgreSQL.** Each administrator also needs their own database login in the `starfish_admins` role. On the controller's machine, with a local PostgreSQL, name it after their Linux account so it needs no password:

```sh
sudo -u postgres psql -d starfish -c 'CREATE ROLE <user> LOGIN IN ROLE starfish_admins'
export STARFISH_DATABASE_URL='postgresql:///starfish?host=/var/run/postgresql'
```

For a remote PostgreSQL, give the role a password instead. Each administrator keeps it in a file only they can read (mode `0600`):

```sh
export STARFISH_DATABASE_URL='postgresql://<user>@db.example.com:5432/starfish?sslmode=verify-full&sslrootcert=system'
export STARFISH_PASSWORD_FILE=~/.starfish.password
```

Check access with:

```sh
starfish-admin user list
```

## Add hosts

Every step except installing the agent runs on the controller's machine, as an administrator.

### 1. Create a host group

```sh
starfish-admin host-group add web
```

### 2. Add users

The alias becomes the login name on every host.

```sh
starfish-admin user add ada --first-name Ada --last-name Lovelace \
    --email ada@example.com --ssh-key "laptop:ssh-ed25519 AAAAC3Nz... ada@laptop"
starfish-admin user add-key ada --name desktop --key "ssh-ed25519 AAAAC3Nz... ada@desktop"
```

A user with no keys gets an account they cannot log in to.

### 3. Give users access to the host group

```sh
starfish-admin host-group add-user web --alias ada --sudoer --security-group developers,docker
```

`--sudoer` grants password-less sudo. `--security-group` names Linux groups to put the user in. Those groups must already exist on the hosts. Starfish does not create them, and reports a missing one as a warning.

### 4. Add a host

```sh
starfish-admin host add web-1 --host-group web
```

This prints the host's agent key. The name is a label. The key is what identifies the host. Show the key again with `starfish-admin host show web-1`.

### 5. Install the agent

On the host:

```sh
# Latest release.  For a specific one, set it instead: VERSION=v0.7.0
VERSION=$(basename "$(curl -fsSLo /dev/null -w '%{url_effective}' https://github.com/jlyonsmith/starfish/releases/latest)")
curl -fsSLO "https://github.com/jlyonsmith/starfish/releases/download/$VERSION/starfish-agent-$VERSION-$(uname -m).deb"
sudo apt install "./starfish-agent-$VERSION-$(uname -m).deb"
```

The agent and controller must be the same version. If the controller is not on the latest release, set `VERSION` to its version, which `starfishd --version` prints on the controller's machine. The package runs `/usr/lib/starfish-agent/install-agent.sh`, which asks for:

- the controller URL, e.g. `wss://starfish.example.com:9600`,
- the agent key from `host add`,
- for `wss://`, the CA certificate to trust. Leave it blank for a Certbot certificate. For a private CA, give a file on the host or an `https://` URL. The installer prints the certificate's subject and SHA-256 fingerprint. Check them against your CA.

For an unattended install:

```sh
sudo STARFISH_INSTALL_ARGS="--controller-url wss://starfish.example.com:9600 --agent-key <key> --ca-cert https://pki.example.com/ca.crt" \
    apt install "./starfish-agent-$VERSION-$(uname -m).deb"
```

The agent connects, receives its configuration and creates the accounts. Check with:

```sh
journalctl -u starfish-agent -f        # on the host
starfish-admin host list               # on the controller: Health is OK
```

### 6. Push changes

Hosts receive their configuration when their agent connects, and when you refresh them. After changing anything, run:

```sh
starfish-admin refresh          # every host
starfish-admin refresh web-1    # one host
```

## Reference

### Commands

All commands take `--help`.

| Task | Command |
| --- | --- |
| List users, host groups, hosts | `user list`, `host-group list`, `host list` |
| Show one in detail | `user show <alias>`, `host-group show <name>`, `host show <hostname>` |
| Change a user's alias, name or email | `user update <alias> [--new-alias ...] [--first-name ...] [--last-name ...] [--email ...]` |
| Add or remove a key | `user add-key <alias> --name <label> --key <key>`, `user remove-key <alias> --name <label>` |
| Change sudo or groups | `host-group update-user <group> --alias <alias> [--sudoer] [--security-group ...]` |
| Take a user off a host group's hosts | `host-group remove-user <group> --alias <alias>` |
| Remove a user everywhere | `user remove <alias>` |
| Move or rename a host | `host update <hostname> [--host-group <group>] [--new-hostname <name>]` |
| Replace an agent key | `host rekey <hostname>`, then re-run the agent installer with `--agent-key` |
| Remove a host or an empty host group | `host remove <hostname>`, `host-group remove <name>` |
| Push changes now | `refresh [hostname]` |

`update-user` replaces the membership's settings. Leaving out `--sudoer` revokes sudo, and the groups given replace the previous list.

### What a sync does to a host

Starfish marks every account it manages with `STARFISH-<id>` in the last field of its `GECOS`. It never touches an account without that mark, unless the configuration names it.

- **Users no longer in the configuration are deleted, with their home directories.** That happens when a user is removed from the host group or the database, and to the old group's users when a host moves to another host group. The controller logs each deletion as a warning.
- **A changed alias renames the account.** The uid and home directory are kept.
- **An existing, unmarked account with a configured alias is taken over** and marked. The agent logs a warning naming it.
- **`authorized_keys` is overwritten** with exactly the keys in the database. Local edits are lost.
- **Group membership is added and removed** only for groups named in the host group's configuration, plus `starfish-sudo`. Membership of any other group is left alone.
- **Sudo** is membership of `starfish-sudo`, which `/etc/sudoers.d/starfish-sudo` grants `NOPASSWD: ALL`. Ubuntu's own `sudo` group is not used, because managed accounts have no password.
- **A configured group that a host lacks** is reported as missing. The rest of the configuration is still applied.
- **A group is managed only while some member of the host group lists it.** When the last user with a group loses it, the group is no longer sent, so that user stays in it on the hosts. Remove them by hand with `sudo gpasswd -d <user> <group>`.

Each user and group succeeds or fails on its own, and the controller logs the results.

### Controller configuration: `/etc/starfish/starfishd.conf`

| Key | Default | Meaning |
| --- | --- | --- |
| `database_url` | none | `postgresql://user@host:port/db` or `sqlite:///absolute/path.db` |
| `password_file` | none | File holding the PostgreSQL password, mode `0600` |
| `listen` | `0.0.0.0:9600` | Address agents connect to |
| `tls_cert`, `tls_key` | none | PEM certificate chain and key. Both, or neither for `ws://` |
| `admin_socket` | `/run/starfishd.sock` | The installer sets `/run/starfishd/starfishd.sock`. A link at the default path points to it. |
| `admin_socket_group` | none | Group allowed to use the socket. Without one, only `starfishd` can. |
| `log_level` | `info` | `error`, `warn`, `info`, `debug` or `trace` |

Command line options override the file. After editing it, run `sudo systemctl restart starfishd`, or re-run the installer with new options.

For a remote PostgreSQL the installer adds `?sslmode=verify-full&sslrootcert=system`, so the connection is encrypted and the server's certificate is checked. The driver's default, `prefer`, does neither reliably.

### Agent configuration: `/etc/starfish/starfish_agent.conf`

| Key | Default | Meaning |
| --- | --- | --- |
| `controller_url` | none | `ws://` or `wss://` address of the controller |
| `agent_key` | none | The key from `host add` |
| `heartbeat_secs` | `300` | Seconds between heartbeats. The controller caps it at an hour. |
| `log_level` | `info` | `error`, `warn`, `info`, `debug` or `trace` |

The file is readable only by root and the `starfish` account, because it holds the agent key.

### Installer options

Both installers are in `/usr/lib/starfish-controller` and `/usr/lib/starfish-agent`, and can be run again at any time from any directory. They change only what differs, and restart the service only when something it uses changed. With no options, they reuse the existing configuration.

`install-controller.sh`:

| Option | Meaning |
| --- | --- |
| `--sqlite` | Use `/var/lib/starfish/starfish.db` instead of PostgreSQL |
| `--sql-host`, `--sql-port`, `--sql-database` | PostgreSQL server and database (defaults: `localhost`, `5432`, `starfish`) |
| `--superuser NAME` | PostgreSQL superuser to create the database with (default `postgres`). A remote one is asked for its password, or reads `PGPASSWORD`. |
| `--listen ADDR:PORT` | Address to serve agents on |
| `--tls-cert PATH`, `--tls-key PATH` | Certificate chain and key for `wss://`. A relative path or `~/` is looked for in the working directory, then in the home directory of the user running `sudo`. |
| `--admin-socket-group G` | Admin group, or `-` for none |
| `--log-level LEVEL` | Controller log level |
| `--skip-database` | Leave the database alone |
| `--non-interactive` | Never prompt |

`install-agent.sh`:

| Option | Meaning |
| --- | --- |
| `--controller-url URL` | `ws://` or `wss://` address of the controller |
| `--agent-key KEY` | The key from `host add` |
| `--ca-cert PATH\|URL` | CA certificate to add to the system trust store. Redirects are followed to `https://` addresses only. |
| `--heartbeat-secs N` | Seconds between heartbeats |
| `--log-level LEVEL` | Agent log level |
| `--non-interactive` | Never prompt |

### Packages

| Situation | What the package does |
| --- | --- |
| First install, from a terminal | Runs the installer interactively |
| First install with `STARFISH_INSTALL_ARGS` | Runs the installer with those options. They are split on whitespace, and run from `/`. |
| First install, no terminal and no options | Unpacks only, and prints the installer command to run |
| Upgrade | Runs the installer non-interactively with the existing configuration, and restarts the service |
| Installer fails | Prints the error. The package still counts as installed. Fix the problem and run the installer again. |
| `apt remove` | Stops the service, and deletes the binaries, unit and, for the agent, the sudo rules. Managed users lose sudo. |
| `apt purge` | Also deletes that package's files in `/etc/starfish`: its configuration, and for the controller the database passwords and copied TLS files |

Accounts and groups Starfish created, installed CA certificates and the database are never deleted.

To upgrade, install the new package. Upgrade the controller first, then its agents, with the same `VERSION`. For the controller, use `starfish-controller` in place of `starfish-agent`:

```sh
# Latest release.  For a specific one, set it instead: VERSION=v0.7.0
VERSION=$(basename "$(curl -fsSLo /dev/null -w '%{url_effective}' https://github.com/jlyonsmith/starfish/releases/latest)")
curl -fsSLO "https://github.com/jlyonsmith/starfish/releases/download/$VERSION/starfish-agent-$VERSION-$(uname -m).deb"
sudo apt install "./starfish-agent-$VERSION-$(uname -m).deb"
```

### Host status

Each heartbeat tells the controller when to expect the next one. `starfish-admin host list` and `host show` report each host's health as `OK`, `Overdue` (a heartbeat is more than 60 seconds late) or `Unknown` (never connected). Nothing alerts you to an overdue host.

A disconnected agent retries with a delay that doubles from 1 to 60 seconds, including when its key is rejected. Fixing the key in the database is enough to bring it back.

### Files

| Path | What |
| --- | --- |
| `/usr/local/bin/starfishd`, `/usr/local/bin/starfish-admin` | Controller and admin tool |
| `/etc/starfish/starfishd.conf` | Controller configuration. Releases up to v0.8.0 put it in `/etc/starfishd.conf`; installing a newer one moves it. |
| `/etc/starfish/` | Database passwords, and TLS files the installer copied |
| `/var/lib/starfish/starfish.db` | SQLite database |
| `/usr/local/bin/starfish-agent` | Agent, run as the `starfish` account |
| `/usr/local/lib/starfish/starfish-sync` | Helper that changes the host, run as root through sudo |
| `/etc/sudoers.d/starfish` | Lets the `starfish` account run the helper |
| `/etc/sudoers.d/starfish-sudo` | Password-less sudo for `starfish-sudo` |
| `/etc/starfish/starfish_agent.conf` | Agent configuration. Releases up to v0.8.0 put it in `/etc/starfish_agent.conf`; installing a newer one moves it. |
| `/usr/local/share/ca-certificates/` | CA certificates the agent installer added |

### Limitations

- The database schema is created once and never migrated. A schema change needs the tables updated by hand.
- Passwords cannot be set.
- Starfish runs only on Ubuntu and Debian.

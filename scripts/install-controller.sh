#!/usr/bin/env bash
# Installs the Starfish controller: an unprivileged service account, a database
# owned by `starfish_owner`, and a `starfishd` role that can read everything and
# write three heartbeat columns, as "Database access" in DEVELOPER.md describes.
#
# With --sqlite it uses a SQLite file in /var/lib/starfish instead, shared
# between the controller and the admin group through the file's group.  There
# are no roles then, and nothing in PostgreSQL is touched.
#
# The binaries and the deployment files are expected beside this script, which
# is how the release archive is laid out:
#
#   starfishd  starfish-admin  starfishd.service  starfishd.tmpfiles
#   roles.sql  install-controller.sh
#
# The .deb packages stage them that way in /usr/lib/starfish-controller and run
# this script from there as their postinst.
#
# Safe to run again.  Everything is compared before it is written, the database
# is created only if it is missing, and roles.sql converges rather than failing
# on roles that already exist.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

CTL_BIN=/usr/local/bin/starfishd
ADMIN_BIN=/usr/local/bin/starfish-admin
ETC_DIR=/etc/starfish
CONF="$ETC_DIR/starfishd.conf"
# Where releases up to v0.8.0 put it.  Read when CONF does not exist yet, and
# removed once CONF has been written, so an upgrade moves it.
LEGACY_CONF=/etc/starfishd.conf
UNIT=/etc/systemd/system/starfishd.service
DROPIN_DIR=/etc/systemd/system/starfishd.service.d
TMPFILES=/etc/tmpfiles.d/starfishd.conf
SERVICE_USER=starfishd
OWNER_PW_FILE="$ETC_DIR/owner.password"
DB_PW_FILE="$ETC_DIR/db.password"
ETC_TLS_CERT="$ETC_DIR/server.crt"
ETC_TLS_KEY="$ETC_DIR/server.key"
ADMIN_SOCKET=/run/starfishd/starfishd.sock
# Fixed, because the unit names it in ReadWritePaths=.
SQLITE_DIR=/var/lib/starfish
SQLITE_DB="$SQLITE_DIR/starfish.db"

# postgresql or sqlite; decided by the flags, else the existing config, else
# asked.
DB_KIND=""
SQL_HOST=""
SQL_PORT=""
SQL_DATABASE=""
SUPERUSER=postgres
LISTEN=""
TLS_CERT=""
TLS_KEY=""
ADMIN_GROUP=""
LOG_LEVEL=""
SSL_MODE=""
INTERACTIVE=1
SKIP_DATABASE=0

usage() {
    cat <<'EOF'
Usage: install-controller.sh [options]

  --sqlite                 keep the database in a SQLite file,
                           /var/lib/starfish/starfish.db, instead of PostgreSQL
  --sql-host HOST          PostgreSQL server address (default: localhost)
  --sql-port PORT          PostgreSQL port (default: 5432)
  --sql-database NAME      database to use or create (default: starfish)
  --superuser NAME         PostgreSQL superuser to create it with
                           (default: postgres)
  --listen ADDR:PORT       address to serve agents on (default: 0.0.0.0:9600)
  --tls-cert PATH          PEM certificate chain, to serve wss://
  --tls-key PATH           PEM private key matching the certificate
                           A relative path is looked for in the working
                           directory, then in the home directory of the user
                           running sudo; ~/ means that home too.  Both are
                           left where they are, and only copied into
                           /etc/starfish when the service account cannot read
                           them there.
  --admin-socket-group G   group allowed to run `starfish-admin refresh`
                           (default: starfish-admins; "-" for none)
  --log-level LEVEL        error, warn, info, debug or trace (default: info)
  --skip-database          do not touch PostgreSQL, or the SQLite file, at all
  --non-interactive        never prompt; use defaults and fail if one is missing
  -h, --help               this message

Values already in /etc/starfish/starfishd.conf are reused when a flag is omitted, so a
re-run with no arguments repairs an installation without changing it.
EOF
}

want_kind() {
    if [ -n "$DB_KIND" ] && [ "$DB_KIND" != "$1" ]; then
        printf -- '--sqlite cannot be combined with the --sql-* options\n' >&2
        exit 2
    fi
    DB_KIND=$1
}

while [ $# -gt 0 ]; do
    case $1 in
        --sqlite)       want_kind sqlite; shift ;;
        --sql-host)     want_kind postgresql; SQL_HOST=$2; shift 2 ;;
        --sql-port)     want_kind postgresql; SQL_PORT=$2; shift 2 ;;
        --sql-database) want_kind postgresql; SQL_DATABASE=$2; shift 2 ;;
        --superuser)    SUPERUSER=$2; shift 2 ;;
        --listen)       LISTEN=$2; shift 2 ;;
        --tls-cert)     TLS_CERT=$2; shift 2 ;;
        --tls-key)      TLS_KEY=$2; shift 2 ;;
        --admin-socket-group) ADMIN_GROUP=$2; shift 2 ;;
        --log-level)    LOG_LEVEL=$2; shift 2 ;;
        --skip-database) SKIP_DATABASE=1; shift ;;
        --non-interactive) INTERACTIVE=0; shift ;;
        -h|--help)      usage; exit 0 ;;
        *) printf 'Unknown option: %s\n\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
done

# --- output ----------------------------------------------------------------

CHANGES=0

info()    { printf '\n\033[32m==>\033[0m %s\n' "$*"; }
changed() { CHANGES=$((CHANGES + 1)); printf '  \033[33mchanged\033[0m  %s\n' "$*"; }
same()    { printf '  ok       %s\n' "$*"; }
note()    { printf '  note     %s\n' "$*"; }
fail()    { printf '\n\033[31mFAILED:\033[0m %s\n' "$*" >&2; exit 1; }

# Installs SRC at DEST unless an identical file is already there with the same
# owner and mode.  Returns 0 when it wrote something, so callers can tell
# whether a reload is needed.
install_file() {
    local src=$1 dest=$2 mode=$3 owner=$4 group=$5

    # The mode is compared as a number: `stat` prints 755 where the argument
    # here is 0755, and comparing those as strings makes every file look
    # different on every run.
    if [ -f "$dest" ] \
        && cmp -s "$src" "$dest" \
        && [ "$(stat -c '%U:%G' "$dest")" = "$owner:$group" ] \
        && [ "$((8#$(stat -c '%a' "$dest")))" -eq "$((8#$mode))" ]; then
        same "$dest"
        return 1
    fi

    # A source that is already the destination -- a certificate handed to us
    # at the very path we would copy it to, with the wrong owner or mode --
    # only needs those fixed; `install` refuses to copy a file onto itself.
    if [ "$src" -ef "$dest" ]; then
        chown "$owner:$group" "$dest"
        chmod "$mode" "$dest"
        changed "$dest"
        return 0
    fi

    install -o "$owner" -g "$group" -m "$mode" -D "$src" "$dest"
    changed "$dest"
}

conf_value() {
    local key=$1 file=$2
    [ -f "$file" ] || return 0
    sed -n "s/^${key} *= *\"\{0,1\}\([^\"]*\)\"\{0,1\} *$/\1/p" "$file" | head -1
}

prompt() {
    local var=$1 question=$2 default=${3:-} answer

    if [ "$INTERACTIVE" -eq 0 ]; then
        printf -v "$var" '%s' "$default"
        return
    fi

    if [ -n "$default" ]; then
        read -r -p "$question [$default]: " answer
        answer=${answer:-$default}
    else
        read -r -p "$question: " answer
    fi

    printf -v "$var" '%s' "$answer"
}

gen_password() { openssl rand -base64 32 | tr -d '=+/' | cut -c1-32; }

# --- finding files the user names --------------------------------------------
#
# Run from `apt install`, this script starts in /, not where the user is, so a
# bare file name means nothing and a typed ~ is not expanded by `read`.  A path
# is therefore looked for relative to the working directory and then to the
# home directory of whoever ran sudo, which is where an uploaded file lands.

invoking_home() {
    getent passwd "${SUDO_USER:-${USER:-root}}" | cut -d: -f6
}

# Prints the absolute path of the file RAW names, or returns 1.  Accepts
# surrounding whitespace and quotes, as a pasted or dragged path has, and ~/.
resolve_file() {
    local raw=$1 home path=""

    raw="${raw#"${raw%%[![:space:]]*}"}"
    raw="${raw%"${raw##*[![:space:]]}"}"
    case $raw in
        \"*\"|\'*\') raw=${raw:1:${#raw}-2} ;;
    esac
    [ -n "$raw" ] || return 1

    home=$(invoking_home)
    case $raw in
        "~/"*) path="$home/${raw#\~/}" ;;
        /*)    path=$raw ;;
        *)     path="$PWD/$raw"
               [ -f "$path" ] || [ -z "$home" ] || path="$home/$raw" ;;
    esac

    [ -f "$path" ] || return 1
    readlink -f -- "$path"
}

# Explains, on stderr, that WHAT (named RAW) was not found: where it was looked
# for, and the files of that KIND (cert or key) that are there instead.
explain_missing() {
    local what=$1 raw=$2 kind=$3 home places patterns
    home=$(invoking_home)

    if [ "$kind" = cert ]; then
        patterns=(-name '*.crt' -o -name '*.pem' -o -name '*.cer')
    else
        patterns=(-name '*.key' -o -name '*.pem')
    fi

    places=$PWD
    [ -z "$home" ] || [ "$home" = "$PWD" ] || places="$PWD or $home"
    printf '  no %s at %s (looked in %s)\n' "$what" "$raw" "$places" >&2

    local found
    found=$({
        find "$PWD" -maxdepth 1 -type f \( "${patterns[@]}" \) 2> /dev/null
        [ -z "$home" ] || find "$home" -maxdepth 2 -not -path '*/.*' \
            -type f \( "${patterns[@]}" \) 2> /dev/null
    } | sort -u | head -10)

    if [ -n "$found" ]; then
        printf '  these look like one:\n' >&2
        printf '%s\n' "$found" | sed 's/^/    /' >&2
    fi
}

# Prints what is wrong with PATH as the certificate (KIND cert), or as the key
# for TLS_CERT (KIND key), or nothing when it will do.  Checked here because
# the controller would otherwise start, fail on the file, and restart forever.
tls_problem() {
    local kind=$1 path=$2
    command -v openssl > /dev/null || return 0

    if [ "$kind" = cert ]; then
        openssl x509 -noout -in "$path" 2> /dev/null \
            || echo "$path is not a PEM certificate"
        return 0
    fi

    # An empty -passin makes a key with a passphrase fail rather than prompt;
    # the controller has no way to supply one either.
    if ! openssl pkey -noout -passin pass: -in "$path" 2> /dev/null; then
        echo "$path is not a PEM private key, or is protected by a passphrase"
    elif [ -n "$TLS_CERT" ] \
        && [ "$(openssl x509 -noout -pubkey -in "$TLS_CERT" 2> /dev/null)" \
            != "$(openssl pkey -pubout -passin pass: -in "$path" 2> /dev/null)" ]; then
        echo "$path is not the key for $TLS_CERT"
    fi
}

# Asks for a file of KIND until it is found and usable, or the answer is
# blank, and stores its absolute path in VAR.  Tab completes from the
# directory a relative answer would be looked for in first that is not /.
ask_file() {
    local var=$1 question=$2 kind=$3 what=$4 answer path problem dir home
    home=$(invoking_home)
    dir=$PWD
    [ "$dir" != / ] || [ -z "$home" ] || dir=$home

    while true; do
        answer=""
        pushd "$dir" > /dev/null
        read -e -r -p "$question: " answer || true
        popd > /dev/null

        if [ -z "${answer//[[:space:]]/}" ]; then
            printf -v "$var" '%s' ""
            return
        fi

        if ! path=$(resolve_file "$answer"); then
            explain_missing "$what" "$answer" "$kind"
            continue
        fi

        problem=$(tls_problem "$kind" "$path")
        if [ -n "$problem" ]; then
            printf '  %s\n' "$problem" >&2
            continue
        fi

        printf -v "$var" '%s' "$path"
        return
    done
}

# Whether the controller could actually open a file at this path.  Being
# readable by the service account is most of it, but the unit also sets
# ProtectHome=yes, which hides /home from it however friendly the mode is.
tls_reachable() {
    local path=$1

    case $path in
        /home/*) return 1 ;;
    esac

    sudo -u "$SERVICE_USER" test -r "$path"
}

is_local() {
    case $1 in
        localhost|127.0.0.1|::1) return 0 ;;
        *) return 1 ;;
    esac
}

# --- preconditions ----------------------------------------------------------

[ "$(id -u)" -eq 0 ] || fail "this must run as root"

command -v systemctl > /dev/null || fail "this host does not use systemd"

for file in starfishd starfish-admin starfishd.service starfishd.tmpfiles roles.sql; do
    [ -f "$SCRIPT_DIR/$file" ] || fail "$file is not beside this script, in $SCRIPT_DIR"
done

if command -v file > /dev/null; then
    case "$(file -b "$SCRIPT_DIR/starfishd")" in
        *ELF*) ;;
        *) fail "starfishd is not a Linux executable" ;;
    esac
fi

# --- settings ---------------------------------------------------------------

info "Configuration"

# Anything already configured is the default, so a re-run with no flags is a
# no-op rather than a reset.  `sql_server` is the old name for `database_url`,
# still read so an older installation is picked up; it is rewritten under the
# new name.
# The configuration the existing values come from: the current one, or one
# left at the old path by an earlier release.
CONF_IN=$CONF
[ -f "$CONF_IN" ] || [ ! -f "$LEGACY_CONF" ] || CONF_IN=$LEGACY_CONF

EXISTING_URL=$(conf_value database_url "$CONF_IN")
[ -n "$EXISTING_URL" ] || EXISTING_URL=$(conf_value sql_server "$CONF_IN")

case $EXISTING_URL in
    sqlite:*)
        if [ "$DB_KIND" = "postgresql" ]; then
            note "switching from SQLite to PostgreSQL; nothing in $SQLITE_DB is copied over"
        fi
        [ -n "$DB_KIND" ] || DB_KIND=sqlite
        EXISTING_URL=""
        ;;
    ?*)
        if [ "$DB_KIND" = "sqlite" ]; then
            note "switching from PostgreSQL to SQLite; nothing in the database is copied over"
        fi
        [ -n "$DB_KIND" ] || DB_KIND=postgresql
        ;;
esac

if [ -z "$DB_KIND" ]; then
    if [ "$INTERACTIVE" -eq 1 ]; then
        printf '\n  PostgreSQL lets the controller run with read-only access to everything\n'
        printf '  but three heartbeat columns.  SQLite needs no database server, but the\n'
        printf '  controller can then write every table, and administrators must work on\n'
        printf '  this machine.\n'
        prompt DB_KIND "  Database (postgresql or sqlite)" postgresql
    else
        DB_KIND=postgresql
    fi
fi

case $DB_KIND in
    postgresql|sqlite) ;;
    *) fail "the database must be postgresql or sqlite, not '$DB_KIND'" ;;
esac

if [ -n "$EXISTING_URL" ]; then
    rest=${EXISTING_URL#*://}
    rest=${rest#*@}
    hostport=${rest%%/*}
    dbpart=${rest#*/}
    [ -n "$SQL_HOST" ] || SQL_HOST=${hostport%%:*}
    [ -n "$SQL_PORT" ] || { [ "$hostport" = "${hostport%:*}" ] || SQL_PORT=${hostport##*:}; }
    [ -n "$SQL_DATABASE" ] || SQL_DATABASE=${dbpart%%\?*}
fi

[ -n "$LISTEN" ] || LISTEN=$(conf_value listen "$CONF_IN")
[ -n "$TLS_CERT" ] || TLS_CERT=$(conf_value tls_cert "$CONF_IN")
[ -n "$TLS_KEY" ] || TLS_KEY=$(conf_value tls_key "$CONF_IN")
[ -n "$ADMIN_GROUP" ] || ADMIN_GROUP=$(conf_value admin_socket_group "$CONF_IN")
[ -n "$LOG_LEVEL" ] || LOG_LEVEL=$(conf_value log_level "$CONF_IN")

if [ "$DB_KIND" = "postgresql" ]; then
    [ -n "$SQL_HOST" ] || prompt SQL_HOST "PostgreSQL server address" localhost
    [ -n "$SQL_PORT" ] || prompt SQL_PORT "PostgreSQL port" 5432
    [ -n "$SQL_DATABASE" ] || prompt SQL_DATABASE "Database name" starfish
fi
[ -n "$LISTEN" ] || prompt LISTEN "Address to serve agents on" 0.0.0.0:9600

# Two security choices worth stopping for.  Both default to the safer answer.
if [ -z "$TLS_CERT" ] && [ "$INTERACTIVE" -eq 1 ]; then
    printf '\n  Without a certificate the controller serves plain ws://, and agent\n'
    printf '  traffic (including configuration) crosses the network in the clear.\n'
    printf '  A relative path is looked for in %s, then in %s;\n' "$PWD" "$(invoking_home)"
    printf '  Tab completes it.\n'
    ask_file TLS_CERT "  PEM certificate chain (blank for plain ws://)" cert certificate

    if [ -n "$TLS_CERT" ]; then
        ask_file TLS_KEY "  PEM private key" key key
        [ -n "$TLS_KEY" ] || fail "a TLS certificate and key are needed together, or neither"
    fi
fi

if [ -z "$ADMIN_GROUP" ] && [ "$INTERACTIVE" -eq 1 ]; then
    printf '\n  The admin socket is mode 0600 unless it belongs to a group, so only\n'
    printf '  root could run `starfish-admin refresh`.  Naming a group lets\n'
    printf '  administrators with their own accounts do it.\n'
    if [ "$DB_KIND" = "sqlite" ]; then
        printf '  With SQLite the group also owns the database file, so its members\n'
        printf '  can run every other `starfish-admin` command too.\n'
    fi
    prompt ADMIN_GROUP "  Group for the admin socket (\"-\" for none)" starfish-admins
fi

[ "$ADMIN_GROUP" != "-" ] || ADMIN_GROUP=""

if [ -n "$TLS_CERT" ] || [ -n "$TLS_KEY" ]; then
    [ -n "$TLS_CERT" ] && [ -n "$TLS_KEY" ] \
        || fail "a TLS certificate and key are needed together, or neither"

    # Resolved to absolute paths, which is also what goes in the configuration.
    raw=$TLS_CERT
    TLS_CERT=$(resolve_file "$raw") \
        || { explain_missing certificate "$raw" cert; fail "no such certificate: $raw"; }
    raw=$TLS_KEY
    TLS_KEY=$(resolve_file "$raw") \
        || { explain_missing key "$raw" key; fail "no such key: $raw"; }

    problem=$(tls_problem cert "$TLS_CERT")
    [ -z "$problem" ] || fail "$problem"
    problem=$(tls_problem key "$TLS_KEY")
    [ -z "$problem" ] || fail "$problem"
fi

# `prefer` encrypts when the server offers it but never checks who answered, so
# a remote database is asked for a verified connection instead.
if [ "$DB_KIND" = "sqlite" ] || is_local "$SQL_HOST"; then
    SSL_MODE=""
else
    SSL_MODE="?sslmode=verify-full&sslrootcert=system"
fi

if [ "$DB_KIND" = "sqlite" ]; then
    DATABASE_URL="sqlite://$SQLITE_DB"
else
    DATABASE_URL="postgresql://$SERVICE_USER@$SQL_HOST:$SQL_PORT/$SQL_DATABASE$SSL_MODE"
fi

# The group the SQLite file and its directory belong to: the admin group when
# there is one, so its members can write the database, else the controller's
# own, which leaves only it and root.
SQLITE_GROUP=${ADMIN_GROUP:-$SERVICE_USER}

if [ "$SKIP_DATABASE" -eq 0 ] && [ "$DB_KIND" = "postgresql" ]; then
    command -v psql > /dev/null \
        || fail "psql is not installed (apt install postgresql-client), or use --skip-database"
    command -v openssl > /dev/null || fail "openssl is not installed"
fi

printf '  database    %s\n' "$DATABASE_URL"
printf '  listen      %s (%s)\n' "$LISTEN" "$([ -n "$TLS_CERT" ] && echo wss:// || echo ws://)"
printf '  admin group %s\n' "${ADMIN_GROUP:-none, so the socket is 0600}"

# --- the service account ----------------------------------------------------

info "Service account"

if getent passwd "$SERVICE_USER" > /dev/null; then
    same "user $SERVICE_USER"
else
    adduser --system --group --no-create-home --shell /usr/sbin/nologin "$SERVICE_USER"
    changed "user $SERVICE_USER"
fi

# The controller refuses to start if this group does not exist, rather than
# falling back to something more open.
if [ -n "$ADMIN_GROUP" ]; then
    if getent group "$ADMIN_GROUP" > /dev/null; then
        same "group $ADMIN_GROUP"
    else
        groupadd --system "$ADMIN_GROUP"
        changed "group $ADMIN_GROUP"
    fi
fi

# Holds the password files, so it is readable by the service account and root
# and nobody else.
# Shared with the agent's configuration on a host that runs both, so the
# directory is open and every file in it is protected by its own mode: the
# passwords 0600, the key and the configuration 0640 to the service account.
if [ -d "$ETC_DIR" ] && [ "$(stat -c '%U:%G %a' "$ETC_DIR")" = "root:root 755" ]; then
    same "$ETC_DIR"
else
    install -o root -g root -m 0755 -d "$ETC_DIR"
    changed "$ETC_DIR"
fi

# --- binaries ---------------------------------------------------------------

info "Binaries"

# A new controller binary needs the service restarting to take effect; the
# admin tool is run fresh every time.
bin_changed=0
install_file "$SCRIPT_DIR/starfishd" "$CTL_BIN" 0755 root root && bin_changed=1 || true
install_file "$SCRIPT_DIR/starfish-admin" "$ADMIN_BIN" 0755 root root || true

# --- the database -----------------------------------------------------------

if [ "$SKIP_DATABASE" -eq 1 ]; then
    info "Database (skipped)"
    note "--skip-database was given; nothing in the database was touched"
elif [ "$DB_KIND" = "sqlite" ]; then
    info "Database"

    # Setgid, so a journal an administrator's `starfish-admin` creates beside
    # the database lands in the same group as the database itself, and the
    # controller can still open it.
    if [ -d "$SQLITE_DIR" ] \
        && [ "$(stat -c '%U:%G %a' "$SQLITE_DIR")" = "$SERVICE_USER:$SQLITE_GROUP 2770" ]; then
        same "$SQLITE_DIR"
    else
        install -o "$SERVICE_USER" -g "$SQLITE_GROUP" -m 2770 -d "$SQLITE_DIR"
        # `install -d` leaves an existing directory's mode alone.
        chown "$SERVICE_USER:$SQLITE_GROUP" "$SQLITE_DIR"
        chmod 2770 "$SQLITE_DIR"
        changed "$SQLITE_DIR"
    fi

    # Made here, empty, with the right owner and mode, rather than left to the
    # first process to open it: that would be root running init-db below, and
    # the file would be root's.  Both tools refuse it if others can read it,
    # because it holds every agent's key.
    if [ -f "$SQLITE_DB" ] \
        && [ "$(stat -c '%U:%G %a' "$SQLITE_DB")" = "$SERVICE_USER:$SQLITE_GROUP 660" ]; then
        same "$SQLITE_DB"
    else
        [ -f "$SQLITE_DB" ] || install -o "$SERVICE_USER" -g "$SQLITE_GROUP" -m 0660 /dev/null "$SQLITE_DB"
        chown "$SERVICE_USER:$SQLITE_GROUP" "$SQLITE_DB"
        chmod 0660 "$SQLITE_DB"
        changed "$SQLITE_DB"
    fi

    # The schema is created, not migrated, so this runs once.  A database
    # SQLite has never written to is an empty file.
    if [ -s "$SQLITE_DB" ]; then
        same "schema in $SQLITE_DB"
    else
        "$ADMIN_BIN" --database "$DATABASE_URL" init-db > /dev/null
        changed "schema in $SQLITE_DB"
    fi
else
    info "Database"

    # Passwords are generated once and then reused, so a re-run converges on the
    # same roles instead of rotating credentials the controller is using.
    if [ -f "$OWNER_PW_FILE" ]; then
        same "$OWNER_PW_FILE"
    else
        (umask 077 && gen_password > "$OWNER_PW_FILE")
        changed "$OWNER_PW_FILE"
    fi
    chown root:root "$OWNER_PW_FILE"
    chmod 0600 "$OWNER_PW_FILE"

    if [ -f "$DB_PW_FILE" ]; then
        same "$DB_PW_FILE"
    else
        (umask 077 && gen_password > "$DB_PW_FILE")
        changed "$DB_PW_FILE"
    fi
    # The controller reads this as itself, and both tools refuse a password file
    # that anyone else can read, so it is 0600 owned by the service account.
    chown "$SERVICE_USER:$SERVICE_USER" "$DB_PW_FILE"
    chmod 0600 "$DB_PW_FILE"

    OWNER_PASSWORD=$(cat "$OWNER_PW_FILE")
    DB_PASSWORD=$(cat "$DB_PW_FILE")

    # A local superuser authenticates by peer over the Unix socket, which is how
    # Ubuntu ships PostgreSQL; a remote one needs a password.
    if is_local "$SQL_HOST"; then
        getent passwd "$SUPERUSER" > /dev/null \
            || fail "there is no local '$SUPERUSER' account; is PostgreSQL installed here?"
        psql_super() { sudo -u "$SUPERUSER" psql -v ON_ERROR_STOP=1 -X -q "$@"; }
    else
        if [ -z "${PGPASSWORD:-}" ] && [ "$INTERACTIVE" -eq 1 ]; then
            read -r -s -p "  Password for $SUPERUSER@$SQL_HOST: " PGPASSWORD
            printf '\n'
            export PGPASSWORD
        fi
        psql_super() {
            psql -v ON_ERROR_STOP=1 -X -q \
                -h "$SQL_HOST" -p "$SQL_PORT" -U "$SUPERUSER" "$@"
        }
    fi

    psql_super -d postgres -c 'SELECT 1' > /dev/null \
        || fail "cannot connect to PostgreSQL as $SUPERUSER"

    # The owner has to exist before the database can be owned by it, and before
    # `init-db` can create tables as it.
    #
    # Fed on standard input rather than with -c, because psql only interpolates
    # :variables in input it reads, and the password must not be pasted into the
    # command line where `ps` would show it.
    psql_super -d postgres -v pw="$OWNER_PASSWORD" -f - > /dev/null <<'SQL'
DO $$
BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'starfish_owner') THEN
        CREATE ROLE starfish_owner LOGIN;
    END IF;
END
$$;
ALTER ROLE starfish_owner PASSWORD :'pw';
SQL

    exists=$(psql_super -d postgres -At \
        -c "SELECT 1 FROM pg_database WHERE datname = '$SQL_DATABASE';")

    if [ "$exists" = "1" ]; then
        same "database $SQL_DATABASE"
    else
        # Owned by starfish_owner so that it, and not the controller or an
        # administrator, is the role that can DROP or ALTER the tables.
        psql_super -d postgres \
            -c "CREATE DATABASE \"$SQL_DATABASE\" OWNER starfish_owner;" > /dev/null
        changed "database $SQL_DATABASE"
    fi

    # The schema is created, not migrated, so this runs once and is skipped
    # afterwards.  `starfish-admin init-db` connects as the owner.
    schema=$(psql_super -d "$SQL_DATABASE" -At \
        -c "SELECT to_regclass('public.hosts') IS NOT NULL;")

    if [ "$schema" = "t" ]; then
        same "schema in $SQL_DATABASE"
    else
        "$ADMIN_BIN" \
            -p "postgresql://starfish_owner@$SQL_HOST:$SQL_PORT/$SQL_DATABASE$SSL_MODE" \
            --password-file "$OWNER_PW_FILE" init-db > /dev/null
        changed "schema in $SQL_DATABASE"
    fi

    # Only now, with the tables in place, can the grants reach them.
    #
    # Fed on standard input rather than with -f PATH, because psql runs here as
    # the superuser account, which cannot necessarily read this script's own
    # directory: a release unpacked in a home directory is 0750 on Ubuntu, and
    # psql would fail with "Permission denied" on roles.sql.  Standard input is
    # opened by this script, as root, before sudo drops to the other account.
    #
    # The variables are \set into that input rather than passed with -v for the
    # same reason as above: the two passwords would otherwise be visible in `ps`.
    esc() { printf '%s' "$1" | sed "s/[\\\\']/\\\\&/g"; }
    {
        printf "\\set db_name '%s'\n" "$(esc "$SQL_DATABASE")"
        printf "\\set owner_password '%s'\n" "$(esc "$OWNER_PASSWORD")"
        printf "\\set controller_password '%s'\n" "$(esc "$DB_PASSWORD")"
        cat "$SCRIPT_DIR/roles.sql"
    } | psql_super -d "$SQL_DATABASE" -f - > /dev/null
    same "roles and grants applied"

    # Where an administrator's `peer` authenticated connection goes.  Debian and
    # Ubuntu use /var/run/postgresql, but ask rather than assume.
    if is_local "$SQL_HOST"; then
        PG_SOCKET_DIR=$(psql_super -d "$SQL_DATABASE" -At \
            -c 'SHOW unix_socket_directories' | cut -d, -f1 | tr -d '[:space:]')
    fi
fi

# --- TLS --------------------------------------------------------------------

tls_changed=0

if [ -n "$TLS_CERT" ]; then
    info "TLS"

    if tls_reachable "$TLS_CERT" && tls_reachable "$TLS_KEY"; then
        # Referenced where they are, so a renewal by certbot or anything else
        # reaches the controller without reinstalling.
        same "$TLS_CERT"
        same "$TLS_KEY"
    else
        note "$SERVICE_USER cannot read them where they are; copying into $ETC_DIR"

        # Copied as a pair even when only one of the two is out of reach, so
        # the certificate and the key it matches never end up in two places.
        install_file "$TLS_CERT" "$ETC_TLS_CERT" 0644 root root \
            && tls_changed=1 || true
        install_file "$TLS_KEY" "$ETC_TLS_KEY" 0640 root "$SERVICE_USER" \
            && tls_changed=1 || true

        TLS_CERT="$ETC_TLS_CERT"
        TLS_KEY="$ETC_TLS_KEY"

        note "a renewed certificate needs this script run again, or the"
        note "original made readable by $SERVICE_USER so it is used in place"
    fi
fi

# --- configuration ----------------------------------------------------------

info "Controller configuration"

conf_tmp=$(mktemp)
{
    printf 'database_url = "%s"\n' "$DATABASE_URL"
    [ "$SKIP_DATABASE" -eq 1 ] || [ "$DB_KIND" = "sqlite" ] \
        || printf 'password_file = "%s"\n' "$DB_PW_FILE"
    printf 'listen = "%s"\n' "$LISTEN"
    [ -z "$TLS_CERT" ] || printf 'tls_cert = "%s"\n' "$TLS_CERT"
    [ -z "$TLS_KEY" ] || printf 'tls_key = "%s"\n' "$TLS_KEY"
    printf 'admin_socket = "%s"\n' "$ADMIN_SOCKET"
    [ -z "$ADMIN_GROUP" ] || printf 'admin_socket_group = "%s"\n' "$ADMIN_GROUP"
    [ -z "$LOG_LEVEL" ] || printf 'log_level = "%s"\n' "$LOG_LEVEL"
} > "$conf_tmp"

if install_file "$conf_tmp" "$CONF" 0640 root "$SERVICE_USER"; then
    conf_changed=1
else
    conf_changed=0
fi
rm -f "$conf_tmp"

# Its settings are in CONF now, and the unit no longer names it.
if [ -f "$LEGACY_CONF" ]; then
    rm -f "$LEGACY_CONF"
    changed "$LEGACY_CONF (moved to $CONF)"
fi

# --- the unit ---------------------------------------------------------------

info "systemd unit"

unit_changed=0
install_file "$SCRIPT_DIR/starfishd.service" "$UNIT" 0644 root root && unit_changed=1 || true

# Ordering after postgresql.service is in the unit already; wanting it only
# makes sense when the database really is on this host.
pg_dropin="$DROPIN_DIR/postgresql.conf"

if [ "$DB_KIND" = "postgresql" ] && is_local "$SQL_HOST"; then
    if systemctl list-unit-files postgresql.service > /dev/null 2>&1 \
        && systemctl cat postgresql.service > /dev/null 2>&1; then
        dropin_tmp=$(mktemp)
        printf '[Unit]\nWants=postgresql.service\n' > "$dropin_tmp"
        install_file "$dropin_tmp" "$pg_dropin" 0644 root root \
            && unit_changed=1 || true
        rm -f "$dropin_tmp"
    fi
elif [ -f "$pg_dropin" ]; then
    rm -f "$pg_dropin"
    unit_changed=1
    changed "$pg_dropin removed"
fi

# The controller gives its own socket away to the admin group, and the kernel
# only allows that for a group the process is actually in.  Without this it
# starts, fails on the socket, and restarts forever.
admin_dropin="$DROPIN_DIR/admin-group.conf"

if [ -n "$ADMIN_GROUP" ]; then
    dropin_tmp=$(mktemp)
    printf '[Service]\nSupplementaryGroups=%s\n' "$ADMIN_GROUP" > "$dropin_tmp"
    install_file "$dropin_tmp" "$admin_dropin" 0644 root root && unit_changed=1 || true
    rm -f "$dropin_tmp"
elif [ -f "$admin_dropin" ]; then
    rm -f "$admin_dropin"
    unit_changed=1
    changed "$admin_dropin removed"
fi

# /run is emptied on boot, so the compatibility symlink that lets
# `starfish-admin` find the socket at its default path is recreated by tmpfiles
# rather than made once here.
if install_file "$SCRIPT_DIR/starfishd.tmpfiles" "$TMPFILES" 0644 root root; then
    systemd-tmpfiles --create "$TMPFILES" > /dev/null 2>&1 || true
fi

[ "$unit_changed" -eq 0 ] || systemctl daemon-reload

if systemctl is-enabled --quiet starfishd 2>/dev/null; then
    same "starfishd is enabled"
else
    systemctl enable starfishd > /dev/null 2>&1
    changed "starfishd enabled"
fi

if [ "$conf_changed" -eq 1 ] || [ "$unit_changed" -eq 1 ] \
    || [ "$tls_changed" -eq 1 ] || [ "$bin_changed" -eq 1 ] \
    || ! systemctl is-active --quiet starfishd; then
    systemctl restart starfishd
    changed "starfishd (re)started"
else
    same "starfishd is running"
fi

# --- summary ----------------------------------------------------------------

if [ "$CHANGES" -eq 0 ]; then
    printf '\n\033[32mAlready configured; nothing changed.\033[0m\n'
else
    printf '\n\033[32mController installed.\033[0m %s change(s).\n' "$CHANGES"
fi

if [ "$DB_KIND" = "sqlite" ]; then
    if [ -n "$ADMIN_GROUP" ]; then
        printf 'Add administrators to the %s group.  With SQLite that is all they need, for\n' "$ADMIN_GROUP"
        printf 'every `starfish-admin` command, and it is as much as giving them the database:\n'
        printf '    usermod -aG %s <user>\n' "$ADMIN_GROUP"
    else
        printf 'With no admin group only root can run `starfish-admin`.\n'
    fi
    printf 'Point it at the database once rather than on every command:\n'
    printf "    export STARFISH_DATABASE_URL='%s'\n" "$DATABASE_URL"
    printf '    starfish-admin user list\n'
elif [ -n "$ADMIN_GROUP" ]; then
    printf 'Add administrators to the %s group so they can run `starfish-admin refresh`:\n' "$ADMIN_GROUP"
    printf '    usermod -aG %s <user>\n' "$ADMIN_GROUP"
fi

# That group covers `refresh` and nothing else, because `refresh` is the one
# command that talks to the controller instead of the database.  Everything else
# needs a database login, which is a separate thing entirely.
if [ "$SKIP_DATABASE" -eq 0 ] && [ "$DB_KIND" = "postgresql" ]; then
    printf '\nEvery other `starfish-admin` command needs a database login of its own, in the\n'
    printf 'starfish_admins role, which holds the write grants on %s.  Give each\n' "$SQL_DATABASE"
    printf 'administrator their own; a shared login makes any audit trail worthless:\n'

    if is_local "$SQL_HOST"; then
        printf "    sudo -u %s psql -d %s \\\\\n" "$SUPERUSER" "$SQL_DATABASE"
        printf "        -c 'CREATE ROLE <user> LOGIN IN ROLE starfish_admins'\n"
        printf 'Name the role after their Linux account and `peer` authentication over the\n'
        printf 'socket recognises them, so there is no password to hand out at all:\n'
        printf "    starfish-admin -p 'postgresql:///%s?host=%s' user list\n" \
            "$SQL_DATABASE" "${PG_SOCKET_DIR:-/var/run/postgresql}"
    else
        printf "    psql -h %s -p %s -U %s -d %s \\\\\n" \
            "$SQL_HOST" "$SQL_PORT" "$SUPERUSER" "$SQL_DATABASE"
        printf "        -c \"CREATE ROLE <user> LOGIN IN ROLE starfish_admins PASSWORD '<password>'\"\n"
        printf 'Each one needs their own password, in a file only they can read.  Never the\n'
        printf 'service passwords in %s: starfish_owner can drop the tables.\n' "$ETC_DIR"
        printf "    starfish-admin -p 'postgresql://<user>@%s:%s/%s%s' \\\\\n" \
            "$SQL_HOST" "$SQL_PORT" "$SQL_DATABASE" "$SSL_MODE"
        printf '        --password-file <file> user list\n'
    fi
fi

printf 'Follow it with: journalctl -u starfishd -f\n'

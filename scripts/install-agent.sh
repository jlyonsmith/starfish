#!/usr/bin/env bash
# Installs the Starfish agent on an Ubuntu host: an unprivileged service
# account, the privileged helper owned by root, and one sudo rule joining them.
# DEVELOPER.md, under "The privilege split", explains why it is laid out so.
#
# The binaries and the deployment files are expected beside this script, which
# is how the release archive is laid out:
#
#   starfish-agent  starfish-sync  starfish-agent.service
#   starfish-sync.sudoers  starfish-sudoers  install-agent.sh
#
# The .deb packages stage them that way in /usr/lib/starfish-agent and run this
# script from there as their postinst.
#
# Safe to run again.  Everything is compared before it is written, so a second
# run on a correctly configured host changes nothing and does not restart the
# service.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

AGENT_BIN=/usr/local/bin/starfish-agent
HELPER_DIR=/usr/local/lib/starfish
HELPER_BIN="$HELPER_DIR/starfish-sync"
SUDOERS=/etc/sudoers.d/starfish
SUDOERS_GRANT=/etc/sudoers.d/starfish-sudo
# Shared with the controller's files on a host that runs both, so it is
# root:root 0755 and every file in it is protected by its own mode.
ETC_DIR=/etc/starfish
CONF="$ETC_DIR/starfish_agent.conf"
# Where releases up to v0.8.0 put it.  Read when CONF does not exist yet, and
# removed once CONF has been written, so an upgrade moves it.
LEGACY_CONF=/etc/starfish_agent.conf
UNIT=/etc/systemd/system/starfish-agent.service
SERVICE_USER=starfish
SUDO_GROUP=starfish-sudo

CONTROLLER_URL=""
AGENT_KEY=""
HEARTBEAT_SECS=""
LOG_LEVEL=""
CA_CERT=""
INTERACTIVE=1

usage() {
    cat <<'EOF'
Usage: install-agent.sh [options]

  --controller-url URL   ws:// or wss:// address of the controller
  --agent-key KEY        the 16 character key `starfish-admin host add` printed
  --heartbeat-secs N     seconds between heartbeats (default: the agent's, 300)
  --log-level LEVEL      error, warn, info, debug or trace (default: info)
  --ca-cert PATH|URL     internal CA to trust, for a wss:// controller: a
                         PEM file, or an https:// URL to download it from
  --non-interactive      never prompt; fail if a required value is missing
  -h, --help             this message

Values already in /etc/starfish/starfish_agent.conf are reused when a flag is omitted,
so a re-run with no arguments repairs an installation without changing it.
EOF
}

while [ $# -gt 0 ]; do
    case $1 in
        --controller-url) CONTROLLER_URL=$2; shift 2 ;;
        --agent-key)      AGENT_KEY=$2; shift 2 ;;
        --heartbeat-secs) HEARTBEAT_SECS=$2; shift 2 ;;
        --log-level)      LOG_LEVEL=$2; shift 2 ;;
        --ca-cert)        CA_CERT=$2; shift 2 ;;
        --non-interactive) INTERACTIVE=0; shift ;;
        -h|--help)        usage; exit 0 ;;
        *) printf 'Unknown option: %s\n\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
done

# --- output ----------------------------------------------------------------

CHANGES=0

info()    { printf '\n\033[32m==>\033[0m %s\n' "$*"; }
changed() { CHANGES=$((CHANGES + 1)); printf '  \033[33mchanged\033[0m  %s\n' "$*"; }
same()    { printf '  ok       %s\n' "$*"; }
fail()    { printf '\n\033[31mFAILED:\033[0m %s\n' "$*" >&2; exit 1; }

# Run from `apt install`, this script starts in /, not where the user is, so a
# relative path is looked for in the working directory and then in the home
# directory of whoever ran sudo, which is where an uploaded file lands.  ~/
# means that home too, since `read` does not expand it.
invoking_home() {
    getent passwd "${SUDO_USER:-${USER:-root}}" | cut -d: -f6
}

# Prints the absolute path of the file RAW names, or returns 1.  Accepts
# surrounding whitespace and quotes, as a pasted or dragged path has.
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

    install -o "$owner" -g "$group" -m "$mode" -D "$src" "$dest"
    changed "$dest"
}

# Reads one setting out of the TOML we generate.  Good enough for a file this
# script wrote itself, and not a general TOML parser.
conf_value() {
    local key=$1 file=$2
    [ -f "$file" ] || return 0
    sed -n "s/^${key} *= *\"\{0,1\}\([^\"]*\)\"\{0,1\} *$/\1/p" "$file" | head -1
}

prompt() {
    local var=$1 question=$2 default=${3:-} answer

    if [ "$INTERACTIVE" -eq 0 ]; then
        [ -n "$default" ] || fail "$var is required and there is nothing to prompt with"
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

# --- preconditions ----------------------------------------------------------

[ "$(id -u)" -eq 0 ] || fail "this must run as root"

command -v systemctl > /dev/null || fail "this host does not use systemd"
command -v visudo > /dev/null || fail "visudo is not installed (apt install sudo)"

for file in starfish-agent starfish-sync starfish-agent.service starfish-sync.sudoers \
    starfish-sudoers; do
    [ -f "$SCRIPT_DIR/$file" ] || fail "$file is not beside this script, in $SCRIPT_DIR"
done

# The agent is a Linux binary and this refuses to install one built for the
# wrong architecture, which otherwise fails much later as "no such file".
if command -v file > /dev/null; then
    case "$(file -b "$SCRIPT_DIR/starfish-agent")" in
        *ELF*) ;;
        *) fail "starfish-agent is not a Linux executable" ;;
    esac
fi

# --- settings ---------------------------------------------------------------

info "Configuration"

# The configuration the existing values come from: the current one, or one
# left at the old path by an earlier release.
CONF_IN=$CONF
[ -f "$CONF_IN" ] || [ ! -f "$LEGACY_CONF" ] || CONF_IN=$LEGACY_CONF

[ -n "$CONTROLLER_URL" ] || CONTROLLER_URL=$(conf_value controller_url "$CONF_IN")
[ -n "$AGENT_KEY" ] || AGENT_KEY=$(conf_value agent_key "$CONF_IN")
[ -n "$HEARTBEAT_SECS" ] || HEARTBEAT_SECS=$(conf_value heartbeat_secs "$CONF_IN")
[ -n "$LOG_LEVEL" ] || LOG_LEVEL=$(conf_value log_level "$CONF_IN")

[ -n "$CONTROLLER_URL" ] \
    || prompt CONTROLLER_URL "Controller URL, e.g. wss://starfish.example.com:9600"
[ -n "$AGENT_KEY" ] \
    || prompt AGENT_KEY "Agent key for this host, from \`starfish-admin host add\`"

case $CONTROLLER_URL in
    ws://*|wss://*) ;;
    *) fail "the controller URL must start with ws:// or wss://" ;;
esac

# Matches AgentKey::from_str, so a typo is caught here rather than by an agent
# that starts, is rejected, and backs off.
[ "${#AGENT_KEY}" -eq 16 ] && [[ $AGENT_KEY =~ ^[A-Za-z0-9]+$ ]] \
    || fail "an agent key is exactly 16 alphanumeric characters"

# The one security choice worth making here: an agent verifies the controller
# against the system trust store, so a wss:// controller behind an internal CA
# needs that CA installed before the agent will connect.
case $CONTROLLER_URL in
    ws://*)
        printf '  \033[33mnote\033[0m     ws:// is unencrypted; agents and the controller\n'
        printf '           should use wss:// outside a trusted network\n'
        ;;
    wss://*)
        if [ -z "$CA_CERT" ] && [ "$INTERACTIVE" -eq 1 ]; then
            printf 'Internal CA certificate to trust: a file, or an https:// URL\n'
            # Tab completes from the user's home when the working directory is /.
            ca_dir=$PWD
            [ "$ca_dir" != / ] || ca_dir=$(invoking_home)
            pushd "${ca_dir:-/}" > /dev/null
            read -e -r -p "(blank if publicly signed): " CA_CERT || true
            popd > /dev/null
            CA_CERT=$(printf '%s' "$CA_CERT" | tr -d '[:space:]')
        fi
        ;;
esac

# Resolved now, before anything on the host changes, so a bad path or a failed
# download stops the run here.  CA_SRC is the file to install and CA_NAME what
# to call it in the trust store.
CA_SRC=""
CA_NAME=""

case $CA_CERT in
    "") ;;
    https://*)
        command -v curl > /dev/null || fail "curl is not installed (apt install curl)"

        CA_SRC=$(mktemp)
        trap 'rm -f "$CA_SRC"' EXIT

        # --location follows the redirects a CDN such as Cloudflare puts in
        # front of the file; --proto-redir refuses any that would drop to
        # plain http, where the certificate could be swapped in transit.
        curl --fail --silent --show-error --location \
            --proto '=https' --proto-redir '=https' --max-redirs 10 \
            --connect-timeout 15 --max-time 60 \
            --output "$CA_SRC" "$CA_CERT" \
            || fail "unable to download the CA certificate from $CA_CERT"

        CA_NAME=${CA_CERT%%[?#]*}
        CA_NAME=${CA_NAME##*/}
        ;;
    *://*)
        fail "a CA certificate can only be downloaded over https://, not $CA_CERT"
        ;;
    *)
        CA_SRC=$(resolve_file "$CA_CERT") \
            || fail "no such CA certificate: $CA_CERT (looked in $PWD and $(invoking_home))"
        CA_NAME=$(basename "$CA_SRC")
        ;;
esac

if [ -n "$CA_SRC" ]; then
    # A download can succeed and still not be a certificate: a CDN's challenge
    # or error page is served with a 200 too.  update-ca-certificates would
    # skip such a file without complaint, and the agent would fail later.
    grep -q -- '-----BEGIN CERTIFICATE-----' "$CA_SRC" \
        || fail "$CA_CERT is not a PEM certificate"

    if command -v openssl > /dev/null; then
        openssl x509 -noout -in "$CA_SRC" 2> /dev/null \
            || fail "$CA_CERT is not a PEM certificate openssl can read"
        CA_FINGERPRINT=$(openssl x509 -noout -fingerprint -sha256 -in "$CA_SRC" | cut -d= -f2)
        CA_SUBJECT=$(openssl x509 -noout -subject -nameopt oneline -in "$CA_SRC" | sed 's/^subject= *//')
    fi

    # update-ca-certificates only reads *.crt; the name is otherwise kept so a
    # re-run with the same certificate lands on the same file.
    CA_NAME=$(printf '%s' "${CA_NAME%.*}" | tr -c 'A-Za-z0-9._-' '_')
    [ -n "$CA_NAME" ] || CA_NAME=starfish-ca
fi

printf '  controller  %s\n' "$CONTROLLER_URL"
printf '  agent key   %s\n' "${AGENT_KEY:0:4}············"

# Trusting a CA is the one step here that hands out real power, so what is
# about to be trusted is shown in a form that can be checked against the CA.
if [ -n "$CA_SRC" ]; then
    printf '  CA          %s\n' "$CA_CERT"
    [ -z "${CA_SUBJECT:-}" ] || printf '  subject     %s\n' "$CA_SUBJECT"
    [ -z "${CA_FINGERPRINT:-}" ] || printf '  SHA-256     %s\n' "$CA_FINGERPRINT"
fi

# --- the service account ----------------------------------------------------

info "Service account"

# It owns nothing and logs in nowhere; its only privilege is the sudo rule
# installed below.
if getent passwd "$SERVICE_USER" > /dev/null; then
    same "user $SERVICE_USER"
else
    adduser --system --group --no-create-home --shell /usr/sbin/nologin "$SERVICE_USER"
    changed "user $SERVICE_USER"
fi

# The group the sudoers rule below grants NOPASSWD to.  A sync never creates a
# group -- groups are administered outside Starfish -- so this is the one place
# it comes from, and without it `--sudoer` silently grants nothing.  Empty
# until somebody is granted sudo; membership is what the grant is.
if getent group "$SUDO_GROUP" > /dev/null; then
    same "group $SUDO_GROUP"
else
    groupadd --system "$SUDO_GROUP"
    changed "group $SUDO_GROUP"
fi

# --- binaries ---------------------------------------------------------------

info "Binaries"

# For the sudo rule to mean anything, the helper and every directory above it
# must be root owned and not writable by the agent, or the agent can replace
# the binary root is about to run.
if [ -d "$HELPER_DIR" ] && [ "$(stat -c '%U:%G %a' "$HELPER_DIR")" = "root:root 755" ]; then
    same "$HELPER_DIR"
else
    install -o root -g root -m 0755 -d "$HELPER_DIR"
    changed "$HELPER_DIR"
fi

# A new agent binary needs the service restarting to take effect; a new helper
# does not, because the agent starts it afresh for every sync.
install_file "$SCRIPT_DIR/starfish-sync" "$HELPER_BIN" 0755 root root || true

if install_file "$SCRIPT_DIR/starfish-agent" "$AGENT_BIN" 0755 root root; then
    bin_changed=1
else
    bin_changed=0
fi

# --- the sudo rule ----------------------------------------------------------

info "Sudo rule"

# Checked before they are installed: a syntactically broken file in sudoers.d
# breaks sudo for everyone on the host, root included.
#
# Two rules, doing unrelated jobs.  The first lets the agent reach root through
# the helper.  The second is what makes `--sudoer` mean anything: managed
# accounts have no password, so without a NOPASSWD rule a user granted sudo
# would be in the group and still unable to run a single command.
install_sudoers() {
    local src=$1 dest=$2 tmp

    tmp=$(mktemp)
    cp "$src" "$tmp"
    chmod 0440 "$tmp"
    visudo -c -q -f "$tmp" || { rm -f "$tmp"; fail "$src is not a valid sudoers file"; }

    install_file "$tmp" "$dest" 0440 root root || true
    rm -f "$tmp"
}

install_sudoers "$SCRIPT_DIR/starfish-sync.sudoers" "$SUDOERS"
install_sudoers "$SCRIPT_DIR/starfish-sudoers" "$SUDOERS_GRANT"

# --- the internal CA --------------------------------------------------------

if [ -n "$CA_SRC" ]; then
    info "Certificate authority"

    ca_dest="/usr/local/share/ca-certificates/$CA_NAME.crt"

    if install_file "$CA_SRC" "$ca_dest" 0644 root root; then
        update-ca-certificates > /dev/null
        changed "system trust store"
    fi
fi

# --- configuration ----------------------------------------------------------

info "Agent configuration"

if [ -d "$ETC_DIR" ] && [ "$(stat -c '%U:%G %a' "$ETC_DIR")" = "root:root 755" ]; then
    same "$ETC_DIR"
else
    install -o root -g root -m 0755 -d "$ETC_DIR"
    changed "$ETC_DIR"
fi

# Holds the agent key, so it is readable by the service account and nobody
# else.
conf_tmp=$(mktemp)
{
    printf 'controller_url = "%s"\n' "$CONTROLLER_URL"
    printf 'agent_key = "%s"\n' "$AGENT_KEY"
    [ -z "$HEARTBEAT_SECS" ] || printf 'heartbeat_secs = %s\n' "$HEARTBEAT_SECS"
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

if install_file "$SCRIPT_DIR/starfish-agent.service" "$UNIT" 0644 root root; then
    systemctl daemon-reload
    unit_changed=1
else
    unit_changed=0
fi

if systemctl is-enabled --quiet starfish-agent 2>/dev/null; then
    same "starfish-agent is enabled"
else
    systemctl enable starfish-agent > /dev/null 2>&1
    changed "starfish-agent enabled"
fi

# Restarted only when something it reads or runs actually changed, so a re-run
# on a healthy host does not interrupt it, and an upgrade does not leave the
# old binary running.  `restart` rather than `start` because on
# a re-run the service is already up with the previous configuration.
if [ "$conf_changed" -eq 1 ] || [ "$unit_changed" -eq 1 ] || [ "$bin_changed" -eq 1 ] \
    || ! systemctl is-active --quiet starfish-agent; then
    systemctl restart starfish-agent
    changed "starfish-agent (re)started"
else
    same "starfish-agent is running"
fi

# --- summary ----------------------------------------------------------------

if [ "$CHANGES" -eq 0 ]; then
    printf '\n\033[32mAlready configured; nothing changed.\033[0m\n'
else
    printf '\n\033[32mAgent installed.\033[0m %s change(s).\n' "$CHANGES"
fi

printf 'Follow it with: journalctl -u starfish-agent -f\n'

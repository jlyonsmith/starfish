#!/usr/bin/env fish
# Upgrades the agent on this host to the latest release.  The package's postinst
# re-runs the installer non-interactively with the existing configuration, and
# restarts the agent because its binary changed.

set VERSION (curl -fsSL https://api.github.com/repos/jlyonsmith/starfish/releases/latest | jq -r .tag_name)
or exit 1

# uname -m prints aarch64 or x86_64, which is what the package names use.
set NAME "starfish-agent-$VERSION-"(uname -m)".deb"
set DIR (mktemp -d)
# Readable by apt's _apt user, or apt warns that it read the file as root.
chmod 0755 $DIR

curl -fsSL -o "$DIR/$NAME" "https://github.com/jlyonsmith/starfish/releases/download/$VERSION/$NAME"
and sudo apt-get install -y "$DIR/$NAME"

set result $status
rm -rf $DIR
exit $result

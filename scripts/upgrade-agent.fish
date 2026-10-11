#!/usr/bin/env fish

set VERSION (curl -fsSL http://api.github.com/repos/jlyonsmith/starfish/releases/latest | jq -r .tag_name)
set NAME "starfish-agent-$VERSION-aarch64-unknown-linux-gnu"
set URL "https://github.com/jlyonsmith/starfish/releases/download/$VERSION/$NAME.zip"

curl -LO $URL
unzip "$NAME.zip"
sudo bash "$NAME/install-agent.sh" --non-interactive

rm "$NAME.zip"
rm -rf $NAME

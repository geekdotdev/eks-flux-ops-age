#!/usr/bin/env bash
# Creates keys/<name>.agekey (post-quantum) and prints its public recipient.
# Usage: scripts/new-key.sh <app>       one key per app, for the cluster
#        scripts/new-key.sh personal    your own key, for editing secrets
# Refuses to replace a key: losing one makes the files encrypted to it unreadable.
. "$(dirname "$0")/lib.sh"

name=${1:-}
[[ $name =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || die "usage: new-key.sh <name> (lowercase letters, digits, dashes)"
file=keys/$name.agekey
git check-ignore -q "$file" || die "$file is not gitignored; refusing to create a private key"
[ ! -e "$file" ] || die "$file already exists"

umask 077
mkdir -p keys
age-keygen -pq -o "$file" 2>/dev/null
log "created $file; back it up, then add this recipient to .sops.yaml:"
age-keygen -y "$file"

#!/usr/bin/env bash
# Run once per clone: installs the pre-commit check, and a local git diff that
# shows SOPS files decrypted (needs SOPS_AGE_KEY_FILE=keys/personal.agekey).
. "$(dirname "$0")/lib.sh"

hook=$(git rev-parse --git-path hooks)/pre-commit
if [ -e "$hook" ] && ! grep -q check-encrypted.sh "$hook"; then
  die "$hook already exists; add scripts/check-encrypted.sh --staged to it yourself"
fi
mkdir -p "$(dirname "$hook")"
cat > "$hook" <<'HOOK'
#!/bin/sh
exec "$(git rev-parse --show-toplevel)/scripts/check-encrypted.sh" --staged
HOOK
chmod +x "$hook"
git config diff.sops.textconv "sops decrypt"
log "installed $hook and the sops diff driver"

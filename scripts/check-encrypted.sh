#!/usr/bin/env bash
# Fails if a plaintext secret or a private key could reach git:
#   - an age private key in any file
#   - a Kubernetes Secret in a file not named *.sops.yaml
#   - a *.sops.yaml file with an unencrypted value under data or stringData
#   - a *.sops.yaml file whose recipients differ from its rule in .sops.yaml
# Usage: check-encrypted.sh            files as they are on disk (CI)
#        check-encrypted.sh --staged   files as staged (the pre-commit hook)
. "$(dirname "$0")/lib.sh"

case "${1:-}" in
  --staged) list() { git ls-files -z --cached; }
            show() { git show ":$1"; } ;;
  "")       list() { git ls-files -z --cached --others --exclude-standard; }
            show() { cat "./$1"; } ;;
  *) die "usage: check-encrypted.sh [--staged]" ;;
esac

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
bad=0
problem() { log "$1: $2"; bad=1; }

rules=$tmp/rules
show .sops.yaml > "$rules" 2>/dev/null || die ".sops.yaml is missing (or not staged)"

# Recipients of the first creation rule whose path_regex matches the path.
# Relies on .sops.yaml's layout: "- path_regex: <regex>", one recipient per line.
expected() {
  local path=$1 line matched=0
  while IFS= read -r line; do
    if [[ $line =~ path_regex:[[:space:]]*(.+)$ ]]; then
      [ "$matched" = 0 ] || return 0
      if [[ $path =~ ${BASH_REMATCH[1]} ]]; then matched=1; fi
    elif [ "$matched" = 1 ] && [[ $line =~ ^[[:space:]]*-[[:space:]]*(age1[0-9a-z]+) ]]; then
      echo "${BASH_REMATCH[1]}"
    fi
  done < "$rules"
}

# Every line inside a top-level data/stringData block must be "key: ENC[...]".
plaintext_values() {
  awk '
    /^(data|stringData):/ { block = 1; if ($0 !~ /^(data|stringData):[ \t]*$/) print NR; next }
    /^[^ \t#]/            { block = 0 }
    block && !/^[ \t]+[^ \t:]+: ENC\[AES256_GCM,.*\]$/ { print NR }
  ' "$1"
}

content=$tmp/content
count=0
while IFS= read -r -d '' f; do
  show "$f" > "$content" 2>/dev/null || continue   # deleted on disk

  if grep -qE 'AGE-SECRET-KEY-(PQ-)?1[0-9A-Z]{20}' "$content"; then
    problem "$f" "contains an age private key"
  fi

  case "$f" in
    *.sops.yaml) [ "$f" != .sops.yaml ] || continue ;;
    *.yaml|*.yml|*.json)
      # Needs a data field too, so a mere reference to a Secret is fine.
      if grep -qE "(^|[[:space:]{,])[\"']?kind[\"']?[[:space:]]*:[[:space:]]*[\"']?Secret[\"']?[[:space:]]*([,}#]|\$)" "$content" &&
         grep -qE "(^|[[:space:]{,])[\"']?(data|stringData)[\"']?[[:space:]]*:" "$content"; then
        problem "$f" "holds a Secret but isn't named *.sops.yaml"
      fi
      continue ;;
    *) continue ;;
  esac

  count=$((count + 1))
  if ! grep -q '^sops:' "$content" || ! grep -qE '^ +mac: ENC\[' "$content"; then
    problem "$f" "not encrypted (no sops block)"
    continue
  fi
  if grep -qE '^(---|\.\.\.)' "$content"; then
    problem "$f" "use one YAML document per file"
  fi
  lines=$(plaintext_values "$content" | paste -sd, -)
  [ -z "$lines" ] || problem "$f" "unencrypted value on line $lines"

  want=$(expected "$f" | sort -u)
  have=$(grep -oE 'recipient: age1[0-9a-z]+' "$content" | cut -d' ' -f2 | sort -u)
  if [ -z "$want" ]; then
    problem "$f" "no rule in .sops.yaml matches this path"
  elif [ "$have" != "$want" ]; then
    problem "$f" "recipients differ from .sops.yaml: run sops updatekeys"
  fi
done < <(list)

[ "$bad" = 0 ] || die "refusing: fix the files above"
log "ok: $count encrypted file(s), no plaintext secrets or private keys"

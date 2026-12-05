#!/bin/bash
# Pre-push secret scan for this public repository. Exit 1 on any hit. Run from the repo root (or pass the root).
# Pattern scan over every tracked or untracked file.
set -u
ROOT="${1:-.}"
cd "$ROOT" || exit 2
hits=0

# gitleaks was not usable here (docker registry mirror blocks the image), so this script is the gate.

# Fake values that are intentionally present (test fixtures) are removed from the haystack before matching.
ALLOW='sk-REPLACE-ME|sk-test-FAKEKEY-0123456789abcdef|Pw-Fake-98765432|7K3MPQ2Z9XWV4RTY8BNC|oneclick-connect\.invalid'
PATTERNS=(
  'sk-[A-Za-z0-9_-]{8,}'
  'ghp_[A-Za-z0-9]{20,}' 'gho_[A-Za-z0-9]{20,}' 'github_pat_[A-Za-z0-9_]{20,}'
  'AKIA[0-9A-Z]{12,}' 'AIza[0-9A-Za-z_-]{20,}'
  '-----BEGIN [A-Z ]*PRIVATE KEY'
  'password[[:space:]]*[=:][[:space:]]*["'"'"'][^"'"'"' ]{4,}'
  'token[[:space:]]*[=:][[:space:]]*["'"'"'][^"'"'"' ]{8,}'
  '90-Secrets' 'research_kb' 'notebook\' 'Obsidian' 'vault'
  '\bssh\b' 'ssh-rsa' 'ssh-ed25519'
  '\b10\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\b' '\b172\.(1[6-9]|2[0-9]|3[01])\.[0-9]{1,3}\.[0-9]{1,3}\b' '\b192\.168\.[0-9]{1,3}\.[0-9]{1,3}\b'
  '@qq\.com' '@163\.com' '@gmail\.com'
  '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[a-z]{2,}'
)
FILES="$(git ls-files 2>/dev/null; git ls-files --others --exclude-standard 2>/dev/null)"
[ -n "$FILES" ] || FILES="$(find . -type f -not -path './.git/*' | sed 's|^\./||')"
for f in $(echo "$FILES" | sort -u); do
  [ -f "$f" ] || continue
  case "$f" in *.ico|*.png|*.exe|*.dll) continue ;; esac
  case "$f" in scripts/secret_scan.sh) continue ;; esac
  for p in "${PATTERNS[@]}"; do
    out="$(LC_ALL=C grep -nEI -- "$p" "$f" 2>/dev/null | grep -vE "$ALLOW" || true)"
    # an e-mail-like hit made only of the fake .invalid address was already filtered by ALLOW; drop the public GitHub noreply of the account
    out="$(printf '%s\n' "$out" | grep -v 'users.noreply.github.com' | sed '/^$/d')"
    if [ -n "$out" ]; then
      echo "HIT  pattern=[$p]  file=$f"
      printf '%s\n' "$out" | cut -c1-200 | head -5
      hits=$((hits + 1))
    fi
  done
done
if [ "$hits" -gt 0 ]; then echo "SECRET SCAN: $hits hit(s) - ABORT"; exit 1; fi
echo "SECRET SCAN: clean ($(echo "$FILES" | sort -u | wc -l) files)"

#!/usr/bin/env bash
# Chooses the Go version CI installs, and prints it as "version=X.Y.Z" for $GITHUB_OUTPUT.
#
# The choice is the newest stable patch of the minor version named in go.mod's go
# directive (for example 1.26) that was released at least COOLDOWN_DAYS days ago
# (default 7). That gives two things at once:
#   - nobody has to edit go.mod for each Go patch release: a new patch is used
#     automatically once it is old enough;
#   - the 7-day dependency cooldown also applies to Go itself: a patch released
#     less than 7 days ago is skipped.
# Moving to a new minor version (for example Go 1.27) is still done by editing go.mod.
#
# A patch's release date is the Last-Modified time of its linux-amd64 archive on
# dl.google.com. The golang.org/toolchain module on proxy.golang.org is not used for
# this, because it is uploaded several days before the public release.
#
# The script fails rather than guessing when go.dev or dl.google.com cannot be reached,
# or when go.mod names a patch that is newer than the newest patch outside the cooldown.
#
# This file is identical in kubernetes-admission-controller, k8s-inventory,
# ecs-inventory and harbor-scanner-adapter. Change it in all four or in none.
set -euo pipefail

gomod="${1:-go.mod}"
cooldown_days="${COOLDOWN_DAYS:-7}"

directive=$(awk '/^go /{print $2; exit}' "$gomod")
if [ -z "$directive" ]; then
  echo "error: no go directive found in $gomod" >&2
  exit 1
fi
minor=$(echo "$directive" | cut -d. -f1,2)
cutoff=$(( $(date +%s) - cooldown_days * 86400 ))

to_epoch() {
  date -d "$1" +%s 2>/dev/null || date -j -f '%a, %d %b %Y %H:%M:%S %Z' "$1" +%s
}

versions=$(curl -fsSL --retry 3 --retry-all-errors 'https://go.dev/dl/?mode=json&include=all' \
  | jq -r --arg prefix "go$minor." '.[] | select(.stable) | .version | select(startswith($prefix)) | ltrimstr("go")' \
  | sort -V -r)
if [ -z "$versions" ]; then
  echo "error: go.dev lists no stable Go $minor releases" >&2
  exit 1
fi

chosen=""
for v in $versions; do
  last_modified=$(curl -fsSIL --retry 3 --retry-all-errors "https://dl.google.com/go/go$v.linux-amd64.tar.gz" \
    | awk -F': ' 'tolower($1) == "last-modified" {print $2}' | tr -d '\r' | tail -1)
  if [ -z "$last_modified" ]; then
    echo "error: could not read the release date of Go $v from dl.google.com" >&2
    exit 1
  fi
  if [ "$(to_epoch "$last_modified")" -le "$cutoff" ]; then
    chosen=$v
    echo "Go $v was released $last_modified, outside the $cooldown_days-day cooldown: using it" >&2
    break
  fi
  echo "Go $v was released $last_modified, inside the $cooldown_days-day cooldown: skipping it" >&2
done

if [ -z "$chosen" ]; then
  echo "error: every Go $minor release is inside the $cooldown_days-day cooldown" >&2
  exit 1
fi

# go.mod is allowed to name a full patch (go mod tidy writes one). The build cannot use
# a Go older than that patch, so fail with a clear message instead of letting the go
# command fail later.
if [ "$(printf '%s\n%s\n' "$directive" "$chosen" | sort -V | tail -1)" != "$chosen" ]; then
  echo "error: $gomod requires Go $directive, but the newest Go $minor released at least $cooldown_days days ago is $chosen" >&2
  exit 1
fi

echo "version=$chosen"

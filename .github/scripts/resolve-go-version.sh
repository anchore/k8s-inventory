#!/usr/bin/env bash
# Chooses the Go version CI installs, and prints it as "version=X.Y.Z" for $GITHUB_OUTPUT.
#
# The rule: use whichever is newer of
#   (a) the newest stable patch of go.mod's minor version (for example 1.26) that was
#       released at least COOLDOWN_DAYS days ago (default 7), and
#   (b) the exact version written in go.mod's go directive.
#
# (a) means nobody has to edit go.mod for each Go patch release: a new patch is used
# automatically once it is 7 days old, and the 7-day dependency cooldown applies to Go
# itself.
#
# (b) is the deliberate override. To use a patch that is less than 7 days old (for a
# critical fix), raise the go directive in go.mod to that version in a reviewed PR. The
# build then uses it right away and says in the log that it is skipping the cooldown.
# Nothing needs undoing later: go.mod is only a minimum, so once a newer patch is 7 days
# old, (a) is newer again and the build moves to it.
#
# The build never uses a Go older than go.mod asks for; the go command would refuse it.
# Moving to a new minor version (for example Go 1.27) is still done by editing go.mod.
#
# A patch's release date is the Last-Modified time of its linux-amd64 archive on
# dl.google.com. The golang.org/toolchain module on proxy.golang.org is not used for
# this, because it is uploaded several days before the public release.
#
# The script fails rather than guessing when go.dev or dl.google.com cannot be reached,
# when a release date from dl.google.com cannot be parsed, or when go.mod names a
# version that go.dev does not list as a stable release.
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
  released=$(to_epoch "$last_modified") || {
    echo "error: could not parse the release date of Go $v: $last_modified" >&2
    exit 1
  }
  if [ "$released" -le "$cutoff" ]; then
    chosen=$v
    echo "Go $v was released $last_modified, outside the $cooldown_days-day cooldown: using it" >&2
    break
  fi
  echo "Go $v was released $last_modified, inside the $cooldown_days-day cooldown: skipping it" >&2
done

# (b): the version written in go.mod is a minimum. If it is newer than (a), it was put
# there on purpose, so use it even though it is inside the cooldown.
if [ -z "$chosen" ] || [ "$(printf '%s\n%s\n' "$directive" "$chosen" | sort -V | tail -1)" != "$chosen" ]; then
  if ! printf '%s\n' $versions | grep -qx "$directive"; then
    echo "error: $gomod names Go $directive, which go.dev does not list as a stable release" >&2
    exit 1
  fi
  echo "$gomod names Go $directive, which is newer than ${chosen:-every Go $minor release outside the cooldown}: using Go $directive and skipping the $cooldown_days-day cooldown, because $gomod asks for it" >&2
  chosen=$directive
fi

echo "version=$chosen"

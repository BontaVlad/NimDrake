#!/usr/bin/env bash
# Container entrypoint: copy the read-only sources into the container, resolve
# the Nim dependencies, and run NimDrake's test suites (debug, then release).
# With Arrow GLib in the image the Arrow tests run too, against the narrow
# checkout mounted at /src/narrow (or narrow from Nimble if none is mounted).
# Arguments are passed to `just test` (default: 4).
set -euo pipefail

copy_tree() { # src dst
  mkdir -p "$2"
  tar -C "$1" \
      --exclude=./nimcache --exclude=./nimble.paths --exclude=./nimble.develop \
      --exclude=./nimbledeps --exclude=./node_modules --exclude=./.git \
      -cf - . | tar -C "$2" -xf -
}

[[ -f /src/NimDrake/nimdrake.nimble ]] || {
  echo "error: mount the NimDrake checkout at /src/NimDrake (read-only is fine)" >&2
  exit 2
}
copy_tree /src/NimDrake /work/NimDrake
cd /work/NimDrake

echo "== $(. /etc/os-release && echo "$PRETTY_NAME")"
echo "== $(nim --version | head -1)"
echo "== DuckDB: $(ls /usr/local/lib/libduckdb.so)"

features=()
if pkg-config --exists arrow-glib; then
  echo "== Arrow GLib $(pkg-config --modversion arrow-glib), GLib $(pkg-config --modversion glib-2.0)"
  features=(--features=arrow)
  if [[ -f /src/narrow/narrow.nimble ]]; then
    copy_tree /src/narrow /work/narrow
    nimble develop -a:/work/narrow
    echo "== narrow: local checkout ($(grep -m1 '^version' /work/narrow/narrow.nimble))"
  else
    echo "== narrow: from Nimble"
  fi
  nimble setup --features:arrow
else
  echo "== Arrow GLib: not installed, skipping Arrow tests"
  nimble setup
fi

args=("$@")
[[ ${#args[@]} -gt 0 ]] || args=(4)
status=0
echo "== just test ${args[*]} ${features[*]}"
just test "${args[@]}" "${features[@]}" || status=1
echo "== just --set mode release test ${args[*]} ${features[*]}"
just --set mode release test "${args[@]}" "${features[@]}" || status=1
exit "$status"

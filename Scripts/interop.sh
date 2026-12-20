#!/bin/sh
# Writes archives with Python's zipfile and Info-ZIP, reads them with
# Swift-ZIP, then checks Swift-ZIP's archives with zipfile and unzip -t.
set -eu
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
python3 "$(dirname "$0")/interop.py" make "$root"
ZIP_INTEROP_DIR="$root" swift test --filter InteropTests "$@"
python3 "$(dirname "$0")/interop.py" check "$root"

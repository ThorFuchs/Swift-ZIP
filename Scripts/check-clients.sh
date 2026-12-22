#!/bin/sh
# Builds and runs the external clients: ZIPFormat alone, ZIPDeflate, and
# ZIPDeflate beside a package that declares its own `CZlib` (issue #4).
# With --show-old-failure it also checks that the last revision with the
# bridge named `CZlib` still fails that way; this fetches Swift-ZIP.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
clients="$root/Clients"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

imports=$(grep -rhE '^ *(@[a-zA-Z_]+ )?(public |internal |private )?import ' "$root/Sources/ZIPFormat" \
    | awk '{ print $NF }' | sort -u | tr '\n' ' ')
for module in $imports; do
    case $module in
    Foundation | Darwin | Glibc | Musl) ;;
    *) echo "error: ZIPFormat imports $module" >&2; exit 1 ;;
    esac
done

for client in FormatClient DeflateClient ZlibCollision; do
    swift run --package-path "$clients/$client" --scratch-path "$scratch/$client" "$client"
done

# ZIPFormat alone must not pull in zlib's compressor.
program="$(swift build --package-path "$clients/FormatClient" --scratch-path "$scratch/FormatClient" --show-bin-path)/FormatClient"
if nm "$program" | grep -E ' _?(deflate|inflate)(Init2_|End)?$'; then
    echo "error: FormatClient refers to zlib" >&2
    exit 1
fi

if [ "${1:-}" = "--show-old-failure" ]; then
    log="$scratch/old.log"
    # A copy, so that no Package.resolved for the old revision stays behind.
    cp -R "$clients/ZlibCollision" "$scratch/old-client"
    if ZIP_REVISION=2a82ad06ab477db921b193fbb0c259e3fd0efcbd swift build \
        --package-path "$scratch/old-client" --scratch-path "$scratch/old" >"$log" 2>&1; then
        echo "error: the revision before the rename was expected to fail" >&2
        exit 1
    fi
    if ! grep "conflicting name: 'CZlib" "$log"; then
        echo "error: the revision before the rename fails for another reason:" >&2
        cat "$log" >&2
        exit 1
    fi
    echo "The revision before the rename fails as reported."
fi

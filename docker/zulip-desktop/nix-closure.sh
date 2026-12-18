#!/bin/sh
# Copies the Bombadil binary and exactly the Nix store paths it needs out of a
# full copy of the Bombadil image's /nix/store.
#
#   nix-closure.sh <store> <destination-root>
#
# The Bombadil image is a Nix layered image whose store also holds Chromium,
# fonts, coreutils and bash -- about 2 GB, none of which the desktop client
# uses. There is no `nix-store --query --requisites` to ask, because the image
# carries no Nix database, so this does what Nix itself does to discover
# references: scan each path for the names of other store paths, and follow
# them until nothing new turns up.
set -eu

store="$1"
dest="$2"

root="$(ls -d "$store"/*-bombadil-[0-9]* 2>/dev/null | head -n 1)"
if [ -z "$root" ]; then
    echo "nix-closure: no *-bombadil-<version> path under $store" >&2
    exit 1
fi

seen=""
todo="$(basename "$root")"
while [ -n "$todo" ]; do
    next=""
    for name in $todo; do
        case " $seen " in *" $name "*) continue ;; esac
        seen="$seen $name"
        refs="$(grep -r -a -o -h -E '/nix/store/[0-9a-z]{32}-[-.+_?=0-9A-Za-z]+' "$store/$name" 2>/dev/null \
            | sed 's|^/nix/store/||' | sort -u || true)"
        for ref in $refs; do
            [ -e "$store/$ref" ] || continue
            case " $seen $next " in *" $ref "*) ;; *) next="$next $ref" ;; esac
        done
    done
    todo="$next"
done

mkdir -p "$dest/nix/store" "$dest/usr/local/bin"
for name in $seen; do
    cp -a "$store/$name" "$dest/nix/store/"
done
ln -s "/nix/store/$(basename "$root")/bin/bombadil" "$dest/usr/local/bin/bombadil"

echo "nix-closure: $(basename "$root") plus $(( $(echo $seen | wc -w) - 1 )) dependencies:"
for name in $seen; do echo "  $name"; done

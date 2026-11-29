#!/bin/sh
set -eu
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
BUILD=$(mktemp -d /private/tmp/agentx-social-spec.XXXXXX)
trap 'rm -rf "$BUILD"' EXIT HUP INT TERM
swiftc -module-cache-path "$BUILD/module-cache" "$HERE/Verify.swift" -o "$BUILD/verify"
"$BUILD/verify" "$HERE/vectors.json"

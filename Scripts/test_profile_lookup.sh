#!/bin/sh
# Builds and runs the host-side profile lookup test on macOS.
#
#   Scripts/test_profile_lookup.sh
#
# The lookup table is plain C, so the test runs on the build host instead of a
# device: no SDK, no code signing, no simulator.
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
out=$(mktemp -t fluidity-profile-test)
trap 'rm -f "$out"' EXIT

clang -fobjc-arc -O0 -g \
    -I"$root/sources/krw" \
    -framework Foundation \
    -o "$out" \
    "$root/Scripts/test_profile_lookup.m" \
    "$root/sources/krw/target_profile.m"

"$out"

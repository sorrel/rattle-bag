#!/usr/bin/env bash
# Carbon Copy Cloner "after task" script: eject the backup destination.
#
# CCC runs an after-task script with the source path as $1 and the destination
# path as $2. This waits a little first (macOS may still be writing caches to
# a bootable destination), then unmounts and ejects the whole destination disk.
# It runs in the background so CCC can finish the task straight away.
#
# Settings (environment): EJECT_DELAY seconds to wait first (default 60).

set -uo pipefail

destination="${2:-}"
delay="${EJECT_DELAY:-60}"

if [[ -z "$destination" ]]; then
    printf '\n%s\n\n' "Usage: $0 <source> <destination>" >&2
    exit 1
fi

device="$(diskutil info "$destination" 2>/dev/null | awk '/Device Identifier/ {print $NF}')"

(
    sleep "$delay"
    if [[ -n "$device" ]]; then
        diskutil unmountDisk "$device" && diskutil eject "$device"
    else
        diskutil eject "$destination" || diskutil unmountDisk "$destination"
    fi
) >/dev/null 2>&1 &

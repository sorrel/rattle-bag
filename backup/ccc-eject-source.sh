#!/usr/bin/env bash
# Carbon Copy Cloner "after task" script: eject the source volume.
#
# CCC passes the source path as $1. Useful when the source is an external disk
# that was only attached for the backup.

set -uo pipefail

if [[ -z "${1:-}" ]]; then
    printf '\n%s\n\n' "Usage: $0 <source> [destination]" >&2
    exit 1
fi

diskutil eject "$1"

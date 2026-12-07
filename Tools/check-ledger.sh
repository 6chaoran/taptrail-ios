#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
stage="$(mktemp -d "${TMPDIR:-/tmp}/taptrail-checks.XXXXXX")"
trap 'rm -rf "$stage"' EXIT

"${SWIFTC:-swiftc}" -swift-version 5 "$@" \
    "$root/TapTrail/Core/LedgerEntry.swift" "$root/TapTrail/Core/LedgerStore.swift" "$root/TapTrail/Core/SpendingSummary.swift" \
    "$root/TapTrail/Core/CapturedPaymentTime.swift" "$root/TapTrail/Core/ShortcutCapture.swift" \
    "$root/Tools/LedgerChecks.swift" -o "$stage/ledger-checks"
"$stage/ledger-checks"

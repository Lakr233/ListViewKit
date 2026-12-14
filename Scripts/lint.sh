#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

failures=0

pass() {
    printf '  [ok] %s\n' "$1"
}

fail() {
    printf '  [FAIL] %s\n' "$1" >&2
    failures=$((failures + 1))
}

echo "Running ListViewKit static invariant lints..."

# 1. No debug print( calls in Sources/
print_hits="$(awk '
    {
        line = $0
        sub(/\/\/.*/, "", line)
        if (line ~ /(^|[^[:alnum:]_])print\(/) {
            printf "%s:%d:%s\n", FILENAME, FNR, $0
        }
    }
' Sources/*.swift)"
if [[ -n "$print_hits" ]]; then
    fail "Found debug print( statement(s) in Sources/:"
    printf '%s\n' "$print_hits" >&2
else
    pass "No print( debug statements in Sources/"
fi

# 2. No accidental Task.detached or @unchecked Sendable in Sources/
detached_hits="$(awk '
    {
        line = $0
        sub(/\/\/.*/, "", line)
        if (line ~ /Task\.detached/) {
            printf "%s:%d:%s\n", FILENAME, FNR, $0
        }
    }
' Sources/*.swift)"
if [[ -n "$detached_hits" ]]; then
    fail "Found Task.detached in Sources/:"
    printf '%s\n' "$detached_hits" >&2
else
    pass "No Task.detached in Sources/"
fi

unchecked_hits="$(awk '
    {
        line = $0
        sub(/\/\/.*/, "", line)
        if (line ~ /@unchecked[[:space:]]+Sendable/) {
            printf "%s:%d:%s\n", FILENAME, FNR, $0
        }
    }
' Sources/*.swift)"
if [[ -n "$unchecked_hits" ]]; then
    fail "Found @unchecked Sendable in Sources/:"
    printf '%s\n' "$unchecked_hits" >&2
else
    pass "No @unchecked Sendable in Sources/"
fi

# 3. ListLayoutEngine must remain platform-free (no UIKit/AppKit imports)
if grep -Eq '^[[:space:]]*import[[:space:]]+(UIKit|AppKit)\b' Sources/ListLayoutEngine.swift; then
    fail "Sources/ListLayoutEngine.swift must not import UIKit or AppKit"
else
    pass "ListLayoutEngine has no UIKit/AppKit imports"
fi

# 4. Base public classes must remain open
if grep -Eq '^[[:space:]]*open[[:space:]]+class[[:space:]]+ListView<' Sources/ListView.swift; then
    pass "ListView remains open class"
else
    fail "Sources/ListView.swift must declare 'open class ListView<...>'"
fi

if grep -Eq '^[[:space:]]*open[[:space:]]+class[[:space:]]+ListScrollView:[[:space:]]*UIScrollView' Sources/ListScrollView.swift \
    && grep -Eq '^[[:space:]]*open[[:space:]]+class[[:space:]]+ListScrollView:[[:space:]]*NSView' Sources/ListScrollView.swift; then
    pass "ListScrollView remains open class on UIKit and AppKit"
else
    fail "Sources/ListScrollView.swift must declare 'open class ListScrollView' for both UIScrollView and NSView"
fi

if grep -Eq '^[[:space:]]*open[[:space:]]+class[[:space:]]+ListRowView:[[:space:]]*UIView' Sources/ListRowView.swift \
    && grep -Eq '^[[:space:]]*open[[:space:]]+class[[:space:]]+ListRowView:[[:space:]]*NSView' Sources/ListRowView.swift; then
    pass "ListRowView remains open class on UIKit and AppKit"
else
    fail "Sources/ListRowView.swift must declare 'open class ListRowView' for both UIView and NSView"
fi

# 5. Hot-path properties/methods on ListView and ListRowView must remain non-open
hot_path_ok=1
for prop in contentOffset contentSize topInset; do
    if grep -Eq "^[[:space:]]*(override[[:space:]]+)?open[[:space:]]+var[[:space:]]+${prop}\b" Sources/ListView.swift; then
        fail "ListView.${prop} must not be declared open"
        hot_path_ok=0
    elif ! grep -Eq "^[[:space:]]*(override[[:space:]]+)?public[[:space:]]+final[[:space:]]+var[[:space:]]+${prop}\b" Sources/ListView.swift; then
        fail "ListView.${prop} must remain 'public final var' in Sources/ListView.swift"
        hot_path_ok=0
    fi
done

if grep -Eq '^[[:space:]]*open[[:space:]]+func[[:space:]]+rectForRow\(at' Sources/ListView*.swift; then
    fail "ListView.rectForRow(at:) must not be declared open"
    hot_path_ok=0
elif ! grep -Eq '^[[:space:]]*(public[[:space:]]+)?func[[:space:]]+rectForRow\(at[[:space:]]+index:[[:space:]]*Int\)' Sources/ListView+API.swift; then
    fail "ListView.rectForRow(at:) missing expected non-open declaration in Sources/ListView+API.swift"
    hot_path_ok=0
fi

placed_frame_count="$(grep -Ec '^[[:space:]]*public[[:space:]]+internal\(set\)[[:space:]]+var[[:space:]]+placedFrame:[[:space:]]*CGRect' Sources/ListRowView.swift || true)"
if grep -Eq '^[[:space:]]*open[[:space:]]+var[[:space:]]+placedFrame\b' Sources/ListRowView.swift || [[ "$placed_frame_count" -ne 2 ]]; then
    fail "ListRowView.placedFrame must remain 'public internal(set) var' (non-open) on both UIKit and AppKit"
    hot_path_ok=0
fi

if [[ "$hot_path_ok" -eq 1 ]]; then
    pass "Hot-path members (contentOffset, contentSize, topInset, rectForRow(at:), placedFrame) remain non-open"
fi

# 6. clearRowDisplacement zero-offset fast path guard
if awk '
    {
        line = $0
        sub(/\/\/.*/, "", line)
    }
    line ~ /func clearRowDisplacement\(/ { in_fn = 1 }
    in_fn {
        if (line ~ /guard[[:space:]]+row\.presentationOffset[[:space:]]*!=[[:space:]]*0[[:space:]]+else[[:space:]]*\{[[:space:]]*return[[:space:]]*\}/) saw_guard = 1
        if (line ~ /withoutImplicitAnimation/) { saw_without = 1; if (!saw_guard) exit 1 }
        if (line ~ /^[[:space:]]*\}[[:space:]]*$/) { in_fn = 0 }
    }
    END { exit (saw_guard && saw_without) ? 0 : 1 }
' Sources/ListView+RowAnimator.swift; then
    pass "clearRowDisplacement preserves zero-offset fast path before withoutImplicitAnimation"
else
    fail "clearRowDisplacement must guard 'row.presentationOffset != 0' before calling withoutImplicitAnimation"
fi

# 7. Package.swift sole external dependency is DisplayLink
pkg_deps="$(grep -E '^[[:space:]]*\.package\(' Package.swift || true)"
pkg_dep_count="$(printf '%s\n' "$pkg_deps" | grep -c '\.package(' || true)"
if [[ "$pkg_dep_count" -eq 1 ]] && printf '%s\n' "$pkg_deps" | grep -q 'DisplayLink'; then
    pass "Package.swift depends solely on DisplayLink"
else
    fail "Package.swift external dependencies drifted (expected only DisplayLink)"
fi

# 8. Benchmark LVK_BENCH keys consistency
bench_keys_raw="$(awk '
    /Benchmark\(key:/ {
        line = $0
        sub(/.*Benchmark\(key:[[:space:]]*"/, "", line)
        sub(/".*/, "", line)
        print line
    }
    /(framesKey|airbuildKey)[[:space:]]*=[[:space:]]*"/ {
        line = $0
        sub(/.*=[[:space:]]*"/, "", line)
        sub(/".*/, "", line)
        print line
    }
' Benchmarks/Benchmarks.swift)"

bench_keys_sorted="$(printf '%s\n' "$bench_keys_raw" | sort)"
bench_keys_unique="$(printf '%s\n' "$bench_keys_sorted" | uniq)"
expected_keys="$(printf '%s\n' airbuild append frames layout offset query reapply reflow update)"

if [[ "$bench_keys_sorted" != "$bench_keys_unique" ]]; then
    fail "Duplicate LVK_BENCH key(s) found in Benchmarks/Benchmarks.swift"
elif [[ "$bench_keys_sorted" != "$expected_keys" ]]; then
    fail "LVK_BENCH keys in Benchmarks/Benchmarks.swift drifted from expected set"
    printf 'Expected:\n%s\nActual:\n%s\n' "$expected_keys" "$bench_keys_sorted" >&2
elif ! grep -q 'Unknown LVK_BENCH key:' Benchmarks/Benchmarks.swift || ! grep -q 'exit(1)' Benchmarks/Benchmarks.swift; then
    fail "Benchmarks/Benchmarks.swift missing unknown LVK_BENCH key error handling"
else
    pass "Benchmarks LVK_BENCH keys and unknown-key error guard are consistent"
fi

# 9. No bare '#if canImport(AppKit)' in Sources/ (breaks Mac Catalyst where both UIKit and AppKit are importable)
bare_appkit_hits="$(grep -En '^[[:space:]]*#if[[:space:]]+canImport\(AppKit\)[[:space:]]*$' Sources/*.swift || true)"
if [[ -n "$bare_appkit_hits" ]]; then
    fail "Found bare '#if canImport(AppKit)' in Sources/ (use '#if !canImport(UIKit) && canImport(AppKit)' or '#elseif canImport(AppKit)'):"
    printf '%s\n' "$bare_appkit_hits" >&2
else
    pass "No bare '#if canImport(AppKit)' guards in Sources/ (Mac Catalyst safe)"
fi

# 10. Internal layout/scroll storage must not be widened to public/open
widened_storage_hits="$(grep -En '^[[:space:]]*(public|open)[[:space:]]+(final[[:space:]]+)?var[[:space:]]+(rowLayout|visibleRows|scrollingTarget|scrollDestination)\b' Sources/*.swift || true)"
if [[ -n "$widened_storage_hits" ]]; then
    fail "Internal storage unexpectedly widened to public/open:"
    printf '%s\n' "$widened_storage_hits" >&2
else
    pass "Internal layout/scroll storage remains non-public"
fi

if [[ "$failures" -gt 0 ]]; then
    printf 'Lint failed with %d error(s).\n' "$failures" >&2
    exit 1
fi

echo "All static invariant lints passed."

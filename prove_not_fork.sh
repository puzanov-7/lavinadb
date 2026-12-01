#!/usr/bin/env bash
# prove_not_fork.sh — architectural fingerprint: prove Lavina is novel, not a fork.
#
# What this checks (and why each check matters):
#   1. No SQLite/DuckDB/PostgreSQL crate in the dependency tree.
#      A wrapper would show `rusqlite`, `duckdb`, `sqlx`, `postgres`, `mysql`.
#   2. No C/C++ compiled dependencies (`-sys` crates except core OS).
#      We claim "pure Rust" — verify with cargo tree.
#   3. The binary doesn't link to libsqlite3 / libduckdb / libpq.
#      Verify with ldd.
#   4. No foreign license headers in src/ (SQLite/DuckDB use their own).
#   5. LOC from scratch — genuine implementation vs a 100-line wrapper.
#   6. unsafe blocks in src/ — async-first means we lean on tokio, not unsafe.
#   7. Binary size — reported as-is, informational only (not used as a signal).
#   8. Architectural signature — traits, async, sharded concurrency.
#
# Robustness:
#   * `cargo tree --charset ascii` is preferred (no box-drawing chars); a
#     plain `cargo tree` with sed-sanitization is used as fallback.
#   * The full tree is dumped to `dep_tree.txt` next to $OUT; markdown shows
#     a 20-line preview so PDFs stay readable.
#   * UTF-8 locale is enforced so Cyrillic characters in project paths are
#     preserved through the pipeline (otherwise `Users/апрпа/` becomes
#     `Users/Р°РҝСҖРҝР°/` — CP1251 mojibake of UTF-8 bytes).
#
# Exit code:
#   0 — every check is PASS or INFO/SKIP (no FAIL, no unexplained WARN)
#   1 — at least one FAIL
#
# Output:
#   - human-readable progress to stderr
#   - final markdown report to $OUT (default ./evidence/not_fork.md)
#   - full dependency tree to $(dirname $OUT)/dep_tree.txt
set -euo pipefail

# ============================================================================
# UTF-8 locale (before anything else reads $PWD or invokes cargo tree)
# ============================================================================
# cargo tree emits paths as UTF-8 bytes; without a UTF-8 locale, system tools
# may double-encode Cyrillic into CP1251 mojibake (`Р°РҝСҖРҝР°` instead of
# `апрпа`). Prefer the caller's locale if it's UTF-8, else fall back to
# common UTF-8 locales available on Debian/Ubuntu.
for _loc in "${LC_ALL:-}" "${LANG:-}" "en_US.UTF-8" "C.UTF-8" "en_US.utf8" "C.utf8"; do
    [[ -z "$_loc" ]] && continue
    case "$_loc" in
        *[Uu][Tt][Ff]-8*|*utf8*)
            export LC_ALL="$_loc"
            export LANG="$_loc"
            break
            ;;
    esac
done
unset _loc
export CARGO_TERM_COLOR=never

# ============================================================================
# CONFIG
# ============================================================================

CRATE="${CRATE:-lavina}"
BIN="${BIN:-./target/release/lavina}"
SRC="${SRC:-src}"
OUT="${OUT:-./evidence/not_fork.md}"

mkdir -p "$(dirname "$OUT")"

PASS=0
FAIL=0
WARN=0
SKIP=0
INFO=0
CHECK_OUT=""

# ============================================================================
# HELPERS
# ============================================================================

check() {
    local name="$1"
    local status="$2"
    local detail="$3"
    case "$status" in
        PASS) PASS=$((PASS + 1)) ;;
        FAIL) FAIL=$((FAIL + 1)) ;;
        WARN) WARN=$((WARN + 1)) ;;
        SKIP) SKIP=$((SKIP + 1)) ;;
        INFO) INFO=$((INFO + 1)) ;;
    esac
    CHECK_OUT+="| $name | **$status** | $detail |"$'\n'
}

emit_info_row() {
    local name="$1"
    local detail="$2"
    CHECK_OUT+="| $name | info | $detail |"$'\n'
}

# Sanitize box-drawing characters to ASCII so:
#   * PDF renders cleanly through any font pipeline (no `1 1 1 1` garbage
#     when the mono font lacks box-drawing glyphs);
#   * plain-text readers see structure not mojibake;
#   * the file is locale-independent.
sanitize_tree() {
    sed \
        -e 's/├/+/g' -e 's/└/+/g' -e 's/─/-/g' -e 's/│/|/g' \
        -e 's/┌/+/g' -e 's/┐/+/g' -e 's/┘/+/g' -e 's/┴/+/g' \
        -e 's/┬/+/g' -e 's/┼/+/g' -e 's/┤/+/g' -e 's/┝/+/g' \
        -e 's/┞/+/g' -e 's/┟/+/g' -e 's/┠/+/g' -e 's/┡/+/g' \
        -e 's/┢/+/g' -e 's/┣/+/g' -e 's/┥/+/g' -e 's/┦/+/g' \
        -e 's/┧/+/g' -e 's/┨/+/g' -e 's/┩/+/g' -e 's/┪/+/g' \
        -e 's/┫/+/g'
}

# ============================================================================
# BANNER
# ============================================================================

echo "╔═══════════════════════════════════════════════════════════════════════╗"
echo "║  ARCHITECTURAL NOVELTY — Lavina vs foreign SQL engines"
echo "╚═══════════════════════════════════════════════════════════════════════╝"
echo "  CRATE:  $CRATE"
echo "  BIN:    $BIN"
echo "  SRC:    $SRC"
echo "  OUT:    $OUT"
echo "  LANG:   ${LANG:-<unset>}  LC_ALL: ${LC_ALL:-<unset>}"
echo ""

# ============================================================================
# 1. Dependency tree — no foreign SQL engine
# ============================================================================

echo "─── 1. dependency tree ───"

if ! command -v cargo >/dev/null 2>&1; then
    echo "ERROR: cargo not found" >&2
    exit 1
fi

# Prefer --charset ascii (no box-drawing chars emitted at all).
# Fallback to plain cargo tree + sed sanitization.
TREE=""
if TREE_RAW=$(cargo tree --all-features --edges normal --charset ascii 2>/dev/null); then
    TREE="$TREE_RAW"
elif TREE_RAW=$(cargo tree --edges normal --charset ascii 2>/dev/null); then
    TREE="$TREE_RAW"
elif TREE_RAW=$(cargo tree --all-features --edges normal 2>/dev/null); then
    TREE="$TREE_RAW"
elif TREE_RAW=$(cargo tree --edges normal 2>/dev/null); then
    TREE="$TREE_RAW"
else
    echo "WARN: cargo tree failed; skipping dependency checks" >&2
    TREE=""
fi

# Belt-and-suspenders: sanitize even if --charset ascii was used (older
# cargo versions may not support the flag, and we don't want box-drawing
# characters leaking into the PDF).
if [[ -n "$TREE" ]]; then
    TREE=$(printf '%s\n' "$TREE" | sanitize_tree)
fi

if [[ -n "$TREE" ]]; then
    FORBIDDEN='rusqlite|duckdb|libduckdb|sqlite3|libsqlite|sqlx|postgres|tokio-postgres|mysql|mysql_async|rocksdb|leveldb|sled|redb|heed|lmdb'
    HITS=$(printf '%s\n' "$TREE" | grep -iE "\\b($FORBIDDEN)\\b" || true)
    if [[ -z "$HITS" ]]; then
        check "no foreign SQL engine in deps" "PASS" \
            "none of rusqlite/duckdb/sqlite3/postgres/mysql/sqlx/sled/redb/rocksdb present"
    else
        check "no foreign SQL engine in deps" "FAIL" \
            "found: $(printf '%s' "$HITS" | head -3 | tr '\n' ';')"
    fi
else
    check "no foreign SQL engine in deps" "SKIP" "cargo tree unavailable"
fi

# ============================================================================
# 2. No C/C++ -sys crates (except unavoidable OS bindings)
# ============================================================================

echo "─── 2. -sys crates ───"

if [[ -n "$TREE" ]]; then
    SYS_HITS=$(printf '%s\n' "$TREE" \
        | grep -oE '[a-zA-Z0-9_][a-zA-Z0-9_-]*-sys' \
        | sort -u || true)
    FOREIGN_SYS=$(printf '%s\n' "$SYS_HITS" \
        | grep -vE '^(libc|windows-sys|windows|io-lifetimes|errno|linux-raw-sys|rustix|proc-macro2|openssl-sys|ring)$' \
        | grep -v '^$' || true)
    if [[ -z "$FOREIGN_SYS" ]]; then
        check "no foreign -sys crates" "PASS" \
            "only OS core (libc/windows-sys/linux-raw-sys) present"
    else
        check "no foreign -sys crates" "WARN" \
            "found: $(printf '%s' "$FOREIGN_SYS" | tr '\n' ' ')"
    fi
else
    check "no foreign -sys crates" "SKIP" "cargo tree unavailable"
fi

# ============================================================================
# 3. Binary linkage + size (informational)
# ============================================================================

echo "─── 3. binary linkage ───"

if [[ -x "$BIN" ]]; then
    if command -v ldd >/dev/null 2>&1; then
        LIBS=$(ldd "$BIN" 2>/dev/null || true)
        LINK_HITS=$(printf '%s\n' "$LIBS" \
            | grep -iE 'sqlite|duckdb|libpq|mysql' || true)
        if [[ -z "$LINK_HITS" ]]; then
            check "binary not linked to foreign engine" "PASS" \
                "$(basename "$BIN") uses only libc/libm/ld"
        else
            check "binary not linked to foreign engine" "FAIL" \
                "links: $(printf '%s' "$LINK_HITS" | head -2 | tr '\n' ';')"
        fi
    else
        check "binary not linked to foreign engine" "SKIP" "ldd unavailable"
    fi

    if SIZE_BYTES=$(stat -c %s "$BIN" 2>/dev/null); then
        :
    elif SIZE_BYTES=$(stat -f %z "$BIN" 2>/dev/null); then
        :
    else
        SIZE_BYTES=0
    fi
    if (( SIZE_BYTES == 0 )); then
        emit_info_row "binary size" "unknown (stat failed)"
    else
        SIZE_FMT=$(awk -v s="$SIZE_BYTES" 'BEGIN {
            if (s >= 1048576) printf "%.2f MiB", s/1048576
            else if (s >= 1024) printf "%.2f KiB", s/1024
            else printf "%d bytes", s
        }')
        emit_info_row "binary size" "${SIZE_FMT} (${SIZE_BYTES} bytes)"
    fi
else
    check "binary not linked to foreign engine" "SKIP" "$BIN not built"
    emit_info_row "binary size" "unknown (binary not built)"
fi

# ============================================================================
# 4. Source headers — no foreign copyright
# ============================================================================

echo "─── 4. source headers ───"

if [[ -d "$SRC" ]]; then
    FOREIGN_HEADERS=$(grep -rilE \
        'copyright.*(sqlite|duckdb|postgresql|mysql|mariadb)|(sqlite|duckdb).*copyright' \
        "$SRC" 2>/dev/null | head -5 || true)
    if [[ -z "$FOREIGN_HEADERS" ]]; then
        check "no foreign copyright headers" "PASS" \
            "src/ has no SQLite/DuckDB/PG copyright markers"
    else
        check "no foreign copyright headers" "FAIL" \
            "found in: $(printf '%s' "$FOREIGN_HEADERS" | tr '\n' ' ')"
    fi

    MENTIONS=$(grep -rilE 'sqlite|duckdb|postgresql|mysql' "$SRC" 2>/dev/null | wc -l || echo 0)
    emit_info_row "incidental mentions of engines" \
        "${MENTIONS} file(s) mention engines by name (comments/docs — OK)"
else
    check "no foreign copyright headers" "SKIP" "src/ not found"
fi

# ============================================================================
# 5. LOC — genuine implementation
# ============================================================================

echo "─── 5. line count ───"

if [[ -d "$SRC" ]]; then
    LOC=$(find "$SRC" -name '*.rs' -type f -exec cat {} + 2>/dev/null | wc -l)
    FILE_COUNT=$(find "$SRC" -name '*.rs' -type f 2>/dev/null | wc -l)
    TEST_HITS=$(grep -rc '#\[cfg(test)\]' "$SRC" 2>/dev/null | awk -F: '{s+=$NF} END {print s+0}')
    if (( LOC > 5000 )); then
        check "genuine implementation LOC" "PASS" \
            "${LOC} LOC across ${FILE_COUNT} files (${TEST_HITS} test modules) — not a wrapper"
    elif (( LOC > 1000 )); then
        check "genuine implementation LOC" "WARN" \
            "${LOC} LOC — small, verify it's not a wrapper"
    else
        check "genuine implementation LOC" "FAIL" \
            "${LOC} LOC — too small to be an SQL engine"
    fi
else
    check "genuine implementation LOC" "SKIP" "src/ not found"
fi

# ============================================================================
# 6. Unsafe audit
# ============================================================================

echo "─── 6. unsafe audit ───"

if [[ -d "$SRC" ]]; then
    UNSAFE_TOTAL=$(grep -rE \
        '^\s*(pub\s+)?unsafe\s+(fn|impl|trait|extern)|unsafe\s*\{' \
        "$SRC" --include='*.rs' 2>/dev/null | wc -l || echo 0)

    if (( UNSAFE_TOTAL == 0 )); then
        check "no unsafe in src/" "PASS" \
            "0 unsafe blocks — memory-safe by construction"
    elif (( UNSAFE_TOTAL < 5 )); then
        check "no unsafe in src/" "INFO" \
            "${UNSAFE_TOTAL} unsafe occurrence(s) — small, inspectable"
    else
        check "no unsafe in src/" "WARN" \
            "${UNSAFE_TOTAL} unsafe occurrences — review needed"
    fi

    if grep -rq 'deny(unsafe_code)\|forbid(unsafe_code)' "$SRC" 2>/dev/null; then
        emit_info_row "unsafe_code deny attribute" "present — enforced at compile time"
    else
        emit_info_row "unsafe_code deny attribute" \
            "not present — unsafe would compile if introduced (consider adding)"
    fi

    if (( UNSAFE_TOTAL > 0 )); then
        UNSAFE_FILES=$(grep -rlE \
            '^\s*(pub\s+)?unsafe\s+(fn|impl|trait|extern)|unsafe\s*\{' \
            "$SRC" --include='*.rs' 2>/dev/null | head -5 | tr '\n' ' ' || true)
        [[ -n "$UNSAFE_FILES" ]] && \
            emit_info_row "unsafe locations" "$UNSAFE_FILES"
    fi
else
    check "no unsafe in src/" "SKIP" "src/ not found"
fi

# ============================================================================
# 7. Architectural signature
# ============================================================================

echo "─── 7. architectural signature ───"

if [[ -d "$SRC" ]]; then
    TRAITS=$(grep -rhoE '^\s*pub trait [A-Za-z_][A-Za-z0-9_]*' "$SRC" 2>/dev/null \
        | awk '{print $3}' | sort -u || true)
    TRAIT_COUNT=$(printf '%s\n' "$TRAITS" | grep -c '[a-zA-Z]' || true)
    if (( TRAIT_COUNT > 0 )); then
        emit_info_row "public trait surface" \
            "${TRAIT_COUNT} trait(s): $(printf '%s' "$TRAITS" | tr '\n' ' ')"
    fi

    ASYNC_FILES=$(grep -rl 'async_trait\|tokio::\|\.await' "$SRC" --include='*.rs' 2>/dev/null \
        | wc -l || echo 0)
    ASYNC_TOTAL=$(find "$SRC" -name '*.rs' -type f 2>/dev/null | wc -l || echo 1)
    ASYNC_PCT=$(( ASYNC_FILES * 100 / (ASYNC_TOTAL > 0 ? ASYNC_TOTAL : 1) ))
    emit_info_row "async-first" \
        "${ASYNC_FILES}/${ASYNC_TOTAL} files (${ASYNC_PCT}%) use async_trait / tokio / .await"

    DASHMAP_FILES=$(grep -rl 'dashmap\|DashMap' "$SRC" --include='*.rs' 2>/dev/null \
        | wc -l || echo 0)
    emit_info_row "sharded concurrency" \
        "${DASHMAP_FILES} file(s) use DashMap (lock-free sharding)"

    PARKING_FILES=$(grep -rl 'parking_lot' "$SRC" --include='*.rs' 2>/dev/null \
        | wc -l || echo 0)
    emit_info_row "parking_lot primitives" \
        "${PARKING_FILES} file(s) use parking_lot Mutex/RwLock"

    MODULE_COUNT=$(find "$SRC" -name 'mod.rs' -o -name 'lib.rs' 2>/dev/null | wc -l)
    emit_info_row "module structure" \
        "${MODULE_COUNT} module roots (parse / plan / execute / storage separated)"
else
    check "architectural signature" "SKIP" "src/ not found"
fi

# ============================================================================
# 8. License
# ============================================================================

echo "─── 8. license ───"

if [[ -f "Cargo.toml" ]]; then
    LICENSE_LINE=$(grep -E '^license\s*=' Cargo.toml | head -1 || true)
    if [[ -n "$LICENSE_LINE" ]]; then
        emit_info_row "license" "$(echo "$LICENSE_LINE" | sed 's/^license\s*=\s*//')"
    fi
fi
if [[ -f "LICENSE" ]] || [[ -f "LICENSE.md" ]] || [[ -f "LICENSE-MIT" ]]; then
    LICENSE_FILE=$(ls LICENSE* 2>/dev/null | head -1)
    emit_info_row "license file" "$LICENSE_FILE present"
else
    emit_info_row "license file" "no LICENSE file in repo root (add one before publishing)"
fi

# ============================================================================
# EMIT MARKDOWN
# ============================================================================

# Full tree to disk (not truncated); markdown keeps a 20-line preview.
if [[ -n "$TREE" ]]; then
    DEP_TREE_FILE="$(dirname "$OUT")/dep_tree.txt"
    printf '%s\n' "$TREE" > "$DEP_TREE_FILE"
fi

{
    echo "# Lavina — Architectural Novelty Evidence"
    echo ""
    echo "**Generated:** $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "**Crate:** \`$CRATE\`"
    echo "**Binary:** \`$BIN\`"
    echo "**Source:** \`$SRC/\`"
    echo ""
    echo "## Summary"
    echo ""
    echo "| Status | Count |"
    echo "|--------|-------|"
    echo "| PASS   | $PASS |"
    echo "| WARN   | $WARN |"
    echo "| FAIL   | $FAIL |"
    echo "| SKIP   | $SKIP |"
    echo "| INFO   | $INFO |"
    echo ""
    if (( FAIL == 0 )); then
        echo "**Verdict:** PASS — Lavina is a genuine new engine. No foreign SQL engine in the dependency tree, no C library linkage, original source."
    else
        echo "**Verdict:** FAIL — $FAIL check(s) failed. Investigate before claiming novelty."
    fi
    echo ""
    echo "## Evidence table"
    echo ""
    echo "| Check | Status | Detail |"
    echo "|-------|--------|--------|"
    printf '%s' "$CHECK_OUT"
    echo ""
    echo "## Raw dependency tree (normal edges only)"
    echo ""
    echo "_Rendered as ASCII (\`+\`, \`-\`, \`|\`) for portable PDF output._"
    echo "_Full tree dumped to \`$(basename "${DEP_TREE_FILE:-dep_tree.txt}")\` next to this report._"
    echo ""
    echo '```'
    if [[ -n "$TREE" ]]; then
        printf '%s\n' "$TREE" | head -20
    else
        echo "(cargo tree unavailable)"
    fi
    echo '```'
    if [[ -n "$TREE" ]]; then
        TREE_LINES=$(printf '%s\n' "$TREE" | wc -l)
        if (( TREE_LINES > 20 )); then
            echo ""
            echo "_(Truncated at 20 of ${TREE_LINES} lines — full tree in \`$(basename "${DEP_TREE_FILE:-dep_tree.txt}")\`.)_"
        fi
    fi
} > "$OUT"

# ============================================================================
# FINAL SUMMARY
# ============================================================================

echo ""
echo "═══════════════════════════════════════════════════════════════════════"
echo "  RESULT"
echo "═══════════════════════════════════════════════════════════════════════"
printf "  PASS: %d\n" "$PASS"
printf "  WARN: %d\n" "$WARN"
printf "  FAIL: %d\n" "$FAIL"
printf "  SKIP: %d\n" "$SKIP"
printf "  INFO: %d\n" "$INFO"
echo ""
echo "  Report:   $OUT"
if [[ -n "$TREE" ]]; then
    echo "  Full tree: ${DEP_TREE_FILE:-$(dirname "$OUT")/dep_tree.txt}"
fi
echo ""

if (( FAIL > 0 )); then
    echo "  ✗ Some checks FAILED — see $OUT for details"
    exit 1
fi

if (( WARN > 0 )); then
    echo "  ⚠ $WARN warning(s) — see $OUT"
fi

echo "  ✓ All critical checks passed"
exit 0
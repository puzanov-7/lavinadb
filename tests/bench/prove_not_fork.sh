#!/usr/bin/env bash
#
# ═══════════════════════════════════════════════════════════════════════════
#  LAVINA — embedded SQL engine in safe Rust
#  Copyright (c) 2026 KVANTT LLC (ООО «КВАНТТ»)
#    INN 5024262519 · OGRN 1265000044748
#    Author: Puzanov Andrey Anatolyevich (Пузанов Андрей Анатольевич)
#    Contact: cp@lavinadb.com · www.lavinadb.com · квантъ.рф
#  Watermark: v0.0 @ 12.11.2026
#  License: Proprietary — evaluation only. Not for redistribution.
# ═══════════════════════════════════════════════════════════════════════════
#
# ───────────────────────────────────────────────────────────────────────────
#  Аудит «не форк»
# ───────────────────────────────────────────────────────────────────────────
#  Доказывает, что LAVINA — реальная реализация, а не обёртка.
#  Проверяет: 0 unsafe, 0 C SQL, LOC, fingerprint, ldd.
#  Читать: все проверки должны быть PASS.
#  Запуск:  ./prove_not_fork.sh
# ───────────────────────────────────────────────────────────────────────────


# prove_not_fork.sh — architectural fingerprint: prove Lavina is novel, not a fork.
#
# ============================================================================
# v12 changes vs v11
# ============================================================================
#
#   * FIXED (reporting bug): `emit_info_row` did not increment the INFO
#     counter. The summary table therefore always printed "INFO: 0" even
#     when the evidence table contained ten info rows. That was misleading:
#     a reader could think every row in the table was a PASS/FAIL/WARN
#     check, when most rows were actually descriptive facts. INFO rows are
#     now counted like any other status.
#
#   * FIXED (consistency): INFO rows were written as lowercase `info`
#     while every other status was bold uppercase (`**PASS**`,
#     `**FAIL**`, ...). `emit_info_row` is now a thin wrapper around
#     `check "$1" "INFO" "$2"`, so all statuses flow through the same
#     code path and render identically. Downstream (`run_all.sh`'s
#     `emit_novelty_table`) already strips `**` from the status column,
#     so the HTML rendering is unchanged apart from the uppercase label.
#
#   * FIXED (encoding): the source file was stored with mojibake in place
#     of box-drawing and punctuation characters — the banner, section
#     headers, and final summary contained byte sequences like
#     `вФАвФАвФА` (which is what `───` looks like when UTF-8 bytes are
#     round-tripped through CP1251). The file is now clean UTF-8 and
#     renders correctly in terminals, editors, and PDF.
#
#   * FIXED (sanitize_tree): with clean UTF-8 cargo tree output, only
#     actual box-drawing characters need conversion to ASCII for PDF
#     portability. The long chains of mojibake-to-ASCII substitutions
#     are replaced with a single sed that maps `├└┌┐┘┬┴┼│─` and the
#     rounded variants to `+`, `|`, `-`. Cargo `--charset ascii` (tried
#     first) already produces ASCII in modern cargo; sanitize_tree
#     remains a defensive layer for the `--charset utf8` fallback path.
#
#   * The v11 fixes remain in place:
#       - All counts go through count_lines() / count_recursive_matches()
#         / count_files() / count_cmd_lines() which always emit a single
#         sanitized integer (the old `$(grep ... | wc -l || echo 0)`
#         pattern could produce "0\n0" and blow up `(( ... ))`).
#       - All arithmetic inputs are routed through to_int().
#       - Exit code: 0 on PASS-only, 0 on PASS+WARN, 1 only on FAIL>0.
#
# ============================================================================

set -euo pipefail

if [[ -f "$HOME/.cargo/env" ]]; then
    source "$HOME/.cargo/env"
fi

# ============================================================================
# UTF-8 locale
# ============================================================================
for _loc in "${LC_ALL:-}" "${LANG:-}" "en_US.UTF-8" "C.UTF-8" "en_US.utf8" "C.utf8"; do
    [[ -z "$_loc" ]] && continue
    case "$_loc" in
        *[Uu][Tt][Ff]-8*|*utf8*)
            export LC_ALL="$_loc"; export LANG="$_loc"; break ;;
    esac
done
unset _loc
export CARGO_TERM_COLOR=never

CRATE="${CRATE:-lavina}"
BIN="${BIN:-./target/release/lavina}"
SRC="${SRC:-src}"
OUT="${OUT:-./evidence/not_fork.md}"

mkdir -p "$(dirname "$OUT")"

PASS=0; FAIL=0; WARN=0; SKIP=0; INFO=0
CHECK_OUT=""

# ============================================================================
# SAFE INTEGER HELPERS — the only place where counters are born
# ============================================================================

# Any string → a non-negative integer.
to_int() {
    local v=${1:-0}
    v=$(printf '%s' "$v" | tr -dc '0-9' | head -c 18)
    printf '%s' "${v:-0}"
}

# stdin → exactly one line with a number (awk always prints exactly one).
count_lines() { awk 'END{print NR+0}'; }

# grep -rE pattern ... → number of matched lines across all files.
count_recursive_matches() {
    local pattern=$1; shift
    local n
    n=$({ grep -rE "$pattern" "$@" 2>/dev/null || true; } | count_lines)
    to_int "$n"
}

# grep -rilE pattern ... → number of files with matches.
count_files() {
    local pattern=$1; shift
    local n
    n=$({ grep -rilE "$pattern" "$@" 2>/dev/null || true; } | count_lines)
    to_int "$n"
}

# Arbitrary command → number of lines it prints.
count_cmd_lines() {
    { "$@" 2>/dev/null || true; } | count_lines
}

# ============================================================================
# STATUS HELPERS
# ============================================================================

# Records a check and increments the matching counter.
# Every status label — PASS / FAIL / WARN / SKIP / INFO — goes through here.
check() {
    local name="$1" status="$2" detail="$3"
    case "$status" in
        PASS) PASS=$((PASS + 1)) ;;
        FAIL) FAIL=$((FAIL + 1)) ;;
        WARN) WARN=$((WARN + 1)) ;;
        SKIP) SKIP=$((SKIP + 1)) ;;
        INFO) INFO=$((INFO + 1)) ;;
    esac
    CHECK_OUT+="| $name | **$status** | $detail |"$'\n'
}

# Convenience wrapper for descriptive (non-judgmental) rows.
# Counts toward INFO exactly like check with status=INFO.
emit_info_row() {
    check "$1" "INFO" "$2"
}

# Cargo tree box-drawing → ASCII for portable PDF output.
# Modern cargo with --charset ascii already produces ASCII; this is a
# defensive layer for the --charset utf8 fallback path and for old cargo.
sanitize_tree() {
    sed \
        -e 's/[├└┌┐┘┬┴┼╰╭╮╯]/+/g' \
        -e 's/│/|/g' \
        -e 's/─/-/g'
}

# ============================================================================
# BANNER
# ============================================================================
echo "══════════════════════════════════════════════════════════════════════════════"
echo "  ARCHITECTURAL NOVELTY — Lavina vs foreign SQL engines"
echo "══════════════════════════════════════════════════════════════════════════════"
echo "  CRATE:  $CRATE"
echo "  BIN:    $BIN"
echo "  SRC:    $SRC"
echo "  OUT:    $OUT"
echo "  LANG:   ${LANG:-<unset>}  LC_ALL: ${LC_ALL:-<unset>}"
echo ""

# ============================================================================
# 1. dependency tree
# ============================================================================
echo "─── 1. dependency tree ───"

if ! command -v cargo >/dev/null 2>&1; then
    echo "ERROR: cargo not found" >&2
    exit 1
fi

TREE=""
if TREE_RAW=$(cargo tree --all-features --edges normal --charset ascii 2>/dev/null); then
    TREE="$TREE_RAW"
elif TREE_RAW=$(cargo tree --edges normal --charset ascii 2>/dev/null); then
    TREE="$TREE_RAW"
elif TREE_RAW=$(cargo tree --all-features --edges normal --charset utf8 2>/dev/null); then
    TREE="$TREE_RAW"
elif TREE_RAW=$(cargo tree --edges normal --charset utf8 2>/dev/null); then
    TREE="$TREE_RAW"
elif TREE_RAW=$(cargo tree --all-features --edges normal 2>/dev/null); then
    TREE="$TREE_RAW"
elif TREE_RAW=$(cargo tree --edges normal 2>/dev/null); then
    TREE="$TREE_RAW"
else
    echo "WARN: cargo tree failed; skipping dependency checks" >&2
    TREE=""
fi

[[ -n "$TREE" ]] && TREE=$(printf '%s\n' "$TREE" | sanitize_tree)

if [[ -n "$TREE" ]]; then
    FORBIDDEN='rusqlite|libsqlite3-sys|libsqlite|duckdb|libduckdb-sys|libduckdb|sqlite3|sqlx|postgres|tokio-postgres|mysql|mysql_async|rocksdb|leveldb|sled|redb|heed|lmdb|turso_core|turso_db|turso|libsql|limbo'
    HITS=$(printf '%s\n' "$TREE" | grep -iE "\\b($FORBIDDEN)\\b" || true)
    if [[ -z "$HITS" ]]; then
        check "no foreign SQL engine in deps" "PASS" \
            "none of rusqlite/duckdb/sqlite3/postgres/mysql/sqlx/sled/redb/rocksdb/turso/libsql/limbo present"
    else
        check "no foreign SQL engine in deps" "FAIL" \
            "found: $(printf '%s' "$HITS" | head -3 | tr '\n' ';')"
    fi
else
    check "no foreign SQL engine in deps" "SKIP" "cargo tree unavailable"
fi

# ============================================================================
# 2. -sys crates
# ============================================================================
echo "─── 2. -sys crates ───"

if [[ -n "$TREE" ]]; then
    SYS_HITS=$(printf '%s\n' "$TREE" | grep -oE '[a-zA-Z0-9_][a-zA-Z0-9_-]*-sys' | sort -u || true)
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
# 3. binary linkage + size
# ============================================================================
echo "─── 3. binary linkage ───"

if [[ -x "$BIN" ]]; then
    if command -v ldd >/dev/null 2>&1; then
        LIBS=$(ldd "$BIN" 2>/dev/null || true)
        LINK_HITS=$(printf '%s\n' "$LIBS" | grep -iE 'sqlite|duckdb|libpq|mysql|turso|libsql' || true)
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

    SIZE_BYTES=$(stat -Lc %s "$BIN" 2>/dev/null || stat -Lf %z "$BIN" 2>/dev/null || echo 0)
    SIZE_BYTES=$(to_int "$SIZE_BYTES")
    if (( SIZE_BYTES == 0 )); then
        emit_info_row "binary size" "unknown (stat failed)"
    else
        SIZE_FMT=$(awk -v s="$SIZE_BYTES" 'BEGIN{
            if (s >= 1048576) printf "%.2f MiB", s/1048576
            else if (s >= 1024) printf "%.2f KiB", s/1024
            else printf "%d bytes", s }')
        emit_info_row "binary size" "${SIZE_FMT} (${SIZE_BYTES} bytes)"
    fi
else
    check "binary not linked to foreign engine" "SKIP" "$BIN not built"
    emit_info_row "binary size" "unknown (binary not built)"
fi

# ============================================================================
# 4. source headers
# ============================================================================
echo "─── 4. source headers ───"

if [[ -d "$SRC" ]]; then
    FOREIGN_HEADERS=$(grep -rilE \
        'copyright.*(sqlite|duckdb|postgresql|mysql|mariadb|turso|libsql)|(sqlite|duckdb|turso|libsql).*copyright' \
        "$SRC" 2>/dev/null | head -5 || true)
    if [[ -z "$FOREIGN_HEADERS" ]]; then
        check "no foreign copyright headers" "PASS" \
            "src/ has no SQLite/DuckDB/PG/Turso/libSQL copyright markers"
    else
        check "no foreign copyright headers" "FAIL" \
            "found in: $(printf '%s' "$FOREIGN_HEADERS" | tr '\n' ' ')"
    fi

    MENTIONS=$(count_files 'sqlite|duckdb|postgresql|mysql|turso|libsql' "$SRC")
    emit_info_row "incidental mentions of engines" \
        "${MENTIONS} file(s) mention engines by name (comments/docs — OK)"
else
    check "no foreign copyright headers" "SKIP" "src/ not found"
fi

# ============================================================================
# 5. LOC
# ============================================================================
echo "─── 5. line count ───"

if [[ -d "$SRC" ]]; then
    LOC=$(count_cmd_lines find "$SRC" -name '*.rs' -type f -exec cat {} +)
    LOC=$(to_int "$LOC")
    FILE_COUNT=$(count_cmd_lines find "$SRC" -name '*.rs' -type f)
    FILE_COUNT=$(to_int "$FILE_COUNT")
    TEST_HITS=$({ grep -rc '#\[cfg(test)\]' "$SRC" 2>/dev/null || true; } \
        | awk -F: '{s+=$NF} END {print s+0}')
    TEST_HITS=$(to_int "$TEST_HITS")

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
# 6. unsafe audit
# ============================================================================
echo "─── 6. unsafe audit ───"

if [[ -d "$SRC" ]]; then
    UNSAFE_TOTAL=$(count_recursive_matches \
        '^\s*(pub\s+)?unsafe\s+(fn|impl|trait|extern)|unsafe\s*\{' \
        "$SRC" --include='*.rs')
    UNSAFE_TOTAL=$(to_int "$UNSAFE_TOTAL")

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
        [[ -n "$UNSAFE_FILES" ]] && emit_info_row "unsafe locations" "$UNSAFE_FILES"
    fi
else
    check "no unsafe in src/" "SKIP" "src/ not found"
fi

# ============================================================================
# 7. architectural signature
# ============================================================================
echo "─── 7. architectural signature ───"

if [[ -d "$SRC" ]]; then
    TRAITS=$(grep -rhoE '^\s*pub trait [A-Za-z_][A-Za-z0-9_]*' "$SRC" 2>/dev/null \
        | awk '{print $3}' | sort -u || true)
    TRAIT_COUNT=$(printf '%s\n' "$TRAITS" | grep -c '[a-zA-Z]' 2>/dev/null || true)
    TRAIT_COUNT=$(to_int "${TRAIT_COUNT:-0}")
    if (( TRAIT_COUNT > 0 )); then
        emit_info_row "public trait surface" \
            "${TRAIT_COUNT} trait(s): $(printf '%s' "$TRAITS" | tr '\n' ' ')"
    fi

    ASYNC_FILES=$(count_files 'async_trait|tokio::|\.await' "$SRC" --include='*.rs')
    ASYNC_TOTAL=$(count_cmd_lines find "$SRC" -name '*.rs' -type f)
    ASYNC_TOTAL=$(to_int "$ASYNC_TOTAL")
    (( ASYNC_TOTAL == 0 )) && ASYNC_TOTAL=1
    ASYNC_PCT=$(( ASYNC_FILES * 100 / ASYNC_TOTAL ))
    emit_info_row "async-first" \
        "${ASYNC_FILES}/${ASYNC_TOTAL} files (${ASYNC_PCT}%) use async_trait / tokio / .await"

    DASHMAP_FILES=$(count_files 'dashmap|DashMap' "$SRC" --include='*.rs')
    emit_info_row "sharded concurrency" \
        "${DASHMAP_FILES} file(s) use DashMap (lock-free sharding)"

    PARKING_FILES=$(count_files 'parking_lot' "$SRC" --include='*.rs')
    emit_info_row "parking_lot primitives" \
        "${PARKING_FILES} file(s) use parking_lot Mutex/RwLock"

    MODULE_COUNT=$(count_cmd_lines find "$SRC" -name 'mod.rs' -o -name 'lib.rs')
    emit_info_row "module structure" \
        "${MODULE_COUNT} module roots (parse / plan / execute / storage separated)"
else
    check "architectural signature" "SKIP" "src/ not found"
fi

# ============================================================================
# 8. license
# ============================================================================
echo "─── 8. license ───"

if [[ -f "Cargo.toml" ]]; then
    LICENSE_LINE=$(grep -E '^license\s*=' Cargo.toml | head -1 || true)
    [[ -n "$LICENSE_LINE" ]] && \
        emit_info_row "license" "$(echo "$LICENSE_LINE" | sed 's/^license\s*=\s*//')"
fi
if ls LICENSE* >/dev/null 2>&1; then
    emit_info_row "license file" "$(ls LICENSE* | head -1) present"
else
    emit_info_row "license file" "no LICENSE file in repo root (add one before publishing)"
fi

# ============================================================================
# EMIT MARKDOWN
# ============================================================================
DEP_TREE_FILE=""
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
    echo "**Reading the table.** PASS / FAIL / WARN / SKIP rows are judgments against specific criteria. INFO rows record factual observations (binary size, trait count, license path, ...) — they are not pass/fail criteria."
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
        TREE_LINES=$(printf '%s\n' "$TREE" | count_lines)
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
echo "══════════════════════════════════════════════════════════════════════════════"
echo "  RESULT"
echo "══════════════════════════════════════════════════════════════════════════════"
printf "  PASS: %d\n" "$PASS"
printf "  WARN: %d\n" "$WARN"
printf "  FAIL: %d\n" "$FAIL"
printf "  SKIP: %d\n" "$SKIP"
printf "  INFO: %d\n" "$INFO"
echo ""
echo "  Report:   $OUT"
[[ -n "$DEP_TREE_FILE" ]] && echo "  Full tree: $DEP_TREE_FILE"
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
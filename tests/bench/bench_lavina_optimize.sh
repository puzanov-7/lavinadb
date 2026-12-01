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
#  Оптимизация под железо
# ───────────────────────────────────────────────────────────────────────────
#  Подбирает параметры LAVINA под текущее железо (multi-objective).
#  Учитывает: шум CPU, число ядер, доступную память.
#  Выводит: рекомендованные значения переменных окружения.
#  Читать: применяйте рекомендованные значения в production.
#  Запуск:  LAVINA_BIN=... ./bench_lavina_optimize.sh
# ───────────────────────────────────────────────────────────────────────────


# ═══════════════════════════════════════════════════════════════════════════════
# bench_lavina_optimize.sh v2.2
# ═══════════════════════════════════════════════════════════════════════════════
# Hardware-aware multi-objective optimizer with noise-aware sensitivity.
#
# v2.2 — full fix for the "timeout=1000 / maxrows=100000 from noise" failure:
#   * PROBE_REPEATS=3 per workload in sensitivity probe (default; override via env)
#   * CV (coefficient of variation) computed per workload from probe repeats
#   * Per-workload effective threshold = max(user_pct, 3×CV_w + 5%)
#   * Param is sensitive only if fold > threshold on MAJORITY of workloads
#     (instead of a single geomean that mixes signal with noise)
#   * Pareto filter: drop usefulness < 0.10 (junk members)
#   * No early exit if 0 sensitive params — falls through to P4 exhaustive
#     measurement of the single default config (best.env == best_safe.env)
#
# v2.1 — probe isolation, usefulness fix, CREATE INDEX, small-grid exhaustive:
#   * P1  probe measurements go to probe_runs.tsv, not runs.tsv
#   * P2  usefulness line in report uses single quotes, not backticks
#   * P3  point/mixed workloads issue CREATE INDEX before SELECT loop
#   * P4  small active grid → exhaustive cartesian measurement
#
# v2.0 — six bug fixes:
#   1. errs double-'0' under pipefail in measure_config_workload
#   2. SA `read -r best_cfg _` truncating config to "workers=N"
#   3. head -c 40 SIGPIPE killing automaton_coverage
#   4. sort | head -N SIGPIPE in _bo_impl
#   5. complexity_fit not filtering by workload → all O(N^2) 2.04
#   6. best.env not in .env-ready format
#   Plus: sensitivity probe, significance test, dual env output, usefulness.
# ═══════════════════════════════════════════════════════════════════════════════
set -Eeuo pipefail
trap 'echo "ERROR at line $LINENO: $BASH_COMMAND" >&2' ERR

# ═══════════════════════════════════════════════════════════════════════════════
# §0 CONFIG
# ═══════════════════════════════════════════════════════════════════════════════
LAVINA_BIN="${LAVINA_BIN:-./target/release/lavina}"
OUT_DIR="${OUT_DIR:-./lavina_opt}"
N_EXPLORE="${N_EXPLORE:-2000}"
N_VALIDATE="${N_VALIDATE:-10000}"
ITER="${ITER:-5}"
SAMPLES_PER_ITER="${SAMPLES_PER_ITER:-6}"
RSS_LIMIT_MB="${RSS_LIMIT_MB:-1000}"
TIMEOUT_SECS="${TIMEOUT_SECS:-300}"
TOP_K_VALIDATE="${TOP_K_VALIDATE:-3}"
RNG_SEED="${RNG_SEED:-$RANDOM}"
TIME_BUDGET_SECS="${TIME_BUDGET_SECS:-1800}"
PROBE_ONLY="${PROBE_ONLY:-0}"
SENS_THRESHOLD_PCT="${SENS_THRESHOLD_PCT:-15}"
PROBE_REPEATS="${PROBE_REPEATS:-3}"
SENS_MAJORITY="${SENS_MAJORITY:-1}"
FAST_MODE="${FAST_MODE:-0}"
WORKLOADS=(bulk1 bulk1000 point agg mixed)

mkdir -p "$OUT_DIR" "$OUT_DIR/hist" "$OUT_DIR/workloads"
WL_DIR="$OUT_DIR/workloads"
RUNS_TSV="$OUT_DIR/runs.tsv"
PROBE_TSV="$OUT_DIR/probe_runs.tsv"
REPORT_MD="$OUT_DIR/report.md"
BEST_ENV="$OUT_DIR/best.env"
BEST_SAFE_ENV="$OUT_DIR/best_safe.env"
PARETO_TSV="$OUT_DIR/pareto.tsv"
HW_TSV="$OUT_DIR/hardware.tsv"
SENS_TSV="$OUT_DIR/sensitivity.tsv"
SIG_TSV="$OUT_DIR/significance.tsv"

START_TS=$(date +%s)

# ═══════════════════════════════════════════════════════════════════════════════
# §1 HARDWARE + GRID + DEFAULTS
# ═══════════════════════════════════════════════════════════════════════════════
HW_CORES=1; HW_MEM_MB=2048; HW_L3_KB=0; HW_NUMA=1
HW_KERNEL="unknown"; HW_ARCH="unknown"

detect_hardware() {
    HW_CORES=1
    command -v nproc >/dev/null 2>&1 && HW_CORES=$(nproc 2>/dev/null || echo 1)
    (( HW_CORES < 1 )) && HW_CORES=1
    local m
    m=$(awk '/^MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo "")
    [[ -n "$m" ]] && (( m > 0 )) && HW_MEM_MB=$m
    local l3
    l3=$(sed 's/[^0-9]//g' /sys/devices/system/cpu/cpu0/cache/index3/size 2>/dev/null || echo "")
    [[ -n "$l3" ]] && (( l3 > 0 )) && HW_L3_KB=$l3
    if compgen -G "/sys/devices/system/node/node*" >/dev/null 2>&1; then
        HW_NUMA=$(ls -d /sys/devices/system/node/node* 2>/dev/null | wc -l)
    fi
    (( HW_NUMA < 1 )) && HW_NUMA=1
    HW_KERNEL=$(uname -r 2>/dev/null || echo unknown)
    HW_ARCH=$(uname -m 2>/dev/null || echo unknown)
    {
        echo -e "field\tvalue"
        echo -e "cores\t$HW_CORES"
        echo -e "mem_mb\t$HW_MEM_MB"
        echo -e "l3_kb\t$HW_L3_KB"
        echo -e "numa_nodes\t$HW_NUMA"
        echo -e "kernel\t$HW_KERNEL"
        echo -e "arch\t$HW_ARCH"
    } > "$HW_TSV"
}

PARAM_NAMES=(workers blocking stack timeout depth lock maxrows)
PARAM_SPECS=()
PARAM_SPECS_ACTIVE=()
declare -A PARAM_DEFAULT=()
declare -A PARAM_SENSITIVE=()

build_param_specs() {
    detect_hardware

    PARAM_DEFAULT[workers]="${DEFAULT_WORKERS:-$HW_CORES}"
    local bl=$(( HW_CORES * 2 ))
    (( bl < 4 )) && bl=4
    PARAM_DEFAULT[blocking]="${DEFAULT_BLOCKING:-$bl}"
    PARAM_DEFAULT[stack]="${DEFAULT_STACK:-2048}"
    PARAM_DEFAULT[timeout]="${DEFAULT_TIMEOUT:-30000}"
    PARAM_DEFAULT[depth]="${DEFAULT_DEPTH:-10}"
    PARAM_DEFAULT[lock]="${DEFAULT_LOCK:-5000}"
    PARAM_DEFAULT[maxrows]="${DEFAULT_MAXROWS:-1000000}"

    local w_grid="1,2"
    (( HW_CORES >= 4 )) && w_grid+=",4"
    (( HW_CORES >= 8 )) && w_grid+=",8"
    (( HW_CORES > 8 ))  && w_grid+=",$HW_CORES"
    w_grid=$(echo "$w_grid" | tr ',' '\n' | sort -nu | paste -sd,)

    local b_grid="2,4"
    (( HW_CORES >= 4 )) && b_grid+=",$(( HW_CORES * 2 ))"
    b_grid=$(echo "$b_grid" | tr ',' '\n' | sort -nu | paste -sd,)

    local mem_kb=$(( HW_MEM_MB * 1024 ))
    local max_stack=$(( mem_kb / ( HW_CORES * 4 ) ))
    (( max_stack < 512 ))  && max_stack=512
    (( max_stack > 8192 )) && max_stack=8192
    local s_grid="512,1024,2048"
    (( max_stack >= 4096 )) && s_grid+=",4096"
    if (( HW_L3_KB > 0 )); then
        local l3s=$(( HW_L3_KB / 4 ))
        (( l3s >= 512 && l3s <= max_stack )) && s_grid+=",$l3s"
    fi
    s_grid=$(echo "$s_grid" | tr ',' '\n' | sort -nu | paste -sd,)

    PARAM_SPECS=(
        "workers:$w_grid"
        "blocking:$b_grid"
        "stack:$s_grid"
        "timeout:1000,5000,30000"
        "depth:5,10,20"
        "lock:500,5000,30000"
        "maxrows:10000,100000,1000000"
    )
}

build_active_specs() {
    PARAM_SPECS_ACTIVE=()
    local i
    for ((i=0; i<${#PARAM_NAMES[@]}; i++)); do
        local pname="${PARAM_NAMES[$i]}"
        if [[ "${PARAM_SENSITIVE[$pname]:-0}" == "1" ]]; then
            PARAM_SPECS_ACTIVE+=("${PARAM_SPECS[$i]}")
        else
            PARAM_SPECS_ACTIVE+=("$pname:${PARAM_DEFAULT[$pname]}")
        fi
    done
}

# ═══════════════════════════════════════════════════════════════════════════════
# §2 WORKLOADS
# ═══════════════════════════════════════════════════════════════════════════════
gen_bulk1() {
    local n=$1 i
    echo "CREATE TABLE bench (id INT NOT NULL, k INT NOT NULL, c TEXT);"
    for ((i=1; i<=n; i++)); do
        echo "INSERT INTO bench (id,k,c) VALUES ($i,$i,'r$i');"
    done
}
gen_bulk1000() {
    local n=$1 i=1
    echo "CREATE TABLE bench (id INT NOT NULL, k INT NOT NULL, c TEXT);"
    while (( i <= n )); do
        local end=$(( i + 999 )); (( end > n )) && end=$n
        local line="INSERT INTO bench (id,k,c) VALUES " first=1 j
        for (( j=i; j<=end; j++ )); do
            (( first )) || line+=","
            line+="($j,$((j%100)),'r$j')"
            first=0
        done
        echo "${line};"
        i=$(( end + 1 ))
    done
}
gen_point() {
    local n=$1 i
    echo "CREATE TABLE bench (id INT NOT NULL, k INT NOT NULL, c TEXT);"
    for ((i=1; i<=n; i++)); do
        echo "INSERT INTO bench (id,k,c) VALUES ($i,$((i%100)),'r$i');"
    done
    echo "CREATE INDEX idx_bench_id ON bench (id);"
    for ((i=1; i<=n; i++)); do
        echo "SELECT c FROM bench WHERE id = $(( (i*997) % n + 1 ));"
    done
}
gen_agg() {
    local n=$1 i
    echo "CREATE TABLE bench (id INT NOT NULL, k INT NOT NULL, c TEXT);"
    for ((i=1; i<=n; i++)); do
        echo "INSERT INTO bench (id,k,c) VALUES ($i,$((i%100)),'r$i');"
    done
    echo "SELECT COUNT(*), SUM(k), AVG(k), MIN(k), MAX(k) FROM bench;"
}
gen_mixed() {
    local n=$1 half=$(( n / 2 )) i
    echo "CREATE TABLE bench (id INT NOT NULL, k INT NOT NULL, c TEXT);"
    for ((i=1; i<=half; i++)); do
        echo "INSERT INTO bench (id,k,c) VALUES ($i,$((i%100)),'r$i');"
    done
    echo "CREATE INDEX idx_bench_id ON bench (id);"
    for ((i=1; i<=half; i++)); do
        echo "SELECT c FROM bench WHERE id = $(( (i*997) % half + 1 ));"
    done
}
prepare_workloads() {
    local n=$1
    for w in "${WORKLOADS[@]}"; do
        local f="$WL_DIR/${w}_${n}.sql"
        [[ -s "$f" ]] && continue
        case "$w" in
            bulk1)    gen_bulk1    "$n" > "$f" ;;
            bulk1000) gen_bulk1000 "$n" > "$f" ;;
            point)    gen_point    "$n" > "$f" ;;
            agg)      gen_agg      "$n" > "$f" ;;
            mixed)    gen_mixed    "$n" > "$f" ;;
        esac
    done
}

# ═══════════════════════════════════════════════════════════════════════════════
# §3 MEASUREMENT
# ═══════════════════════════════════════════════════════════════════════════════
declare -A MEAS
MEAS[wall_ms]=0; MEAS[cpu_ms]=0; MEAS[rss_mb]=0; MEAS[verdict]="NO_SQL"

measure_config_workload() {
    local iter=$1 strat=$2 cfg=$3 wl=$4 n=$5
    local target="${6:-$RUNS_TSV}"
    local sql="$WL_DIR/${wl}_${n}.sql"
    [[ -s "$sql" ]] || { MEAS[wall_ms]=0; MEAS[cpu_ms]=0; MEAS[rss_mb]=0; MEAS[verdict]="NO_SQL"; return 0; }

    local env_args=()
    for kv in $cfg; do
        local k=${kv%%=*} v=${kv#*=}
        case "$k" in
            workers)  env_args+=("LAVINA_RUNTIME_WORKER_THREADS=$v") ;;
            blocking) env_args+=("LAVINA_RUNTIME_MAX_BLOCKING_THREADS=$v") ;;
            stack)    env_args+=("LAVINA_RUNTIME_STACK_SIZE_KB=$v") ;;
            timeout)  env_args+=("LAVINA_EXECUTOR_TIMEOUT_MS=$v") ;;
            depth)    env_args+=("LAVINA_EXECUTOR_MAX_DEPTH=$v") ;;
            lock)     env_args+=("LAVINA_ROW_LOCK_TIMEOUT_MS=$v") ;;
            maxrows)  env_args+=("LAVINA_MAX_RESULT_ROWS=$v") ;;
        esac
    done

    local out err tf t0 t1 wall_ms rc=0 cpu_ms=0 rss_mb=0
    out=$(mktemp); err=$(mktemp); tf=$(mktemp)
    t0=$(date +%s%N)
    env "${env_args[@]}" /usr/bin/time -v -o "$tf" \
        timeout "$TIMEOUT_SECS" "$LAVINA_BIN" < "$sql" > "$out" 2> "$err" || rc=$?
    t1=$(date +%s%N)
    wall_ms=$(( (t1 - t0) / 1000000 ))

    if [[ -s "$tf" ]]; then
        local u s rss
        u=$( { grep -a "User time"   "$tf" 2>/dev/null || true; } | awk -F': ' '{print $2}' | head -1 )
        s=$( { grep -a "System time" "$tf" 2>/dev/null || true; } | awk -F': ' '{print $2}' | head -1 )
        rss=$( { grep -a "Maximum resident set size" "$tf" 2>/dev/null || true; } | awk -F': ' '{print $2}' | head -1 )
        cpu_ms=$(awk -v u="${u:-0}" -v s="${s:-0}" 'BEGIN{printf "%d",(u+s)*1000}')
        rss_mb=$(( ${rss:-0} / 1024 ))
    fi

    local errs
    errs=$( { grep -cE 'Execution error|Parse error|Error:' "$out" "$err" 2>/dev/null || true; } \
          | awk -F: '{s+=$NF} END{print s+0}' )
    errs=${errs:-0}

    local verdict="PASS"
    (( rc == 124 ))                    && verdict="TIMEOUT"
    (( rc != 0 && rc != 124 ))         && verdict="FAIL"
    (( errs > 0 ))                     && verdict="ERROR"
    (( rss_mb >= RSS_LIMIT_MB ))       && verdict="RSS_LIMIT"
    (( cpu_ms == 0 && wall_ms >= 50 )) && cpu_ms=$wall_ms

    local hash
    hash=$(printf '%s' "$cfg" | md5sum | cut -d' ' -f1)

    printf "%d\t%d\t%s\t%s\t%s\t%s\t%d\t%d\t%d\t%s\t%s\n" \
        "$iter" "${ITER_COUNTER:-0}" "$strat" "$hash" "$cfg" "$wl" \
        "$wall_ms" "$cpu_ms" "$rss_mb" "$verdict" "$n" >> "$target"

    MEAS[wall_ms]=$wall_ms; MEAS[cpu_ms]=$cpu_ms
    MEAS[rss_mb]=$rss_mb; MEAS[verdict]=$verdict

    rm -f "$out" "$err" "$tf"
}

# ─── per-workload scores + CV, computed from PROBE_REPEATS runs per workload ──
declare -A MEAS_WL_SCORES=()
declare -A MEAS_WL_CV=()

measure_config_per_workload() {
    local cfg="$1" tag="$2" target="$3"
    local repeats="${4:-$PROBE_REPEATS}"
    MEAS_WL_SCORES=()
    MEAS_WL_CV=()
    local w r
    for w in "${WORKLOADS[@]}"; do
        local -a walls=()
        for ((r=1; r<=repeats; r++)); do
            measure_config_workload 0 "$tag" "$cfg" "$w" "$N_EXPLORE" "$target"
            walls+=("${MEAS[wall_ms]:-0}")
        done
        local med
        med=$(printf '%s\n' "${walls[@]}" | sort -n \
            | awk '{a[NR]=$1} END{ if (NR==0) print 0; else print a[int((NR+1)/2)] }')
        local cv
        cv=$(printf '%s\n' "${walls[@]}" | awk '
            BEGIN { n=0; s=0; s2=0 }
            $1 > 0 { n++; s+=$1; s2+=$1*$1 }
            END {
                if (n < 2) { print 0; exit }
                mean = s/n
                if (mean <= 0) { print 0; exit }
                var = s2/n - mean*mean
                if (var < 0) var = 0
                printf "%.2f", 100 * sqrt(var) / mean
            }')
        MEAS_WL_CV[$w]=${cv:-0}
        if (( med > 0 )); then
            MEAS_WL_SCORES[$w]=$(awk -v n="$N_EXPLORE" -v ms="$med" \
                'BEGIN{ if (ms>0) printf "%d", n*1000/ms; else print 1 }')
        else
            MEAS_WL_SCORES[$w]=1
        fi
    done
}

geomean_from_wl_scores() {
    local w
    for w in "${WORKLOADS[@]}"; do
        echo "${MEAS_WL_SCORES[$w]:-1}"
    done | awk '
        BEGIN { s=0; c=0 }
        { s += log($1+1e-9); c++ }
        END { if (c > 0) printf "%.0f\n", exp(s/c); else print 0 }'
}

default_config_string() {
    local cfg="" pname
    for pname in "${PARAM_NAMES[@]}"; do
        cfg+="$pname=${PARAM_DEFAULT[$pname]} "
    done
    echo "${cfg% }"
}

override_param() {
    local cfg="$1" pname="$2" val="$3" out="" kv k
    for kv in $cfg; do
        k=${kv%%=*}
        if [[ "$k" == "$pname" ]]; then out+="$k=$val "; else out+="$kv "; fi
    done
    echo "${out% }"
}

# ═══════════════════════════════════════════════════════════════════════════════
# §4 SENSITIVITY PROBE (noise-aware; per-workload; majority vote)
# ═══════════════════════════════════════════════════════════════════════════════
SENSITIVE_PARAMS=()
declare -A BASELINE_WL_SCORES=()
declare -A BASELINE_WL_CV=()
declare -A WL_MIN_SCORES=()
declare -A WL_MAX_SCORES=()

probe_sensitivity() {
    prepare_workloads "$N_EXPLORE"
    printf "iter\tcounter\tstrategy\thash\tconfig\tworkload\twall_ms\tcpu_ms\trss_mb\tverdict\tn_rows\n" > "$PROBE_TSV"

    local baseline_cfg
    baseline_cfg=$(default_config_string)

    echo "─── sensitivity probe: baseline (${PROBE_REPEATS} repeats per workload) ───"
    measure_config_per_workload "$baseline_cfg" "sens_baseline" "$PROBE_TSV" "$PROBE_REPEATS"

    local w
    for w in "${WORKLOADS[@]}"; do
        BASELINE_WL_SCORES[$w]=${MEAS_WL_SCORES[$w]:-1}
        BASELINE_WL_CV[$w]=${MEAS_WL_CV[$w]:-0}
    done

    local baseline_med
    baseline_med=$(geomean_from_wl_scores)

    # Max CV across workloads = conservative noise floor
    local noise_cv
    noise_cv=$(for w in "${WORKLOADS[@]}"; do echo "${BASELINE_WL_CV[$w]}"; done \
        | sort -n | tail -1)
    noise_cv=${noise_cv:-0}

    echo "  baseline geomean:  $baseline_med rows/sec"
    echo "  per-workload CV:   $(for w in "${WORKLOADS[@]}"; do printf '%s=%s%% ' "$w" "${BASELINE_WL_CV[$w]}"; done)"
    echo "  noise CV (max):    ${noise_cv}%"
    echo "  user threshold:    ${SENS_THRESHOLD_PCT}%"

    printf "param\tmin_val\tmax_val\tmax_wl_fold\tn_significant\tn_workloads\tsensitive\tnoise_cv\n" > "$SENS_TSV"

    local i
    for ((i=0; i<${#PARAM_NAMES[@]}; i++)); do
        local pname="${PARAM_NAMES[$i]}"
        local spec="${PARAM_SPECS[$i]}"
        local grid_csv="${spec#*:}"
        local -a grid=()
        IFS=',' read -ra grid <<< "$grid_csv"
        local nv=${#grid[@]}
        if (( nv < 2 )); then
            PARAM_SENSITIVE[$pname]=0
            printf "%s\t%s\t%s\t0\t0\t%d\t0\t%s\n" \
                "$pname" "${grid[0]}" "${grid[0]}" "${#WORKLOADS[@]}" "$noise_cv" >> "$SENS_TSV"
            continue
        fi

        local min_val="${grid[0]}"
        local max_val="${grid[$((nv-1))]}"
        local cfg_min cfg_max
        cfg_min=$(override_param "$baseline_cfg" "$pname" "$min_val")
        cfg_max=$(override_param "$baseline_cfg" "$pname" "$max_val")

        echo "  probing $pname: $min_val → $max_val (${PROBE_REPEATS}× per workload)"

        measure_config_per_workload "$cfg_min" "sens_${pname}_min" "$PROBE_TSV" "$PROBE_REPEATS"
        local ww
        for ww in "${WORKLOADS[@]}"; do WL_MIN_SCORES[$ww]=${MEAS_WL_SCORES[$ww]:-1}; done

        measure_config_per_workload "$cfg_max" "sens_${pname}_max" "$PROBE_TSV" "$PROBE_REPEATS"
        for ww in "${WORKLOADS[@]}"; do WL_MAX_SCORES[$ww]=${MEAS_WL_SCORES[$ww]:-1}; done

        local max_wl_fold="0"
        local n_significant=0
        local n_wl=${#WORKLOADS[@]}
        for ww in "${WORKLOADS[@]}"; do
            local fold_w
            fold_w=$(awk -v a="${WL_MIN_SCORES[$ww]}" -v b="${WL_MAX_SCORES[$ww]}" '
                BEGIN {
                    if (a <= 0 || b <= 0) { print 0; exit }
                    m = (a > b ? a : b)
                    d = (b >= a ? b - a : a - b)
                    printf "%.2f", 100 * d / m
                }')
            local threshold_w
            threshold_w=$(awk -v user="$SENS_THRESHOLD_PCT" -v cv="${BASELINE_WL_CV[$ww]}" '
                BEGIN {
                    cv_thr = 3 * cv + 5
                    printf "%.2f", (user > cv_thr ? user : cv_thr)
                }')
            if awk -v f="$fold_w" -v m="$max_wl_fold" 'BEGIN{exit !(f > m)}'; then
                max_wl_fold="$fold_w"
            fi
            if awk -v f="$fold_w" -v t="$threshold_w" 'BEGIN{exit !(f >= t)}'; then
                n_significant=$(( n_significant + 1 ))
            fi
        done

        local need
        if (( SENS_MAJORITY == 1 )); then
            need=$(( (n_wl + 1) / 2 ))
            (( need < 1 )) && need=1
        else
            need=1
        fi

        local sensitive=0
        if (( n_significant >= need )); then
            sensitive=1
            PARAM_SENSITIVE[$pname]=1
            SENSITIVE_PARAMS+=("$pname")
        else
            PARAM_SENSITIVE[$pname]=0
        fi

        printf "%s\t%s\t%s\t%s\t%d\t%d\t%d\t%s\n" \
            "$pname" "$min_val" "$max_val" "$max_wl_fold" \
            "$n_significant" "$n_wl" "$sensitive" "$noise_cv" >> "$SENS_TSV"

        echo "    max_fold=${max_wl_fold}% significant=${n_significant}/${n_wl} (need ${need}) sensitive=$sensitive"
    done

    echo "─── sensitive params: ${SENSITIVE_PARAMS[*]:-<none>} ───"
    if (( ${#SENSITIVE_PARAMS[@]} == 0 )); then
        echo "NOTE: no params affect measurement above noise floor." >&2
        echo "NOTE: best.env will equal best_safe.env (all defaults)." >&2
    fi
}

# ═══════════════════════════════════════════════════════════════════════════════
# §5 SEARCH STRATEGIES
# ═══════════════════════════════════════════════════════════════════════════════
lhs_sample() {
    local n=$1
    local -a result=()
    local s
    for ((s=0; s<n; s++)); do result+=(""); done

    local spec
    for spec in "${PARAM_SPECS_ACTIVE[@]}"; do
        local pname=${spec%%:*}
        local vals_csv=${spec#*:}
        local -a vals=()
        IFS=',' read -ra vals <<< "$vals_csv"
        local nv=${#vals[@]}
        local -a bins=()
        for ((s=0; s<n; s++)); do
            local b=$(( s * nv / n ))
            (( b >= nv )) && b=$(( nv - 1 ))
            bins+=("$b")
        done
        local i
        for ((i=n-1; i>0; i--)); do
            local j=$(( RANDOM % (i+1) ))
            local t=${bins[$i]}; bins[$i]=${bins[$j]}; bins[$j]=$t
        done
        for ((s=0; s<n; s++)); do
            result[$s]+="$pname=${vals[${bins[$s]}]} "
        done
    done
    for ((s=0; s<n; s++)); do
        result[$s]="${result[$s]% }"
    done
    printf '%s\n' "${result[@]}"
}

cartesian_product() {
    local -a result=("")
    local spec
    for spec in "${PARAM_SPECS_ACTIVE[@]}"; do
        local pname=${spec%%:*}
        local vals_csv=${spec#*:}
        local -a vals=()
        IFS=',' read -ra vals <<< "$vals_csv"
        local -a new_result=()
        local r v
        for r in "${result[@]}"; do
            for v in "${vals[@]}"; do
                new_result+=("${r:+$r }${pname}=$v")
            done
        done
        result=("${new_result[@]}")
    done
    printf '%s\n' "${result[@]}"
}

_bo_impl() {
    local n_query=$1
    local -a cand
    mapfile -t cand < <(lhs_sample 120)

    local -a known
    mapfile -t known < <(
        awk -F'\t' -v runs="$RUNS_TSV" '
        BEGIN {
            while ((getline line < runs) > 0) {
                nf = split(line, F, "\t"); if (nf < 11 || F[8]+0 <= 0) continue
                key = F[5]
                if (!(key in seen)) { seen[key]=1; configs[++nc]=key }
                work[key, F[6]] = F[11]*1000.0/F[8]
            }
            close(runs)
            for (k=1;k<=nc;k++) {
                c=configs[k]; sc=0; cnt=0
                for (w in work) {
                    split(w, wp, SUBSEP)
                    if (wp[1]==c) { sc+=log(work[w]+1e-9); cnt++ }
                }
                if (cnt>0) {
                    split(c, a, " ")
                    line=""
                    for (i=1;i<=7;i++){ split(a[i],p,"="); line=line (i>1?" ":"") p[2] }
                    print exp(sc/cnt) "\t" line
                }
            }
        }'
    )

    (( ${#known[@]} == 0 )) && { lhs_sample "$n_query"; return; }

    local known_str
    known_str=$(printf '%s\n' "${known[@]}" | tr '\n' '|')

    local -a scored=()
    local ci
    for ((ci=0; ci<${#cand[@]}; ci++)); do
        local cvec=""
        for kv in ${cand[$ci]}; do cvec+="${kv#*=} "; done
        scored+=("$(echo "$cvec" | awk -v ks="$known_str" '
            BEGIN {
                nk = split(ks, K, "|")
                n_bw = 3
                bw[1] = 0.3; bw[2] = 0.6; bw[3] = 1.2
                for (i=1; i<=nk; i++) {
                    if (K[i]=="") continue
                    split(K[i], a, "\t")
                    y[i] = a[1] + 0
                    split(a[2], xa, " ")
                    for (j=1; j<=7; j++) X[i,j] = xa[j] + 0
                }
            }
            {
                for (j=1; j<=7; j++) q[j] = $j + 0
                mu_ens = 0; sig_ens = 0
                for (b=1; b<=n_bw; b++) {
                    sw=0; swy=0; sw2=0
                    for (i=1; i<=nk; i++) {
                        d2 = 0
                        for (j=1; j<=7; j++) { dx=(q[j]-X[i,j])/100.0; d2 += dx*dx }
                        if (d2 > 100) d2 = 100
                        w = exp(-d2 / (2*bw[b]*bw[b]))
                        sw += w; swy += w*y[i]; sw2 += w*w
                    }
                    if (sw > 0) {
                        mu_ens  += (swy / sw) / n_bw
                        neff     = sw*sw / (sw2 + 1e-9)
                        sig_ens += (1.0 / sqrt(neff + 1)) / n_bw
                    }
                }
                print (mu_ens + 1.2*sig_ens) "\t" mu_ens
            }')")
    done

    local k
    for ((k=0; k<${#cand[@]}; k++)); do
        echo "${scored[$k]} ${cand[$k]}"
    done | sort -rn | head -"$n_query" | cut -d' ' -f2- || true
}

bo_sample() { _bo_impl "$1"; }

sa_sample() {
    local n=$1
    local best_cfg=""
    best_cfg=$(awk -F'\t' -v runs="$RUNS_TSV" '
        BEGIN {
            while ((getline line < runs) > 0) {
                nf = split(line, F, "\t"); if (nf < 11 || F[8]+0 <= 0) continue
                cfg = F[5]; sc = log(F[11]*1000.0/F[8]+1)
                if (!(cfg in seen)) { seen[cfg]=1; sum[cfg]=0; cnt[cfg]=0 }
                sum[cfg] += sc; cnt[cfg]++
            }
            close(runs)
            best=""; bs=-1e18
            for (c in seen) { s=sum[c]/cnt[c]; if (s>bs) { bs=s; best=c } }
            if (best != "") print best
        }')
    [[ -z "$best_cfg" ]] && { lhs_sample "$n"; return; }

    local -a out=()
    local cur="$best_cfg" accepted=0 s
    for ((s=0; s<n*3 && accepted<n; s++)); do
        local pid=$((RANDOM % ${#PARAM_NAMES[@]}))
        local pname=${PARAM_NAMES[$pid]}
        local spec="${PARAM_SPECS_ACTIVE[$pid]}"
        local vals_csv="${spec#*:}"
        local -a vals=()
        IFS=',' read -ra vals <<< "$vals_csv"
        local nv=${#vals[@]}
        local newval="${vals[$((RANDOM % nv))]}"
        local newcfg="" kv k
        for kv in $cur; do
            k=${kv%%=*}
            if [[ "$k" == "$pname" ]]; then newcfg+="$k=$newval "; else newcfg+="$kv "; fi
        done
        cur="${newcfg% }"
        out+=("$cur")
        accepted=$((accepted+1))
    done
    printf '%s\n' "${out[@]}"
}

hamming_robust() {
    local n=$1
    local -a cand
    mapfile -t cand < <(lhs_sample $((n*4)))
    (( ${#cand[@]} == 0 )) && return
    local -a picked=()
    picked+=("${cand[0]}")
    while (( ${#picked[@]} < n )); do
        local best_c="" best_h=-1 c
        for c in "${cand[@]}"; do
            local min_h=999 p
            for p in "${picked[@]}"; do
                local h
                h=$(echo "$c|$p" | awk -F'|' '{
                    n1=split($1,a," "); n2=split($2,b," ")
                    s=0
                    for (i=1;i<=7;i++) {
                        split(a[i],x,"="); split(b[i],y,"=")
                        if (x[2] != y[2]) s++
                    }
                    print s
                }' || echo 999)
                (( h < min_h )) && min_h=$h
            done
            if (( min_h > best_h )); then best_h=$min_h; best_c="$c"; fi
        done
        picked+=("$best_c")
    done
    printf '%s\n' "${picked[@]}"
}

# ═══════════════════════════════════════════════════════════════════════════════
# §6 FEASIBILITY + PARETO (with usefulness filter)
# ═══════════════════════════════════════════════════════════════════════════════
is_feasible() {
    local cfg=$1 w=0 b=0 s=0 t=0 d=0 l=0 m=0 kv k v
    for kv in $cfg; do
        k=${kv%%=*}; v=${kv#*=}
        case "$k" in
            workers) w=$v ;; blocking) b=$v ;; stack) s=$v ;;
            timeout) t=$v ;; depth) d=$v ;; lock) l=$v ;; maxrows) m=$v ;;
        esac
    done
    local budget_kb=$(( HW_MEM_MB * 1024 ))
    (( w * s > budget_kb / 2 )) && return 1
    (( b * s > budget_kb / 2 )) && return 1
    (( t < 1000 )) && return 1
    (( d < 1 )) && return 1
    (( m < 1000 )) && return 1
    return 0
}

pareto_front() {
    awk -F'\t' -v runs="$RUNS_TSV" '
    BEGIN {
        while ((getline line < runs) > 0) {
            nf = split(line, F, "\t"); if (nf < 11 || F[8]+0 <= 0) continue
            cfg=F[5]; wl=F[6]; sc=F[11]*1000.0/F[8]
            key=cfg SUBSEP wl
            if (!(key in seen) || sc > M[key]) { seen[key]=1; M[key]=sc }
            if (!(wl in all_wl)) { all_wl[wl]=1; wl_list[++n_wl]=wl }
            if (!(cfg in cfg_seen)) { cfg_seen[cfg]=1; cfgs[++n_cfg]=cfg }
        }
        close(runs)
        for (i=1;i<=n_cfg;i++) {
            c=cfgs[i]
            for (j=1;j<=n_wl;j++) {
                w=wl_list[j]
                Mx[i,j] = (c SUBSEP w in M) ? M[c SUBSEP w] : 0
            }
        }
        for (j=1;j<=n_wl;j++) {
            best_w[j]=0
            for (i=1;i<=n_cfg;i++) if (Mx[i,j] > best_w[j]) best_w[j]=Mx[i,j]
        }
        for (i=1;i<=n_cfg;i++) {
            dominated=0
            for (j=1;j<=n_cfg;j++) {
                if (i==j) continue
                ge=1; gt=0
                for (k=1;k<=n_wl;k++) {
                    if (Mx[j,k] < Mx[i,k]) { ge=0; break }
                    if (Mx[j,k] > Mx[i,k]) gt=1
                }
                if (ge && gt) { dominated=1; break }
            }
            if (!dominated) {
                s=0; min_r=1e18
                for (k=1;k<=n_wl;k++) {
                    s += log(Mx[i,k]+1e-9)
                    r = (best_w[k] > 0) ? Mx[i,k]/best_w[k] : 1
                    if (r < min_r) min_r = r
                }
                if (min_r < 0.10) continue
                printf "%.4f\t%.3f\t%s\n", exp(s/n_wl), min_r, cfgs[i]
            }
        }
    }' | sort -t$'\t' -k1,1 -rn
}

# ═══════════════════════════════════════════════════════════════════════════════
# §7 ANALYSIS
# ═══════════════════════════════════════════════════════════════════════════════
complexity_fit() {
    awk -F'\t' -v runs="$RUNS_TSV" -v target="$1" -v wl="$2" '
    BEGIN {
        while ((getline line < runs) > 0) {
            nf=split(line,F,"\t"); if (nf<11 || F[8]+0<=0) continue
            if (F[5]!=target) continue
            if (F[6]!=wl) continue
            nr=F[11]+0
            if (nr<100) continue
            # Use wall_ms (F[7]) as the metric, not cpu_ms (F[8]): fast queries
            # often have cpu_ms=0 (below /usr/bin/time resolution) while
            # wall_ms is a valid measurement. The old filter silently dropped
            # valid data points, leaving bulk1000 with np=1 and 'insufficient_n'.
            if (F[7]+0<=0) continue
            if (!(nr in sum)) { sum[nr]=0; cnt[nr]=0 }
            sum[nr]+=F[7]+0; cnt[nr]++
        }
        close(runs)
        np=0
        for (k in sum) { np++; xs[np]=log(k); ys[np]=log(sum[k]/cnt[k]) }
        if (np<2) { print "insufficient_n"; exit }
        sx=0;sy=0;sxx=0;sxy=0
        for (i=1;i<=np;i++) { sx+=xs[i]; sy+=ys[i]; sxx+=xs[i]*xs[i]; sxy+=xs[i]*ys[i] }
        det=np*sxx-sx*sx
        if (det==0) { print "undefined"; exit }
        a=(np*sxy-sx*sy)/det
        if (a<0.3) print "O(1) (" sprintf("%.2f",a) ")"
        else if (a<0.7) print "O(log N) (" sprintf("%.2f",a) ")"
        else if (a<1.3) print "O(N) (" sprintf("%.2f",a) ")"
        else if (a<2.3) print "O(N^2) (" sprintf("%.2f",a) ")"
        else print "O(N^>2) (" sprintf("%.2f",a) ")"
    }'
}

bootstrap_ci() {
    awk -F'\t' -v runs="$RUNS_TSV" -v target="$1" '
    BEGIN {
        while ((getline line < runs) > 0) {
            nf=split(line,F,"\t"); if (nf<11 || F[8]+0<=0) continue
            if (F[5]!=target) continue
            v[++n]=F[11]*1000.0/F[8]
        }
        close(runs)
        if (n<3) { print "n/a\tn/a\tn/a"; exit }
        srand(42)
        for (b=1;b<=500;b++) {
            sum=0
            for (i=1;i<=n;i++) { idx=int(rand()*n)+1; sum+=v[idx] }
            boots[b]=sum/n
        }
        for (i=1;i<=500;i++) for (j=i+1;j<=500;j++)
            if (boots[j]<boots[i]) { t=boots[i];boots[i]=boots[j];boots[j]=t }
        printf "%.1f\t%.1f\t%.1f\n", boots[13], boots[250], boots[488]
    }'
}

significance_test() {
    local top_n=5
    local -a cfgs=()
    mapfile -t cfgs < <(head -"$top_n" "$PARETO_TSV" | cut -f3)
    printf "config\tmedian\tci_lo\tci_hi\ttied_with_top1\n" > "$SIG_TSV"
    local top_lo="" top_hi="" i
    for ((i=0; i<${#cfgs[@]}; i++)); do
        local cfg="${cfgs[$i]}"
        [[ -z "$cfg" ]] && continue
        local ci lo med hi
        ci=$(bootstrap_ci "$cfg")
        IFS=$'\t' read -r lo med hi <<< "$ci"
        if (( i == 0 )); then top_lo=$lo; top_hi=$hi; fi
        local tied="n/a"
        if [[ "$lo" != "n/a" && -n "$top_lo" && "$top_lo" != "n/a" ]]; then
            if awk -v a="$lo" -v b="$hi" -v c="$top_lo" -v d="$top_hi" \
                'BEGIN{exit !((a <= d) && (b >= c))}'; then
                tied="yes"
            else
                tied="no"
            fi
        fi
        printf "%s\t%s\t%s\t%s\t%s\n" "$cfg" "$med" "$lo" "$hi" "$tied" >> "$SIG_TSV"
    done
}

run_analysis_decorative() {
    local iter=$1 snap="$OUT_DIR/hist/iter${iter}.md"
    [[ -d "$OUT_DIR/hist" ]] || return 0
    {
        echo "# Iteration $iter — snapshot"
        echo ""
        echo "## Pareto (top-10 by score)"
        pareto_front > "$PARETO_TSV"
        head -10 "$PARETO_TSV" | awk -F'\t' 'BEGIN{print "| score | usefulness | config |"; print "|-------|------------|--------|"} {printf "| %s | %s | `%s` |\n", $1, $2, $3}'
    } > "$snap"
    echo "  ✓ $snap"
}

# ═══════════════════════════════════════════════════════════════════════════════
# §8 OUTPUT
# ═══════════════════════════════════════════════════════════════════════════════
param_to_env_key() {
    case "$1" in
        workers)  echo "RUNTIME_WORKER_THREADS" ;;
        blocking) echo "RUNTIME_MAX_BLOCKING_THREADS" ;;
        stack)    echo "RUNTIME_STACK_SIZE_KB" ;;
        timeout)  echo "EXECUTOR_TIMEOUT_MS" ;;
        depth)    echo "EXECUTOR_MAX_DEPTH" ;;
        lock)     echo "ROW_LOCK_TIMEOUT_MS" ;;
        maxrows)  echo "MAX_RESULT_ROWS" ;;
    esac
}

param_comment() {
    case "$1" in
        workers)  echo "Workers: default = num_cpus" ;;
        blocking) echo "Blocking: default = max(num_cpus * 2, 4)" ;;
        stack)    echo "Stack per worker, KB: default = 2048, minimum = 64" ;;
        timeout)  echo "Statement timeout, ms: default = 30000" ;;
        depth)    echo "Subquery nesting limit: default = 10" ;;
        lock)     echo "Row lock timeout, ms: default = 5000" ;;
        maxrows)  echo "ResultSet row cap: default = 1000000" ;;
    esac
}

write_env_files() {
    local best="$1" score="$2"

    {
        echo "# ============================================================================"
        echo "# .env — Lavina Reference Implementation configuration (OPTIMIZED)"
        echo "# ============================================================================"
        echo "# Generated by bench_lavina_optimize.sh v2.2"
        echo "# Hardware: ${HW_CORES} cores, ${HW_MEM_MB} MB, L3=${HW_L3_KB} KB, NUMA=${HW_NUMA}"
        echo "# RNG seed: $RNG_SEED"
        echo "# Score (geomean): $score"
        echo "#"
        echo "# Apply:    cp lavina_opt/best.env .env"
        echo "# Rollback: cp lavina_opt/best_safe.env .env"
        echo "#"
        echo "# Sensitive params = tuned above noise floor on >=majority of workloads."
        echo "# Insensitive params = pinned to production defaults (fold below the"
        echo "#   per-workload noise threshold — benchmark cannot distinguish their"
        echo "#   grid values, e.g. timeout never fires because all queries <100 ms)."
        echo ""
        echo "# ---- Runtime (tokio) ----"
        local pname val comment tag
        for pname in workers blocking stack; do
            if [[ "${PARAM_SENSITIVE[$pname]:-0}" == "1" ]]; then
                val=$(echo "$best" | tr ' ' '\n' | grep "^${pname}=" | cut -d= -f2)
                tag="tuned (sensitive)"
            else
                val="${PARAM_DEFAULT[$pname]}"
                tag="default (insensitive)"
            fi
            comment=$(param_comment "$pname")
            echo "# $comment  [$tag]"
            echo "LAVINA_$(param_to_env_key "$pname")=${val}"
        done
        echo ""
        echo "# ---- Executor ----"
        for pname in timeout depth lock maxrows; do
            if [[ "${PARAM_SENSITIVE[$pname]:-0}" == "1" ]]; then
                val=$(echo "$best" | tr ' ' '\n' | grep "^${pname}=" | cut -d= -f2)
                tag="tuned (sensitive)"
            else
                val="${PARAM_DEFAULT[$pname]}"
                tag="default (insensitive)"
            fi
            comment=$(param_comment "$pname")
            echo "# $comment  [$tag]"
            echo "LAVINA_$(param_to_env_key "$pname")=${val}"
        done
        echo ""
        echo "# ---- Logging ----"
        echo "RUST_LOG=warn"
    } > "$BEST_ENV"

    {
        echo "# ============================================================================"
        echo "# .env — Lavina Reference Implementation configuration (SAFE / DEFAULTS)"
        echo "# ============================================================================"
        echo "# Generated by bench_lavina_optimize.sh v2.2"
        echo "#"
        echo "# This file pins every parameter to its production default."
        echo "# Use it to roll back from best.env, or as the baseline for"
        echo "# workloads that differ from the benchmark set."
        echo ""
        echo "# ---- Runtime (tokio) ----"
        local pname
        for pname in workers blocking stack; do
            echo "# $(param_comment "$pname")"
            echo "LAVINA_$(param_to_env_key "$pname")=${PARAM_DEFAULT[$pname]}"
        done
        echo ""
        echo "# ---- Executor ----"
        for pname in timeout depth lock maxrows; do
            echo "# $(param_comment "$pname")"
            echo "LAVINA_$(param_to_env_key "$pname")=${PARAM_DEFAULT[$pname]}"
        done
        echo ""
        echo "# ---- Logging ----"
        echo "RUST_LOG=warn"
    } > "$BEST_SAFE_ENV"
}

write_final_report() {
    pareto_front > "$PARETO_TSV"
    significance_test

    local best best_score
    best=$(head -1 "$PARETO_TSV" | cut -f3)
    best_score=$(head -1 "$PARETO_TSV" | cut -f1)
    if [[ -z "$best" ]]; then
        best=$(default_config_string)
        best_score="0"
    fi

    {
        echo "# Lavina Parameter Optimization — Final Report (v2.2)"
        echo ""
        echo "**Generated:** $(date -u +%Y-%m-%dT%H:%M:%SZ)  "
        echo "**RNG seed:** $RNG_SEED  "
        echo "**Hardware:** ${HW_CORES} cores, ${HW_MEM_MB} MB, L3=${HW_L3_KB} KB, NUMA=${HW_NUMA}  "
        echo "**N explore/validate:** $N_EXPLORE / $N_VALIDATE  "
        echo "**Iterations:** $ITER × $SAMPLES_PER_ITER configs  "
        echo "**Probe repeats per workload:** ${PROBE_REPEATS}  "
        echo ""
        echo "## Sensitivity report (noise-aware)"
        echo ""
        echo "Effective threshold per workload = max(${SENS_THRESHOLD_PCT}%, 3×CV_w + 5%)."
        echo "A param is sensitive only if fold > threshold on ≥majority of workloads."
        echo ""
        echo "| param | min → max | max fold | sig. workloads | sensitive |"
        echo "|-------|-----------|----------|----------------|-----------|"
        awk -F'\t' 'NR>1 {printf "| %s | %s → %s | %s%% | %s/%s | %s |\n", $1, $2, $3, $4, $5, $6, ($7==1?"yes":"no")}' "$SENS_TSV"
        echo ""
        if (( ${#SENSITIVE_PARAMS[@]} == 0 )); then
            echo "**Note:** all params were insensitive above the effective threshold."
            echo "best.env therefore contains production defaults (identical to best_safe.env)."
            echo ""
        else
            echo "Sensitive params (tuned in best.env): \`${SENSITIVE_PARAMS[*]}\`."
            echo "Insensitive params are pinned to production defaults — the benchmark"
            echo "cannot distinguish their grid values, so no evidence supports changing them."
            echo ""
        fi
        echo "## Best configuration"
        echo ""
        echo '```'
        echo "$best"
        echo '```'
        echo ""
        echo "### Complexity class per workload"
        echo ""
        echo "| workload | class |"
        echo "|----------|-------|"
        local w cls
        for w in "${WORKLOADS[@]}"; do
            cls=$(complexity_fit "$best" "$w")
            echo "| $w | $cls |"
        done
        echo ""
        echo "### Statistical significance (bootstrap CI overlap)"
        echo ""
        echo "| config | median | ci_lo | ci_hi | tied_with_top1 |"
        echo "|--------|--------|-------|-------|----------------|"
        awk -F'\t' 'NR>1 {printf "| `%s` | %s | %s | %s | %s |\n", $1, $2, $3, $4, $5}' "$SIG_TSV"
        echo ""
        echo "_If top-2 has tied_with_top1=yes, they are statistically indistinguishable —"
        echo "prefer the one with more conservative parameter values._"
        echo ""
        echo "## Pareto front (top-10 by score, with usefulness)"
        echo ""
        echo '**usefulness** = min over workloads of (config_score / best_score_for_that_workload).'
        echo "Values near 1.0 mean the config competes on every workload."
        echo "Values near 0.0 mean the config Pareto-dominates only on one metric"
        echo "while collapsing on others — filtered out below 0.10."
        echo ""
        head -10 "$PARETO_TSV" | awk -F'\t' 'BEGIN{print "| score | usefulness | config |"; print "|-------|------------|--------|"} {printf "| %s | %s | `%s` |\n", $1, $2, $3}'
        echo ""
        echo "## Reproducibility"
        echo ""
        echo "- Data: \`$RUNS_TSV\`"
        echo "- Probe: \`$PROBE_TSV\`"
        echo "- Pareto: \`$PARETO_TSV\`"
        echo "- Sensitivity: \`$SENS_TSV\`"
        echo "- Significance: \`$SIG_TSV\`"
        echo "- Hardware: \`$HW_TSV\`"
        echo "- Re-run: \`RNG_SEED=$RNG_SEED ./bench_lavina_optimize.sh\`"
        echo ""
        echo "## Output files"
        echo ""
        echo "- \`best.env\` — sensitives tuned, insensitives at default. Copy to \`.env\`."
        echo "- \`best_safe.env\` — full defaults. Copy to \`.env\` to rollback."
    } > "$REPORT_MD"

    write_env_files "$best" "$best_score"
    echo ""
    echo "✓ Report:       $REPORT_MD"
    echo "✓ Best env:     $BEST_ENV   (cp $BEST_ENV .env)"
    echo "✓ Safe env:     $BEST_SAFE_ENV   (rollback)"
    echo "✓ Sensitivity:  $SENS_TSV"
    echo "✓ Pareto:       $PARETO_TSV"
    echo "✓ Significance: $SIG_TSV"
}

# ═══════════════════════════════════════════════════════════════════════════════
# §9 MAIN
# ═══════════════════════════════════════════════════════════════════════════════
config_seen() { grep -qF "$1" "$RUNS_TSV" 2>/dev/null; }

time_budget_exceeded() {
    local now
    now=$(date +%s)
    (( now - START_TS >= TIME_BUDGET_SECS ))
}

main() {
    [[ -x "$LAVINA_BIN" ]] || { echo "ERROR: $LAVINA_BIN not built" >&2; exit 1; }
    command -v /usr/bin/time >/dev/null || { echo "ERROR: /usr/bin/time missing" >&2; exit 1; }

    build_param_specs

    printf "iter\tcounter\tstrategy\thash\tconfig\tworkload\twall_ms\tcpu_ms\trss_mb\tverdict\tn_rows\n" > "$RUNS_TSV"

    {
        echo "═══ Lavina optimizer v2.2 (noise-aware sensitivity) ═══"
        echo "  binary:        $LAVINA_BIN"
        echo "  cores:         $HW_CORES"
        echo "  mem:           $HW_MEM_MB MB"
        echo "  L3 cache:      $HW_L3_KB KB"
        echo "  NUMA nodes:    $HW_NUMA"
        echo "  kernel:        $HW_KERNEL ($HW_ARCH)"
        echo "  time budget:   ${TIME_BUDGET_SECS}s"
        echo "  sens threshold:${SENS_THRESHOLD_PCT}%  (per-workload; raised by noise)"
        echo "  probe repeats: $PROBE_REPEATS  (per workload in probe)"
        echo "  sens majority: $SENS_MAJORITY  (1=require majority of workloads)"
        echo "  iterations:    $ITER × $SAMPLES_PER_ITER"
        echo "  N explore:     $N_EXPLORE"
        echo "  N validate:    $N_VALIDATE"
        echo "  RNG seed:      $RNG_SEED"
        echo "════════════════════════════════════════════════════════"
    }

    echo ""
    echo "─── Phase 0: sensitivity probe ───"
    probe_sensitivity
    build_active_specs

    if (( PROBE_ONLY == 1 )); then
        echo ""
        echo "PROBE_ONLY=1 — exiting after sensitivity report."
        echo "  → $SENS_TSV"
        exit 0
    fi

    # Count active grid size
    local grid_size=1 spec vals_csv nv
    for spec in "${PARAM_SPECS_ACTIVE[@]}"; do
        vals_csv="${spec#*:}"
        nv=$(awk -F, '{print NF}' <<<"$vals_csv")
        grid_size=$(( grid_size * nv ))
    done
    echo "  active grid size: $grid_size unique config(s)"

    if (( grid_size <= SAMPLES_PER_ITER )); then
        echo ""
        echo "═══ active grid has $grid_size config(s) ≤ SAMPLES_PER_ITER=$SAMPLES_PER_ITER ═══"
        echo "═══ exhaustive measurement at N_EXPLORE=$N_EXPLORE, then validate top-$TOP_K_VALIDATE at N=$N_VALIDATE ═══"

        RANDOM=$RNG_SEED
        ITER_COUNTER=0
        prepare_workloads "$N_EXPLORE"

        local -a all_cfgs=()
        mapfile -t all_cfgs < <(cartesian_product)
        local c w

        echo ""
        echo "─── exhaustive measurement at N=$N_EXPLORE ───"
        for c in "${all_cfgs[@]}"; do
            [[ -z "$c" ]] && continue
            is_feasible "$c" || { echo "  [Logic] reject: $c"; continue; }
            ITER_COUNTER=$((ITER_COUNTER + 1))
            for w in "${WORKLOADS[@]}"; do
                measure_config_workload 1 "exhaustive" "$c" "$w" "$N_EXPLORE"
            done
            echo "  measured #$ITER_COUNTER: $c"
        done

        echo ""
        echo "─── validation (top-$TOP_K_VALIDATE at N=$N_VALIDATE) ───"
        prepare_workloads "$N_VALIDATE"
        pareto_front > "$PARETO_TSV"
        local -a top=()
        mapfile -t top < <(head -"$TOP_K_VALIDATE" "$PARETO_TSV" | cut -f3)
        for c in "${top[@]}"; do
            [[ -z "$c" ]] && continue
            ITER_COUNTER=$((ITER_COUNTER + 1))
            for w in "${WORKLOADS[@]}"; do
                measure_config_workload 2 "validate" "$c" "$w" "$N_VALIDATE"
            done
            echo "  validated: $c"
        done

        write_final_report
        exit 0
    fi

    # Iterative exploration
    RANDOM=$RNG_SEED
    ITER_COUNTER=0
    local iter

    for ((iter=1; iter<=ITER; iter++)); do
        if time_budget_exceeded; then
            echo ""
            echo "═══ time budget exceeded — stopping exploration at iter $iter/$ITER ═══"
            break
        fi

        echo ""
        echo "─── Iteration $iter/$ITER ───"
        prepare_workloads "$N_EXPLORE"

        local -a configs=()
        if (( iter == 1 )); then
            mapfile -t configs < <(lhs_sample "$SAMPLES_PER_ITER")
            echo "  [LHS] $SAMPLES_PER_ITER configs"
        else
            local n_bo=$(( SAMPLES_PER_ITER * 3 / 10 ))
            local n_sa=$(( SAMPLES_PER_ITER * 3 / 10 ))
            local n_div=$(( SAMPLES_PER_ITER - n_bo - n_sa ))
            (( n_bo  < 1 )) && n_bo=1
            (( n_sa  < 1 )) && n_sa=1
            (( n_div < 1 )) && n_div=1
            local -a bo=() sa=() div=()
            mapfile -t bo  < <(bo_sample "$n_bo")
            mapfile -t sa  < <(sa_sample "$n_sa")
            mapfile -t div < <(hamming_robust "$n_div")
            configs=("${bo[@]}" "${sa[@]}" "${div[@]}")
            echo "  [BO-ens] ${#bo[@]} | [SA] ${#sa[@]} | [Hamming] ${#div[@]}"
        fi

        local -a feasible=()
        for c in "${configs[@]}"; do
            [[ -z "$c" ]] && continue
            is_feasible "$c" && feasible+=("$c") || echo "  [Logic] reject: $c"
        done

        local -a novel=()
        for c in "${feasible[@]}"; do
            config_seen "$c" || novel+=("$c")
        done
        echo "  [feasible=${#feasible[@]}, novel=${#novel[@]}]"

        for c in "${novel[@]}"; do
            ITER_COUNTER=$((ITER_COUNTER + 1))
            for w in "${WORKLOADS[@]}"; do
                measure_config_workload "$iter" "sample" "$c" "$w" "$N_EXPLORE"
            done
            echo "  measured #$ITER_COUNTER"
        done

        if (( FAST_MODE == 0 )); then
            run_analysis_decorative "$iter"
        fi
    done

    # Validation
    echo ""
    echo "─── Validation (N=$N_VALIDATE) ───"
    prepare_workloads "$N_VALIDATE"
    pareto_front > "$PARETO_TSV"
    local -a top=()
    mapfile -t top < <(head -"$TOP_K_VALIDATE" "$PARETO_TSV" | cut -f3)
    local c w
    for c in "${top[@]}"; do
        [[ -z "$c" ]] && continue
        ITER_COUNTER=$((ITER_COUNTER + 1))
        for w in "${WORKLOADS[@]}"; do
            measure_config_workload $((ITER+1)) "validate" "$c" "$w" "$N_VALIDATE"
        done
        echo "  validated: $c"
    done

    write_final_report
}

main "$@"
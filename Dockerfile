# syntax=docker/dockerfile:1
# ══════════════════════════════════════════════════════════════
#  LAVINA — embedded SQL engine in safe Rust
#  0 unsafe blocks · 0 C dependencies
#  © 2026 KVANTT LLC · www.lavinadb.com
# ══════════════════════════════════════════════════════════════

# ─── Stage 1: builder ────────────────────────────────────────
FROM rust:1-slim AS builder

WORKDIR /build

# Полные исходники сразу (без кэш-заглушки, чтобы бинарник был настоящий)
COPY Cargo.toml Cargo.lock ./
COPY src/ ./src/
RUN cargo build --release

# Проверка, что бинарник рабочий
RUN ./target/release/lavina --version

# ─── Stage 2: runtime ────────────────────────────────────────
FROM debian:bookworm-slim

LABEL org.opencontainers.image.title="LAVINA" \
      org.opencontainers.image.description="Embedded SQL engine written entirely in safe Rust (0 unsafe, 0 C dependencies)" \
      org.opencontainers.image.version="0.8.0" \
      org.opencontainers.image.vendor="KVANTT LLC" \
      org.opencontainers.image.authors="Puzanov Andrey Anatolyevich <cp@lavinadb.com>" \
      org.opencontainers.image.url="https://www.lavinadb.com" \
      org.opencontainers.image.source="https://github.com/puzanov-7/lavinadb" \
      org.opencontainers.image.licenses="Proprietary"

# Минимальный runtime
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && useradd -r -u 1000 -m -s /usr/sbin/nologin lavina

WORKDIR /app

# Бинарник + документация + лицензия
COPY --from=builder /build/target/release/lavina /usr/local/bin/lavina
COPY LICENSE README.md README.en.md ./
COPY docs/ ./docs/

USER lavina

# Переменные окружения (можно переопределить)
ENV LAVINA_MAX_RESULT_ROWS=1000000 \
    LAVINA_EXECUTOR_TIMEOUT_MS=30000 \
    LAVINA_EXECUTOR_MAX_DEPTH=10 \
    LAVINA_RUNTIME_WORKER_THREADS=4 \
    RUST_LOG=info

# Бинарник LAVINA — REPL через stdin
ENTRYPOINT ["/usr/local/bin/lavina"]

# Проверка работоспособности
HEALTHCHECK --interval=30s --timeout=5s --start-period=3s --retries=3 \
    CMD /bin/sh -c 'echo "SELECT 1;" | /usr/local/bin/lavina 2>/dev/null | grep -q "1" || exit 1'

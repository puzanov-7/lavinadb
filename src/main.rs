use std::io::Write;
use std::sync::Arc;

use anyhow::{Context, Result};
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::signal;
use tokio::sync::watch;
use tracing::{debug, info};
use tracing_subscriber::{fmt, prelude::*, EnvFilter};

use lavina::config::LavinaConfig;
use lavina::database::{Database, Session};
use lavina::sql::{Parser, Value};

const FALLBACK_LOG_FILTER: &str = "info,lavina=debug";
const ENV_LOAD_DOTENV: &str = "LAVINA_LOAD_ENV";
const ENV_WORKER_THREADS: &str = "LAVINA_RUNTIME_WORKER_THREADS";
fn maybe_init_tracing() {
    if std::env::var_os("RUST_LOG").is_none() {
        return;
    }
    let filter = EnvFilter::try_from_default_env()
        .unwrap_or_else(|_| EnvFilter::new(FALLBACK_LOG_FILTER));
    tracing_subscriber::registry()
        .with(filter)
        .with(fmt::layer().with_target(true))
        .init();
}
fn maybe_load_dotenv() {
    if std::env::var_os(ENV_LOAD_DOTENV).is_some() {
        let _ = dotenvy::dotenv();
    }
}

fn print_help(program: &str) {
    println!("Lavina Core v{}", lavina::VERSION);
    println!();
    println!("USAGE:");
    println!("  {} [OPTIONS]", program);
    println!();
    println!("OPTIONS:");
    println!("  -h, --help       Print this help and exit");
    println!("  -V, --version    Print version and exit");
    println!();
    println!("ENVIRONMENT:");
    println!("  LAVINA_MAX_RESULT_ROWS             ResultSet size limit (default: 1000000)");
    println!("  LAVINA_EXECUTOR_TIMEOUT_MS         Statement timeout (default: 30000)");
    println!("  LAVINA_EXECUTOR_MAX_DEPTH          Subquery nesting limit (default: 10)");
    println!("  LAVINA_RUNTIME_WORKER_THREADS      Tokio workers; >1 switches to multi-thread runtime");
    println!("  LAVINA_RUNTIME_STACK_SIZE_KB       Tokio stack size (default: 2048)");
    println!("  LAVINA_LOAD_ENV                    Load .env file (default: off)");
    println!("  RUST_LOG                           Logging filter (default: off)");
    println!();
    println!("LIMITS:");
    println!("  In-memory only — no durability, process crash = data loss.");
    println!("  No MVCC — concurrent writes serialize on a global lock.");
    println!();
    println!("REPL:");
    println!("  Enter SQL statements terminated by ';'. Type \\q to exit.");
}

#[cfg(unix)]
fn stdin_is_terminal() -> bool {
    // Проверяем, является ли stdin терминалом через std::io::IsTerminal
    // (без низкоуровневых вызовов — только std API)
    use std::io::IsTerminal;
    std::io::stdin().is_terminal()
}

#[cfg(not(unix))]
fn stdin_is_terminal() -> bool {
    false
}

fn main() -> Result<()> {
    maybe_load_dotenv();
    let args: Vec<String> = std::env::args().collect();
    let program = args.first().cloned().unwrap_or_else(|| "lavina".to_string());

    if args.iter().any(|a| a == "--help" || a == "-h") {
        print_help(&program);
        return Ok(());
    }
    if args.iter().any(|a| a == "--version" || a == "-V") {
        println!("lavina {}", lavina::VERSION);
        return Ok(());
    }

    maybe_init_tracing();

    let cfg = LavinaConfig::from_env();
    if let Err(e) = cfg.validate() {
        eprintln!("lavina: invalid LavinaConfig: {}", e);
        return Err(anyhow::anyhow!("config validation failed: {}", e));
    }
    let explicit_workers: Option<usize> = std::env::var(ENV_WORKER_THREADS)
        .ok()
        .and_then(|s| s.trim().parse::<usize>().ok());

    let runtime = match explicit_workers {
        Some(n) if n > 1 => tokio::runtime::Builder::new_multi_thread()
            .worker_threads(n)
            .max_blocking_threads(cfg.runtime_max_blocking_threads)
            .thread_stack_size(cfg.runtime_stack_size_bytes)
            .thread_name("lavina-worker")
            .enable_all()
            .build()
            .map_err(|e| anyhow::anyhow!("failed to build tokio runtime: {}", e))?,
        _ => tokio::runtime::Builder::new_current_thread()
            .max_blocking_threads(cfg.runtime_max_blocking_threads)
            .thread_stack_size(cfg.runtime_stack_size_bytes)
            .thread_name("lavina-main")
            .enable_all()
            .build()
            .map_err(|e| anyhow::anyhow!("failed to build tokio runtime: {}", e))?,
    };

    runtime.block_on(async_main(cfg))
}

async fn async_main(cfg: LavinaConfig) -> Result<()> {
    info!(
        "Lavina Core v{} starting ({} blocking thread(s), {} KB stack)",
        lavina::VERSION,
        cfg.runtime_max_blocking_threads,
        cfg.runtime_stack_size_bytes / 1024,
    );

    info!(
        "Config: max_result_rows={}, executor_timeout_ms={}, executor_max_depth={}",
        cfg.max_result_rows,
        cfg.executor_timeout_ms,
        cfg.executor_max_depth,
    );

    let db = Arc::new(
        Database::open_in_memory()
            .await
            .context("Database::open_in_memory() failed")?,
    );

    info!("Database opened (in-memory)");

    let (repl_shutdown_tx, mut repl_shutdown_rx) = watch::channel::<bool>(false);
    let signal_task = tokio::spawn(async move {
        wait_for_shutdown_signal().await;
        let _ = repl_shutdown_tx.send(true);
        info!("Shutdown signal delivered");
    });

    let session: Session = db.session();
    let interactive = stdin_is_terminal();

    info!(
        "REPL starting (interactive={}). Type SQL terminated by ';'. \\q to quit.",
        interactive,
    );

    run_repl(&session, &mut repl_shutdown_rx, interactive).await;

    info!("Shutting down...");

    if let Err(e) = session.close().await {
        eprintln!("lavina: session close failed: {}", e);
    } else {
        debug!("Session closed");
    }

    if let Err(e) = db.shutdown().await {
        eprintln!("lavina: db shutdown failed: {}", e);
    }

    signal_task.abort();
    let _ = signal_task.await;

    info!("Lavina stopped cleanly");
    Ok(())
}

async fn run_repl(
    session: &Session,
    shutdown_rx: &mut watch::Receiver<bool>,
    interactive: bool,
) {
    let stdin = tokio::io::stdin();
    let mut reader = BufReader::new(stdin).lines();

    loop {
        if interactive {
            eprint!("lavina> ");
            std::io::stderr().flush().ok();
        }

        tokio::select! {
            line_result = reader.next_line() => {
                match line_result {
                    Ok(Some(line)) => {
                        let trimmed = line.trim();
                        if trimmed.is_empty() {
                            continue;
                        }

                        if matches!(
                            trimmed,
                            "\\q" | "\\quit" | "exit" | "quit" | "\\exit"
                        ) {
                            info!("REPL: exit requested");
                            break;
                        }

                        execute_repl_line(session, trimmed).await;
                    }
                    Ok(None) => {
                        info!("REPL: EOF on stdin");
                        break;
                    }
                    Err(e) => {
                        eprintln!("lavina: REPL read error: {}", e);
                        break;
                    }
                }
            }
            _ = shutdown_rx.changed() => {
                if *shutdown_rx.borrow() || shutdown_rx.has_changed().is_err() {
                    info!("REPL: shutdown signal received");
                    break;
                }
            }
        }
    }
}

async fn execute_repl_line(session: &Session, sql: &str) {
    let mut parser = Parser::new(sql);
    let stmts = match parser.parse_statements() {
        Ok(v) => v,
        Err(e) => {
            eprintln!("Parse error: {}", e);
            return;
        }
    };

    if stmts.is_empty() {
        return;
    }

    for stmt in stmts {
        match session.execute_statement(&stmt).await {
            Ok(rows) => {
                print_result_set(&rows);
            }
            Err(e) => {
                eprintln!("Execution error: {}", e);
                break;
            }
        }
    }
}

fn print_result_set(rows: &[Vec<Value>]) {
    if rows.is_empty() {
        println!("(0 rows)");
        return;
    }

    let n_cols = rows.iter().map(|r| r.len()).max().unwrap_or(0);
    for row in rows {
        let mut buf = String::with_capacity(128);
        for i in 0..n_cols {
            if i > 0 {
                buf.push_str(" | ");
            }
            match row.get(i) {
                Some(v) => buf.push_str(&v.to_string()),
                None => buf.push_str("NULL"),
            }
        }
        println!("{}", buf);
    }
    println!("({} rows)", rows.len());
}

async fn wait_for_shutdown_signal() {
    #[cfg(unix)]
    {
        use signal::unix::{signal, SignalKind};
        let mut sigint = signal(SignalKind::interrupt()).ok();
        let mut sigterm = signal(SignalKind::terminate()).ok();

        if sigint.is_none() && sigterm.is_none() {
            eprintln!(
                "lavina: cannot install SIGINT or SIGTERM handler; \
                 process will not respond to shutdown signals. \
                 REPL continues; use \\q to exit."
            );
            std::future::pending::<()>().await;
            return;
        }

        tokio::select! {
            _ = async {
                if let Some(ref mut s) = sigint {
                    s.recv().await;
                } else {
                    std::future::pending::<()>().await;
                }
            } => info!("SIGINT received"),
            _ = async {
                if let Some(ref mut s) = sigterm {
                    s.recv().await;
                } else {
                    std::future::pending::<()>().await;
                }
            } => info!("SIGTERM received"),
        }
    }

    #[cfg(not(unix))]
    {
        if let Err(e) = signal::ctrl_c().await {
            eprintln!(
                "lavina: cannot install Ctrl-C handler: {}; \
                 process will not respond to shutdown signals. \
                 REPL continues; use \\q to exit.",
                e
            );
            std::future::pending::<()>().await;
            return;
        }
        info!("Ctrl-C received");
    }
}
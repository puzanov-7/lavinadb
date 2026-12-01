use std::env;

use tracing::{info, warn};

pub const DEFAULT_EXECUTOR_TIMEOUT_MS: u64 = 30_000;
pub const DEFAULT_EXECUTOR_MAX_DEPTH: usize = 10;
pub const DEFAULT_ROW_LOCK_TIMEOUT_MS: u64 = 5_000;
pub const DEFAULT_MAX_RESULT_ROWS: usize = 1_000_000;
pub const DEFAULT_RUNTIME_STACK_SIZE_KB: usize = 2048;
pub const MIN_RUNTIME_STACK_SIZE_KB: usize = 64;

pub const ENV_MAX_RESULT_ROWS: &str = "LAVINA_MAX_RESULT_ROWS";

#[derive(Debug, Clone)]
pub struct LavinaConfig {
    pub executor_timeout_ms: u64,
    pub executor_max_depth: usize,
    pub row_lock_timeout_ms: u64,
    pub max_result_rows: usize,

    pub runtime_worker_threads: usize,
    pub runtime_max_blocking_threads: usize,
    pub runtime_stack_size_bytes: usize,
}

impl Default for LavinaConfig {
    fn default() -> Self {
        let nc = num_cpus::get().max(1);
        Self {
            executor_timeout_ms: DEFAULT_EXECUTOR_TIMEOUT_MS,
            executor_max_depth: DEFAULT_EXECUTOR_MAX_DEPTH,
            row_lock_timeout_ms: DEFAULT_ROW_LOCK_TIMEOUT_MS,
            max_result_rows: DEFAULT_MAX_RESULT_ROWS,
            runtime_worker_threads: nc,
            runtime_max_blocking_threads: (nc * 2).max(4),
            runtime_stack_size_bytes: DEFAULT_RUNTIME_STACK_SIZE_KB * 1024,
        }
    }
}

impl LavinaConfig {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn from_env() -> Self {
        let mut cfg = Self::default();

        if let Some(v) = read_env_u64("LAVINA_EXECUTOR_TIMEOUT_MS") {
            if v > 0 {
                cfg.executor_timeout_ms = v;
            } else {
                warn!(
                    "env LAVINA_EXECUTOR_TIMEOUT_MS=0 invalid, using default {}",
                    DEFAULT_EXECUTOR_TIMEOUT_MS
                );
            }
        }
        if let Some(v) = read_env_usize("LAVINA_EXECUTOR_MAX_DEPTH") {
            if v > 0 {
                cfg.executor_max_depth = v;
            } else {
                warn!(
                    "env LAVINA_EXECUTOR_MAX_DEPTH=0 invalid, using default {}",
                    DEFAULT_EXECUTOR_MAX_DEPTH
                );
            }
        }
        if let Some(v) = read_env_u64("LAVINA_ROW_LOCK_TIMEOUT_MS") {
            if v > 0 {
                cfg.row_lock_timeout_ms = v;
            } else {
                warn!(
                    "env LAVINA_ROW_LOCK_TIMEOUT_MS=0 invalid, using default {}",
                    DEFAULT_ROW_LOCK_TIMEOUT_MS
                );
            }
        }
        if let Some(v) = read_env_usize(ENV_MAX_RESULT_ROWS) {
            if v > 0 {
                cfg.max_result_rows = v;
            } else {
                warn!(
                    "env {}={} invalid, using default {}",
                    ENV_MAX_RESULT_ROWS, v, DEFAULT_MAX_RESULT_ROWS
                );
            }
        }

        if let Some(v) = read_env_usize("LAVINA_RUNTIME_WORKER_THREADS") {
            if v > 0 {
                cfg.runtime_worker_threads = v;
            } else {
                warn!("env LAVINA_RUNTIME_WORKER_THREADS=0 invalid, auto-tuned");
            }
        }
        if let Some(v) = read_env_usize("LAVINA_RUNTIME_MAX_BLOCKING_THREADS") {
            if v > 0 {
                cfg.runtime_max_blocking_threads = v;
            } else {
                warn!("env LAVINA_RUNTIME_MAX_BLOCKING_THREADS=0 invalid, auto-tuned");
            }
        }
        if let Some(v) = read_env_usize("LAVINA_RUNTIME_STACK_SIZE_KB") {
            if v >= MIN_RUNTIME_STACK_SIZE_KB {
                cfg.runtime_stack_size_bytes = v * 1024;
            } else {
                warn!(
                    "env LAVINA_RUNTIME_STACK_SIZE_KB={} < MIN {}, using default {}",
                    v, MIN_RUNTIME_STACK_SIZE_KB, DEFAULT_RUNTIME_STACK_SIZE_KB
                );
            }
        }

        info!(
            "LavinaConfig: executor_timeout_ms={}, executor_max_depth={}, \
             row_lock_timeout_ms={}, max_result_rows={}, \
             runtime_worker_threads={}, runtime_max_blocking_threads={}, \
             runtime_stack_size={}KB",
            cfg.executor_timeout_ms,
            cfg.executor_max_depth,
            cfg.row_lock_timeout_ms,
            cfg.max_result_rows,
            cfg.runtime_worker_threads,
            cfg.runtime_max_blocking_threads,
            cfg.runtime_stack_size_bytes / 1024,
        );

        cfg
    }

    pub fn with_executor_timeout_ms(mut self, ms: u64) -> Self {
        self.executor_timeout_ms = ms.max(1);
        self
    }

    pub fn with_executor_max_depth(mut self, depth: usize) -> Self {
        self.executor_max_depth = depth.max(1);
        self
    }

    pub fn with_row_lock_timeout_ms(mut self, ms: u64) -> Self {
        self.row_lock_timeout_ms = ms.max(1);
        self
    }

    pub fn with_max_result_rows(mut self, n: usize) -> Self {
        self.max_result_rows = n.max(1);
        self
    }

    pub fn with_runtime_worker_threads(mut self, n: usize) -> Self {
        self.runtime_worker_threads = n.max(1);
        self
    }

    pub fn with_runtime_max_blocking_threads(mut self, n: usize) -> Self {
        self.runtime_max_blocking_threads = n.max(1);
        self
    }

    pub fn with_runtime_stack_size_kb(mut self, kb: usize) -> Self {
        self.runtime_stack_size_bytes = kb.max(MIN_RUNTIME_STACK_SIZE_KB) * 1024;
        self
    }

    pub fn validate(&self) -> Result<(), String> {
        if self.executor_timeout_ms == 0 {
            return Err("executor_timeout_ms must be > 0".to_string());
        }
        if self.executor_max_depth == 0 {
            return Err("executor_max_depth must be > 0".to_string());
        }
        if self.row_lock_timeout_ms == 0 {
            return Err("row_lock_timeout_ms must be > 0".to_string());
        }
        if self.max_result_rows == 0 {
            return Err("max_result_rows must be > 0".to_string());
        }
        if self.runtime_worker_threads == 0 {
            return Err("runtime_worker_threads must be > 0".to_string());
        }
        if self.runtime_max_blocking_threads == 0 {
            return Err("runtime_max_blocking_threads must be > 0".to_string());
        }
        if self.runtime_stack_size_bytes < MIN_RUNTIME_STACK_SIZE_KB * 1024 {
            return Err(format!(
                "runtime_stack_size_bytes ({}) must be >= {} ({}KB)",
                self.runtime_stack_size_bytes,
                MIN_RUNTIME_STACK_SIZE_KB * 1024,
                MIN_RUNTIME_STACK_SIZE_KB,
            ));
        }
        Ok(())
    }
}

fn read_env_string(name: &str) -> Option<String> {
    match env::var(name) {
        Ok(s) => {
            let trimmed = s.trim().to_string();
            if trimmed.is_empty() {
                None
            } else {
                Some(trimmed)
            }
        }
        Err(_) => None,
    }
}

fn read_env_u64(name: &str) -> Option<u64> {
    match read_env_string(name) {
        Some(s) => match s.parse::<u64>() {
            Ok(v) => Some(v),
            Err(e) => {
                warn!("env {}='{}' not u64 ({}), using default", name, s, e);
                None
            }
        },
        None => None,
    }
}

fn read_env_usize(name: &str) -> Option<usize> {
    match read_env_string(name) {
        Some(s) => match s.parse::<usize>() {
            Ok(v) => Some(v),
            Err(e) => {
                warn!("env {}='{}' not usize ({}), using default", name, s, e);
                None
            }
        },
        None => None,
    }
}
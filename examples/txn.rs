//! Транзакции: COMMIT и ROLLBACK / Transactions: COMMIT and ROLLBACK.
//!
//! Запуск / Run:
//!   cargo run --release --example txn
use lavina::Database;

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let db = Database::open_in_memory().await?;
    db.execute("CREATE TABLE t (id INT PRIMARY KEY, v TEXT)").await?;

    // COMMIT
    db.execute("BEGIN").await?;
    db.execute("INSERT INTO t VALUES (1, 'committed')").await?;
    db.execute("COMMIT").await?;

    // ROLLBACK
    db.execute("BEGIN").await?;
    db.execute("INSERT INTO t VALUES (2, 'rolled back')").await?;
    db.execute("ROLLBACK").await?;

    let rows = db.query("SELECT * FROM t ORDER BY id").await?;
    println!("rows after commit+rollback: {}", rows.len());
    for row in &rows {
        println!("{}", row.iter().map(|v| v.to_string()).collect::<Vec<_>>().join(" | "));
    }
    Ok(())
}

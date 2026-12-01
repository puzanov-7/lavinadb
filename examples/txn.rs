//! Транзакции: COMMIT и ROLLBACK.
use lavina::Database;

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let db = Database::open_in_memory()?;
    db.execute("CREATE TABLE t (id INT PRIMARY KEY, v TEXT)").await?;

    db.execute("BEGIN").await?;
    db.execute("INSERT INTO t VALUES (1, 'committed')").await?;
    db.execute("COMMIT").await?;

    db.execute("BEGIN").await?;
    db.execute("INSERT INTO t VALUES (2, 'rolled back')").await?;
    db.execute("ROLLBACK").await?;

    let rows = db.query("SELECT * FROM t ORDER BY id").await?;
    println!("rows after commit+rollback: {rows:?}");
    Ok(())
}

//! CRUD + агрегаты.
use lavina::Database;

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let db = Database::open_in_memory()?;
    db.execute("CREATE TABLE orders (id INT PRIMARY KEY, amount REAL, status TEXT)").await?;

    for i in 1..=10 {
        db.execute(&format!(
            "INSERT INTO orders VALUES ({i}, {}, '{}')",
            i as f64 * 10.5,
            if i % 2 == 0 { "paid" } else { "pending" }
        )).await?;
    }

    db.execute("UPDATE orders SET status = 'paid' WHERE id = 3").await?;
    db.execute("DELETE FROM orders WHERE id = 10").await?;

    let rows = db.query("SELECT status, COUNT(*) AS n, SUM(amount) AS total FROM orders GROUP BY status").await?;
    for row in rows { println!("{row:?}"); }
    Ok(())
}

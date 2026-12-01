//! CRUD + агрегаты / CRUD + aggregates.
//!
//! Запуск / Run:
//!   cargo run --release --example crud
use lavina::Database;

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let db = Database::open_in_memory().await?;
    db.execute("CREATE TABLE orders (id INT PRIMARY KEY, amount REAL, status TEXT)").await?;

    for i in 1..=10 {
        db.execute(&format!(
            "INSERT INTO orders VALUES ({i}, {}, '{}')",
            i as f64 * 10.5,
            if i % 2 == 0 { "paid" } else { "pending" }
        )).await?;
    }

    // UPDATE / DELETE
    db.execute("UPDATE orders SET status = 'paid' WHERE id = 3").await?;
    db.execute("DELETE FROM orders WHERE id = 10").await?;

    // Агрегаты отдельно (MVP: без смешивания с не-агрегатами)
    let total = db.query("SELECT COUNT(*) FROM orders").await?;
    println!("всего заказов: {}", total[0][0]);

    let paid = db.query("SELECT COUNT(*), SUM(amount) FROM orders WHERE status = 'paid'").await?;
    println!("оплачено: {} на сумму {}", paid[0][0], paid[0][1]);

    // Сортировка
    let top = db.query("SELECT id, amount, status FROM orders ORDER BY amount DESC LIMIT 3").await?;
    println!("топ-3 по сумме:");
    for row in &top {
        println!("  {}", row.iter().map(|v| v.to_string()).collect::<Vec<_>>().join(" | "));
    }
    Ok(())
}

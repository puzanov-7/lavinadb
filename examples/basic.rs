//! Простейший пример: открыть БД, создать таблицу, вставить и прочитать.
//! Basic example: open the DB, create a table, insert and read.
//!
//! Запуск / Run:
//!   cargo run --release --example basic
use lavina::Database;

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    // Открываем in-memory базу / Open an in-memory database
    let db = Database::open_in_memory().await?;

    db.execute("CREATE TABLE users (id INT PRIMARY KEY, name TEXT, age INT)").await?;
    db.execute("INSERT INTO users VALUES (1, 'Анна', 34)").await?;
    db.execute("INSERT INTO users VALUES (2, 'Борис', 29)").await?;
    db.execute("INSERT INTO users VALUES (3, 'Вера', 41)").await?;

    let rows = db.query("SELECT name, age FROM users WHERE age > 30 ORDER BY age DESC").await?;
    for row in &rows {
        println!("{}", row.iter().map(|v| v.to_string()).collect::<Vec<_>>().join(" | "));
    }
    Ok(())
}

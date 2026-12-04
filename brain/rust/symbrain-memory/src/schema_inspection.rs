//! Read-only checks of actual columns against the schema shipped by this binary.

use rusqlite::Connection;

/// Reports missing columns, including columns of missing tables, in stable order.
///
/// Expected facts come from the same schema used to initialize the store. The
/// supplied database is only inspected; migration records cannot prove DDL.
///
/// # Errors
/// Returns a SQLite error if the expected schema or actual facts cannot be read.
pub fn missing_required_columns(actual: &Connection) -> Result<Vec<String>, rusqlite::Error> {
    let expected = Connection::open_in_memory()?;
    expected.execute_batch(crate::schema::SCHEMA)?;
    let tables = table_names(&expected)?;
    let actual_tables = table_names(actual)?;
    let mut missing = Vec::new();
    for table in tables {
        let required = columns(&expected, &table)?;
        // PRAGMA table_info also accepts views. A view cannot satisfy the
        // required writable table contract, even with all expected columns.
        let present = if actual_tables.contains(&table) {
            columns(actual, &table)?
        } else {
            Vec::new()
        };
        for column in required {
            if !present.contains(&column) {
                missing.push(format!("{table}.{column}"));
            }
        }
    }
    missing.sort();
    Ok(missing)
}

/// The migration versions a fully migrated store records, in order: exactly the
/// set a fresh [`crate::Store`] writes to `schema_migrations`. Callers that
/// only look at a database (a status check that must not write) compare the
/// versions it records against this instead of opening a scratch store.
#[must_use]
pub fn known_migrations() -> &'static [&'static str] {
    crate::schema::MIGRATIONS
}

fn table_names(connection: &Connection) -> Result<Vec<String>, rusqlite::Error> {
    connection
        .prepare("SELECT name FROM sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name")?
        .query_map([], |row| row.get::<_, String>(0))?
        .collect()
}

fn columns(connection: &Connection, table: &str) -> Result<Vec<String>, rusqlite::Error> {
    // Table identifiers originate exclusively in the binary's own schema.
    let table = table.replace('"', "\"\"");
    connection
        .prepare(&format!("PRAGMA table_info(\"{table}\")"))?
        .query_map([], |row| row.get::<_, String>(1))?
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn detects_missing_ddl_despite_bookkeeping_without_repairing_database() {
        let conn = Connection::open_in_memory().unwrap();
        let mut legacy = crate::schema::SCHEMA.to_owned();
        for declaration in [
            " embedding_binary BLOB,\n",
            " embedding_dim INTEGER NOT NULL DEFAULT 0,\n",
            " embedding_quantization TEXT NOT NULL DEFAULT '',\n",
            " lsh_hash INTEGER NOT NULL DEFAULT 0,\n",
            " consolidated_into_id TEXT REFERENCES memories(id) ON DELETE SET NULL,\n",
        ] {
            assert!(legacy.contains(declaration));
            legacy = legacy.replace(declaration, "");
        }
        conn.execute_batch(&legacy).unwrap();
        for version in crate::schema::MIGRATIONS {
            conn.execute(
                "INSERT INTO schema_migrations(version) VALUES (?)",
                [version],
            )
            .unwrap();
        }
        let before = columns(&conn, "memories").unwrap();
        assert_eq!(
            conn.query_row("PRAGMA quick_check", [], |row| row.get::<_, String>(0))
                .unwrap(),
            "ok"
        );
        let expected = [
            "memories.consolidated_into_id",
            "memories.embedding_binary",
            "memories.embedding_dim",
            "memories.embedding_quantization",
            "memories.lsh_hash",
        ];
        assert_eq!(missing_required_columns(&conn).unwrap(), expected);
        assert_eq!(columns(&conn, "memories").unwrap(), before);
        assert_eq!(missing_required_columns(&conn).unwrap(), expected);
    }

    #[test]
    fn known_migrations_are_what_a_fresh_store_records() {
        let store = crate::Store::open_in_memory().unwrap();
        let recorded: Vec<String> = {
            let conn = store.lock().unwrap();
            conn.prepare("SELECT version FROM schema_migrations ORDER BY version")
                .unwrap()
                .query_map([], |row| row.get(0))
                .unwrap()
                .collect::<Result<_, _>>()
                .unwrap()
        };
        let mut known: Vec<String> = known_migrations().iter().map(ToString::to_string).collect();
        known.sort();
        assert_eq!(recorded, known);
    }

    #[test]
    fn healthy_store_and_missing_table_are_distinguished() {
        let conn = Connection::open_in_memory().unwrap();
        conn.execute_batch(crate::schema::SCHEMA).unwrap();
        assert_eq!(
            missing_required_columns(&conn).unwrap(),
            [] as [std::string::String; 0]
        );
        conn.execute_batch("DROP TABLE schema_migrations").unwrap();
        assert_eq!(
            missing_required_columns(&conn).unwrap(),
            ["schema_migrations.applied_at", "schema_migrations.version"]
        );
        conn.execute_batch(
            "CREATE VIEW schema_migrations AS SELECT '' AS applied_at, '' AS version",
        )
        .unwrap();
        assert_eq!(
            missing_required_columns(&conn).unwrap(),
            ["schema_migrations.applied_at", "schema_migrations.version"]
        );
    }
}

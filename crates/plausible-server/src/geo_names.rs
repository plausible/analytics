//! Region and city names for breakdown rows (`visit:region_name`, `visit:city_name` in CE),
//! from `location_data` (CE's `location` dictionary, seeded by `pl_db::locations`, plus GeoIP
//! names seen at ingestion). Like CE, an unknown region shows its code and an unknown city "N/A".

use pl_db::sqlx::PgPool;
use serde_json::{json, Value};

/// Adds `region_name` / `city_name` next to `region` / `city` in breakdown results.
pub async fn label(pool: &PgPool, prop: &str, results: &mut Value) {
    let (key, name_key, loc_type) = match prop {
        "visit:region" => ("region", "region_name", "subdivision"),
        "visit:city" => ("city", "city_name", "city"),
        _ => return,
    };
    let Some(rows) = results.as_array_mut() else {
        return;
    };
    let codes: Vec<String> = rows
        .iter()
        .filter_map(|r| r.get(key).and_then(Value::as_str).map(String::from))
        .collect();
    if codes.is_empty() {
        return;
    }
    let names: Vec<(String, String)> = pl_db::sqlx::query_as(
        "SELECT id, name FROM location_data WHERE type = $1 AND id = ANY($2)",
    )
    .bind(loc_type)
    .bind(&codes)
    .fetch_all(pool)
    .await
    .unwrap_or_default();
    let names: std::collections::HashMap<String, String> = names.into_iter().collect();
    for r in rows.iter_mut() {
        let code = r.get(key).and_then(Value::as_str).unwrap_or("").to_string();
        let name = match names.get(&code) {
            Some(n) => n.clone(),
            None if key == "city" => "N/A".to_string(),
            None => code.clone(),
        };
        if let Some(o) = r.as_object_mut() {
            o.insert(name_key.into(), json!(name));
            if key == "region" {
                if let Some((cc, _)) = code.split_once('-') {
                    o.insert("country_code".into(), json!(cc));
                }
            }
        }
    }
}

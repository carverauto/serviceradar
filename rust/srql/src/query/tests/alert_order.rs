use super::*;

const SEVERITY_RANK: &str = r#"CASE "alerts"."severity" WHEN 'emergency' THEN 4 WHEN 'critical' THEN 3 WHEN 'warning' THEN 2 WHEN 'info' THEN 1 ELSE 0 END"#;

fn order_of(query: &str) -> String {
    let (sql, _) = alerts::to_sql_and_params(&plan_for(query)).expect(query);
    let (_, order) = sql.split_once(" ORDER BY ").expect(query);
    let (order, _) = order.split_once(" LIMIT ").expect(query);
    order.trim_end().to_string()
}

#[test]
fn severity_sorts_by_rank_as_first_and_as_later_key() {
    for (direction, sql_direction) in [("", "DESC"), (":desc", "DESC"), (":asc", "ASC")] {
        let severity = format!("{SEVERITY_RANK} {sql_direction}");

        assert_eq!(
            order_of(&format!("in:alerts sort:severity{direction}")),
            severity
        );
        assert_eq!(
            order_of(&format!("in:alerts sort:status:desc,severity{direction}")),
            format!(r#""alerts"."status" DESC, {severity}"#)
        );
    }
}

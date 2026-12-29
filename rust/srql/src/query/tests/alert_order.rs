use super::*;

const SEVERITY_RANK: &str = r#"CASE "alerts"."severity" WHEN 'emergency' THEN 4 WHEN 'critical' THEN 3 WHEN 'warning' THEN 2 WHEN 'info' THEN 1 ELSE 0 END"#;

fn order_of(query: &str) -> String {
    let (sql, _) = alerts::to_sql_and_params(&plan_for(query)).expect(query);
    let (_, order) = sql.split_once(" ORDER BY ").expect(query);
    let (order, _) = order.split_once(" LIMIT ").expect(query);
    order.trim_end().to_string()
}

#[hegel::test]
fn alert_rows_project_all_columns_and_keep_uuid_binds_across_pages(tc: hegel::TestCase) {
    use hegel::generators as gs;

    let id = tc.draw(gs::uuids());
    let event = tc.draw(gs::uuids());
    let limit = tc.draw(gs::integers::<i64>().min_value(1).max_value(100));
    let offset = tc.draw(gs::integers::<i64>().min_value(0).max_value(1000));
    let mut plan = plan_for(&format!(
        "in:alerts id:{id} event_id:{event} sort:triggered_at:desc,id:desc limit:{limit}"
    ));
    plan.offset = offset;
    let (sql, params) = alerts::to_sql_and_params(&plan).unwrap();
    let (projection, rest) = sql.split_once(" FROM ").unwrap();

    // Compare to the full schema so a new column cannot silently disappear.
    let mut expected = diesel_sql(&crate::schema::alerts::all_columns).unwrap();
    for name in ["id", "event_id", "service_check_id"] {
        let column = format!(r#""alerts"."{name}""#);
        expected = expected.replace(&column, &format!("CAST({column} AS text) AS {name}"));
    }
    assert_eq!(projection, format!("SELECT {expected}"));
    assert!(!rest.contains("CAST("), "{rest}");
    assert!(matches!(params.as_slice(), [
        BindParam::Uuid(alert_id), BindParam::Uuid(event_id), BindParam::Int(size), BindParam::Int(start)
    ] if alert_id.to_string() == id && event_id.to_string() == event && *size == limit && *start == offset));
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

#[test]
fn resolved_at_sorts_with_empty_values_last() {
    for (sort, expected) in [
        ("resolved_at", r#""alerts"."resolved_at" DESC NULLS LAST"#),
        (
            "resolved_at:asc",
            r#""alerts"."resolved_at" ASC NULLS LAST"#,
        ),
        (
            "status:asc,resolved_at:desc",
            r#""alerts"."status" ASC, "alerts"."resolved_at" DESC NULLS LAST"#,
        ),
    ] {
        assert_eq!(order_of(&format!("in:alerts sort:{sort}")), expected);
    }
}

#[test]
fn resolved_list_breaks_ties_by_id_only_in_its_exact_order() {
    assert_eq!(
        order_of("in:alerts status:resolved sort:resolved_at:desc,triggered_at:desc,id:desc"),
        r#""alerts"."resolved_at" DESC NULLS LAST, "alerts"."triggered_at" DESC, "alerts"."id" DESC"#
    );

    for sort in [
        "resolved_at:desc,id:desc",
        "resolved_at:asc,triggered_at:desc,id:desc",
        "resolved_at:desc,triggered_at:asc,id:desc",
        "resolved_at:desc,triggered_at:desc,id:asc",
        "resolved_at:desc,triggered_at:desc,id:desc,severity:desc",
    ] {
        let order = order_of(&format!("in:alerts sort:{sort}"));
        assert!(!order.contains(r#""alerts"."id""#), "{sort}: {order}");
    }
}

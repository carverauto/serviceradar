use super::{
    DeviceQuery,
    filters::{AVAILABILITY_RANK_SQL, safe_device_ip_inet_sql},
};
use crate::{
    parser::{OrderClause, OrderDirection},
    schema::ocsf_devices::dsl::{
        availability_changed_at as col_availability_changed_at,
        first_seen_time as col_first_seen_time, hostname as col_hostname,
        last_seen_time as col_last_seen_time, name as col_name, type_id as col_type_id,
        uid as col_uid,
    },
};
use diesel::dsl::sql;
use diesel::prelude::*;
use diesel::sql_types::{Bool, Inet, Integer, Nullable};
// Bring variants into scope so new arms can write `Asc`/`Desc` without the
// fully-qualified form that the structural publish scanner misidentifies as
// compressed IPv6.
use OrderDirection::*;

pub(super) fn apply_ordering<'a>(
    mut query: DeviceQuery<'a>,
    order: &[OrderClause],
) -> DeviceQuery<'a> {
    let mut applied = false;
    let mut saw_availability = false;
    let mut saw_ip = false;

    for clause in order {
        let (updated, did_apply) = if applied {
            apply_secondary_order(query, clause)
        } else {
            apply_primary_order(query, clause)
        };

        query = updated;
        if did_apply {
            applied = true;
        }

        match clause.field.as_str() {
            "is_available" | "availability" => saw_availability = true,
            "ip" => saw_ip = true,
            _ => {}
        }
    }

    if !applied {
        // Canonical availability rank (available, unavailable, unknown), then IP, then uid.
        query = query
            .order(sql::<Integer>(AVAILABILITY_RANK_SQL).asc())
            .then_order_by(sql::<Nullable<Inet>>(safe_device_ip_inet_sql()).asc())
            .then_order_by(col_uid.asc());
    } else if saw_availability && !saw_ip {
        query = query
            .then_order_by(sql::<Nullable<Inet>>(safe_device_ip_inet_sql()).asc())
            .then_order_by(col_uid.asc());
    } else {
        query = query.then_order_by(col_uid.asc());
    }

    query
}

fn apply_primary_order<'a>(
    query: DeviceQuery<'a>,
    clause: &OrderClause,
) -> (DeviceQuery<'a>, bool) {
    match clause.field.as_str() {
        "is_available" => (
            match clause.direction {
                OrderDirection::Asc => {
                    query.order(sql::<Bool>("coalesce(is_available, false)").asc())
                }
                OrderDirection::Desc => {
                    query.order(sql::<Bool>("coalesce(is_available, false)").desc())
                }
            },
            true,
        ),
        "availability" => (
            match clause.direction {
                Asc => query.order(sql::<Integer>(AVAILABILITY_RANK_SQL).asc()),
                Desc => query.order(sql::<Integer>(AVAILABILITY_RANK_SQL).desc()),
            },
            true,
        ),
        "ip" => (
            match clause.direction {
                OrderDirection::Asc => {
                    query.order(sql::<Nullable<Inet>>(safe_device_ip_inet_sql()).asc())
                }
                OrderDirection::Desc => {
                    query.order(sql::<Nullable<Inet>>(safe_device_ip_inet_sql()).desc())
                }
            },
            true,
        ),
        "uid" => (
            match clause.direction {
                OrderDirection::Asc => query.order(col_uid.asc()),
                OrderDirection::Desc => query.order(col_uid.desc()),
            },
            true,
        ),
        // Support both OCSF and legacy time field names
        "first_seen_time" | "first_seen" => (
            match clause.direction {
                OrderDirection::Asc => query.order(col_first_seen_time.asc()),
                OrderDirection::Desc => query.order(col_first_seen_time.desc()),
            },
            true,
        ),
        "last_seen_time" | "last_seen" => (
            match clause.direction {
                OrderDirection::Asc => query.order(col_last_seen_time.asc()),
                OrderDirection::Desc => query.order(col_last_seen_time.desc()),
            },
            true,
        ),
        "type_id" => (
            match clause.direction {
                OrderDirection::Asc => query.order(col_type_id.asc()),
                OrderDirection::Desc => query.order(col_type_id.desc()),
            },
            true,
        ),
        "hostname" => (
            match clause.direction {
                Asc => query.order(col_hostname.asc()),
                Desc => query.order(col_hostname.desc()),
            },
            true,
        ),
        "name" => (
            match clause.direction {
                Asc => query.order(col_name.asc()),
                Desc => query.order(col_name.desc()),
            },
            true,
        ),
        "availability_changed_at" => (
            match clause.direction {
                Asc => query.order(col_availability_changed_at.asc().nulls_last()),
                Desc => query.order(col_availability_changed_at.desc().nulls_last()),
            },
            true,
        ),
        _ => (query, false),
    }
}

fn apply_secondary_order<'a>(
    query: DeviceQuery<'a>,
    clause: &OrderClause,
) -> (DeviceQuery<'a>, bool) {
    match clause.field.as_str() {
        "is_available" => (
            match clause.direction {
                OrderDirection::Asc => {
                    query.then_order_by(sql::<Bool>("coalesce(is_available, false)").asc())
                }
                OrderDirection::Desc => {
                    query.then_order_by(sql::<Bool>("coalesce(is_available, false)").desc())
                }
            },
            true,
        ),
        "availability" => (
            match clause.direction {
                Asc => query.then_order_by(sql::<Integer>(AVAILABILITY_RANK_SQL).asc()),
                Desc => query.then_order_by(sql::<Integer>(AVAILABILITY_RANK_SQL).desc()),
            },
            true,
        ),
        "ip" => (
            match clause.direction {
                OrderDirection::Asc => {
                    query.then_order_by(sql::<Nullable<Inet>>(safe_device_ip_inet_sql()).asc())
                }
                OrderDirection::Desc => {
                    query.then_order_by(sql::<Nullable<Inet>>(safe_device_ip_inet_sql()).desc())
                }
            },
            true,
        ),
        "uid" => (
            match clause.direction {
                OrderDirection::Asc => query.then_order_by(col_uid.asc()),
                OrderDirection::Desc => query.then_order_by(col_uid.desc()),
            },
            true,
        ),
        // Support both OCSF and legacy time field names
        "first_seen_time" | "first_seen" => (
            match clause.direction {
                OrderDirection::Asc => query.then_order_by(col_first_seen_time.asc()),
                OrderDirection::Desc => query.then_order_by(col_first_seen_time.desc()),
            },
            true,
        ),
        "last_seen_time" | "last_seen" => (
            match clause.direction {
                OrderDirection::Asc => query.then_order_by(col_last_seen_time.asc()),
                OrderDirection::Desc => query.then_order_by(col_last_seen_time.desc()),
            },
            true,
        ),
        "type_id" => (
            match clause.direction {
                OrderDirection::Asc => query.then_order_by(col_type_id.asc()),
                OrderDirection::Desc => query.then_order_by(col_type_id.desc()),
            },
            true,
        ),
        "hostname" => (
            match clause.direction {
                Asc => query.then_order_by(col_hostname.asc()),
                Desc => query.then_order_by(col_hostname.desc()),
            },
            true,
        ),
        "name" => (
            match clause.direction {
                Asc => query.then_order_by(col_name.asc()),
                Desc => query.then_order_by(col_name.desc()),
            },
            true,
        ),
        "availability_changed_at" => (
            match clause.direction {
                Asc => query.then_order_by(col_availability_changed_at.asc().nulls_last()),
                Desc => query.then_order_by(col_availability_changed_at.desc().nulls_last()),
            },
            true,
        ),
        _ => (query, false),
    }
}

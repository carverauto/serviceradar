//! Diesel schema definitions for CNPG tables used by SRQL.

diesel::table! {
    use diesel::pg::sql_types::Array;
    use diesel::sql_types::*;

    /// OCSF Agent Registry (aligned with OCSF v1.7.0 Agent object)
    ocsf_agents (uid) {
        uid -> Text,
        name -> Nullable<Text>,
        type_id -> Int4,
        #[sql_name = "type"]
        agent_type -> Nullable<Text>,
        version -> Nullable<Text>,
        vendor_name -> Nullable<Text>,
        uid_alt -> Nullable<Text>,
        policies -> Nullable<Jsonb>,
        gateway_id -> Nullable<Text>,
        capabilities -> Nullable<Array<Text>>,
        host -> Nullable<Text>,
        ip -> Nullable<Text>,
        first_seen_time -> Nullable<Timestamptz>,
        last_seen_time -> Nullable<Timestamptz>,
        created_time -> Timestamptz,
        modified_time -> Timestamptz,
        metadata -> Nullable<Jsonb>,
        config_source -> Nullable<Text>,
        desired_version -> Nullable<Text>,
        release_rollout_state -> Nullable<Text>,
        last_update_at -> Nullable<Timestamptz>,
        last_update_error -> Nullable<Text>,
        status -> Text,
        superseded_by -> Nullable<Text>,
        superseded_at -> Nullable<Timestamptz>,
        display_name -> Nullable<Text>,
        description -> Nullable<Text>,
        cert_not_before -> Nullable<Timestamptz>,
        cert_expires_at -> Nullable<Timestamptz>,
        cert_serial -> Nullable<Text>,
        cert_fingerprint_sha256 -> Nullable<Text>,
        cert_renewed_at -> Nullable<Timestamptz>,
    }
}

diesel::table! {
    use diesel::sql_types::*;

    /// Per-agent observed native add-on status (issue 3425). `platform` schema is
    /// resolved at runtime via the Ecto search_path, like ocsf_agents.
    addon_statuses (id) {
        id -> Uuid,
        agent_uid -> Text,
        addon_id -> Text,
        state -> Text,
        active -> Bool,
        degradation_reason -> Nullable<Text>,
        pid -> Nullable<Int4>,
        restart_count -> Int4,
        last_health_at -> Nullable<Timestamptz>,
        version -> Nullable<Text>,
        arch -> Nullable<Text>,
        reported_at -> Timestamptz,
        inserted_at -> Timestamptz,
        updated_at -> Timestamptz,
    }
}

diesel::table! {
    use diesel::pg::sql_types::Array;
    use diesel::sql_types::*;

    endpoint_inventory_scans (id) {
        id -> Uuid,
        device_uid -> Nullable<Text>,
        agent_id -> Text,
        scan_id -> Text,
        collector_name -> Nullable<Text>,
        collector_version -> Nullable<Text>,
        state -> Text,
        coverage_state -> Text,
        package_count -> Int4,
        enabled_sources -> Array<Text>,
        manager_counts -> Jsonb,
        source_summaries -> Array<Jsonb>,
        artifact_count -> Int4,
        current -> Bool,
        last_successful_scan_at -> Nullable<Timestamptz>,
        last_scan_at -> Nullable<Timestamptz>,
        last_changed_scan_at -> Nullable<Timestamptz>,
        ingested_at -> Nullable<Timestamptz>,
        package_set_hash -> Nullable<Text>,
        artifact_hash -> Nullable<Text>,
        hash_algorithm -> Nullable<Text>,
        upload_reason -> Nullable<Text>,
        server_package_set_hash -> Nullable<Text>,
        package_set_hash_mismatch -> Bool,
        unchanged_scan_count -> Int4,
        reconcile_floor_due -> Bool,
        metadata -> Jsonb,
        inserted_at -> Timestamptz,
        updated_at -> Timestamptz,
    }
}

diesel::table! {
    use diesel::pg::sql_types::Array;
    use diesel::sql_types::*;

    endpoint_inventory_packages (id) {
        id -> Uuid,
        scan_ref -> Uuid,
        device_uid -> Nullable<Text>,
        agent_id -> Text,
        name -> Text,
        version -> Nullable<Text>,
        architecture -> Nullable<Text>,
        package_manager -> Text,
        ecosystem -> Nullable<Text>,
        purl -> Nullable<Text>,
        purl_canonical -> Text,
        endpoint_package_ref -> Uuid,
        cpes -> Array<Text>,
        supplier -> Nullable<Text>,
        license -> Nullable<Text>,
        source -> Nullable<Text>,
        evidence -> Jsonb,
        current -> Bool,
        metadata -> Jsonb,
        inserted_at -> Timestamptz,
        updated_at -> Timestamptz,
    }
}

diesel::table! {
    use diesel::pg::sql_types::Array;
    use diesel::sql_types::*;

    endpoint_packages (id) {
        id -> Uuid,
        coordinate_key -> Text,
        purl_canonical -> Nullable<Text>,
        primary_cpe -> Nullable<Text>,
        cpes -> Array<Text>,
        package_manager -> Text,
        name -> Text,
        version -> Nullable<Text>,
        architecture -> Nullable<Text>,
        ecosystem -> Nullable<Text>,
        source_scope -> Text,
        metadata -> Jsonb,
        inserted_at -> Timestamptz,
        updated_at -> Timestamptz,
    }
}

diesel::table! {
    use diesel::pg::sql_types::Array;
    use diesel::sql_types::*;

    /// OCSF Device Inventory (aligned with OCSF v1.7.0 Device object)
    ocsf_devices (uid) {
        // OCSF Core Identity
        uid -> Text,
        type_id -> Int4,
        #[sql_name = "type"]
        device_type -> Nullable<Text>,
        name -> Nullable<Text>,
        hostname -> Nullable<Text>,
        ip -> Nullable<Text>,
        mac -> Nullable<Text>,

        // OCSF Extended Identity
        uid_alt -> Nullable<Text>,
        vendor_name -> Nullable<Text>,
        model -> Nullable<Text>,
        domain -> Nullable<Text>,
        zone -> Nullable<Text>,
        subnet_uid -> Nullable<Text>,
        vlan_uid -> Nullable<Text>,
        region -> Nullable<Text>,

        // OCSF Temporal
        first_seen_time -> Nullable<Timestamptz>,
        last_seen_time -> Nullable<Timestamptz>,
        created_time -> Timestamptz,
        modified_time -> Timestamptz,

        // OCSF Risk and Compliance
        risk_level_id -> Nullable<Int4>,
        risk_level -> Nullable<Text>,
        risk_score -> Nullable<Int4>,
        is_managed -> Nullable<Bool>,
        is_compliant -> Nullable<Bool>,
        is_trusted -> Nullable<Bool>,

        // OCSF Nested Objects (JSONB)
        os -> Nullable<Jsonb>,
        hw_info -> Nullable<Jsonb>,
        network_interfaces -> Nullable<Jsonb>,
        owner -> Nullable<Jsonb>,
        org -> Nullable<Jsonb>,
        groups -> Nullable<Jsonb>,
        agent_list -> Nullable<Jsonb>,

        // ServiceRadar-specific fields
        gateway_id -> Nullable<Text>,
        agent_id -> Nullable<Text>,
        availability_source_agent_id -> Nullable<Text>,
        discovery_sources -> Nullable<Array<Text>>,
        is_available -> Nullable<Bool>,
        // Canonical merged availability (`available | unavailable | unknown`), its
        // provenance and the per-agent summary. `is_available` stays the last decided boolean.
        availability_state -> Text,
        availability_decided_by -> Nullable<Jsonb>,
        availability_changed_at -> Nullable<Timestamp>,
        availability_conflict -> Bool,
        availability_agents -> Nullable<Jsonb>,
        is_active -> Nullable<Bool>,
        tags -> Nullable<Jsonb>,
        metadata -> Nullable<Jsonb>,
        deleted_at -> Nullable<Timestamptz>,
        deleted_by -> Nullable<Text>,
        deleted_reason -> Nullable<Text>,
        // Set while the record is marked `source_retired`: live, holding only retired source
        // ids, and hidden from default device queries until the grace delete.
        source_retired_at -> Nullable<Timestamptz>,
        partition -> Text,
        switch_port_attachment -> Nullable<Jsonb>,
        uptime_seconds -> Nullable<Int8>,
        last_reboot_at -> Nullable<Timestamptz>,
    }
}

diesel::table! {
    use diesel::pg::sql_types::Array;
    use diesel::sql_types::*;

    device_agent_availability (id) {
        id -> Uuid,
        device_uid -> Text,
        agent_id -> Text,
        agent_name -> Nullable<Text>,
        is_available -> Bool,
        checked_at -> Timestamptz,
        response_time_ms -> Nullable<Int8>,
        open_ports -> Array<Int4>,
        sweep_modes_results -> Jsonb,
        sweep_group_id -> Nullable<Uuid>,
        execution_id -> Nullable<Uuid>,
        metadata -> Jsonb,
        inserted_at -> Timestamptz,
        updated_at -> Timestamptz,
    }
}

diesel::table! {
    use diesel::sql_types::*;

    composite_checks (id) {
        id -> Uuid,
        name -> Text,
        slug -> Text,
        description -> Nullable<Text>,
        scope_query -> Text,
        evaluation_interval_seconds -> Int8,
        state -> Text,
        last_evaluated_at -> Nullable<Timestamptz>,
        inserted_at -> Timestamptz,
        updated_at -> Timestamptz,
    }
}

diesel::table! {
    use diesel::sql_types::*;

    device_composite_check_results (id) {
        id -> Uuid,
        device_uid -> Text,
        check_id -> Uuid,
        verdict -> Text,
        status -> Text,
        matched_rule_id -> Nullable<Uuid>,
        inputs -> Jsonb,
        evaluated_at -> Timestamptz,
        changed_at -> Timestamptz,
        inserted_at -> Timestamptz,
        updated_at -> Timestamptz,
    }
}

diesel::joinable!(device_composite_check_results -> composite_checks (check_id));
diesel::allow_tables_to_appear_in_same_query!(device_composite_check_results, composite_checks);

diesel::table! {
    use diesel::pg::sql_types::Array;
    use diesel::sql_types::*;

    declarative_checks (id) {
        id -> Uuid,
        schema_version -> Int8,
        slug -> Text,
        name -> Text,
        description -> Nullable<Text>,
        state -> Text,
        schedule -> Jsonb,
        target_binding -> Jsonb,
        inputs -> Array<Jsonb>,
        credential_slots -> Array<Jsonb>,
        nodes -> Array<Jsonb>,
        edges -> Array<Jsonb>,
        alert_policy -> Jsonb,
        ui_layout -> Nullable<Jsonb>,
        pack_id -> Nullable<Text>,
        pack_version -> Nullable<Text>,
        managed -> Bool,
        template_fingerprint -> Text,
        parameter_overrides -> Jsonb,
        last_evaluated_at -> Nullable<Timestamptz>,
        inserted_at -> Timestamptz,
        updated_at -> Timestamptz,
    }
}

diesel::table! {
    use diesel::sql_types::*;

    declarative_check_instances (id) {
        id -> Uuid,
        check_id -> Uuid,
        target_key -> Text,
        target_kind -> Text,
        device_uid -> Nullable<Text>,
        service_target_id -> Nullable<Text>,
        verdict -> Text,
        status -> Text,
        summary -> Nullable<Text>,
        node_snapshots -> Jsonb,
        evaluated_at -> Timestamptz,
        changed_at -> Timestamptz,
        inserted_at -> Timestamptz,
        updated_at -> Timestamptz,
    }
}

diesel::joinable!(declarative_check_instances -> declarative_checks (check_id));
diesel::allow_tables_to_appear_in_same_query!(declarative_check_instances, declarative_checks);

diesel::table! {
    use diesel::sql_types::*;

    gateways (gateway_id) {
        gateway_id -> Text,
        component_id -> Nullable<Text>,
        registration_source -> Nullable<Text>,
        status -> Nullable<Text>,
        spiffe_identity -> Nullable<Text>,
        first_registered -> Nullable<Timestamptz>,
        first_seen -> Nullable<Timestamptz>,
        last_seen -> Nullable<Timestamptz>,
        metadata -> Nullable<Jsonb>,
        created_by -> Nullable<Text>,
        is_healthy -> Nullable<Bool>,
        agent_count -> Nullable<Int4>,
        checker_count -> Nullable<Int4>,
        updated_at -> Nullable<Timestamptz>,
        partition_id -> Nullable<Uuid>,
    }
}

diesel::table! {
    use diesel::sql_types::*;

    events (event_timestamp, id) {
        event_timestamp -> Timestamptz,
        specversion -> Nullable<Text>,
        id -> Text,
        source -> Nullable<Text>,
        #[sql_name = "type"]
        event_type -> Nullable<Text>,
        datacontenttype -> Nullable<Text>,
        subject -> Nullable<Text>,
        remote_addr -> Nullable<Text>,
        host -> Nullable<Text>,
        level -> Nullable<Int4>,
        severity -> Nullable<Text>,
        short_message -> Nullable<Text>,
        version -> Nullable<Text>,
        raw_data -> Nullable<Text>,
        created_at -> Timestamptz,
    }
}

diesel::table! {
    use diesel::sql_types::*;

    bmp_routing_events (time, id) {
        time -> Timestamptz,
        id -> Uuid,
        event_type -> Text,
        severity_id -> Nullable<Int4>,
        router_id -> Nullable<Text>,
        router_ip -> Nullable<Text>,
        peer_ip -> Nullable<Text>,
        peer_asn -> Nullable<Int8>,
        local_asn -> Nullable<Int8>,
        prefix -> Nullable<Text>,
        message -> Nullable<Text>,
        metadata -> Jsonb,
        raw_data -> Nullable<Text>,
        created_at -> Timestamptz,
    }
}

diesel::table! {
    use diesel::sql_types::*;

    mtr_hops (time, id) {
        time -> Timestamptz,
        id -> Uuid,
        trace_id -> Uuid,
        target_ip -> Nullable<Text>,
        device_id -> Nullable<Text>,
        hop_number -> Int4,
        addr -> Nullable<Text>,
        hostname -> Nullable<Text>,
        ecmp_addrs -> Nullable<Array<Text>>,
        asn -> Nullable<Int4>,
        asn_org -> Nullable<Text>,
        mpls_labels -> Nullable<Jsonb>,
        sent -> Int4,
        received -> Int4,
        loss_pct -> Float8,
        last_us -> Nullable<Int8>,
        avg_us -> Nullable<Int8>,
        min_us -> Nullable<Int8>,
        max_us -> Nullable<Int8>,
        stddev_us -> Nullable<Int8>,
        jitter_us -> Nullable<Int8>,
        jitter_worst_us -> Nullable<Int8>,
        jitter_interarrival_us -> Nullable<Int8>,
        created_at -> Timestamptz,
        reply_time_exceeded -> Nullable<Int4>,
        reply_unreachable -> Nullable<Int4>,
        reply_synack -> Nullable<Int4>,
        reply_rst -> Nullable<Int4>,
    }
}

diesel::table! {
    use diesel::sql_types::*;

    mtr_traces (time, id) {
        time -> Timestamptz,
        id -> Uuid,
        agent_id -> Text,
        gateway_id -> Nullable<Text>,
        check_id -> Nullable<Text>,
        check_name -> Nullable<Text>,
        device_id -> Nullable<Text>,
        target -> Text,
        target_ip -> Text,
        target_reached -> Bool,
        total_hops -> Int4,
        protocol -> Text,
        ip_version -> Int4,
        packet_size -> Nullable<Int4>,
        partition -> Nullable<Text>,
        error -> Nullable<Text>,
        created_at -> Timestamptz,
        tcp_handshake_ttl -> Nullable<Int4>,
        tcp_handshake_attempts -> Nullable<Int4>,
        tcp_syn_sent -> Nullable<Int4>,
        tcp_synack_received -> Nullable<Int4>,
        tcp_rst_received -> Nullable<Int4>,
        tcp_syn_unanswered -> Nullable<Int4>,
        tcp_syn_drop_pct -> Nullable<Float8>,
        tcp_syn_retransmits -> Nullable<Int4>,
        tcp_answered_after_retx -> Nullable<Int4>,
        tcp_ack_mismatch -> Nullable<Int4>,
        tcp_synack_duplicates -> Nullable<Int4>,
        tcp_handshake_rtt_min_us -> Nullable<Int8>,
        tcp_handshake_rtt_avg_us -> Nullable<Int8>,
        tcp_handshake_rtt_max_us -> Nullable<Int8>,
        tcp_server_response_us -> Nullable<Int8>,
    }
}

diesel::table! {
    use diesel::sql_types::*;

    ocsf_events (time, id) {
        time -> Timestamptz,
        id -> Uuid,
        class_uid -> Int4,
        category_uid -> Int4,
        type_uid -> Int4,
        activity_id -> Int4,
        activity_name -> Nullable<Text>,
        severity_id -> Nullable<Int4>,
        severity -> Nullable<Text>,
        message -> Nullable<Text>,
        status_id -> Nullable<Int4>,
        status -> Nullable<Text>,
        status_code -> Nullable<Text>,
        status_detail -> Nullable<Text>,
        metadata -> Jsonb,
        observables -> Jsonb,
        trace_id -> Nullable<Text>,
        span_id -> Nullable<Text>,
        actor -> Jsonb,
        device -> Jsonb,
        src_endpoint -> Jsonb,
        dst_endpoint -> Jsonb,
        log_name -> Nullable<Text>,
        log_provider -> Nullable<Text>,
        log_level -> Nullable<Text>,
        log_version -> Nullable<Text>,
        unmapped -> Jsonb,
        raw_data -> Nullable<Text>,
        created_at -> Timestamptz,
    }
}

diesel::table! {
    use diesel::sql_types::*;

    logs (timestamp, id) {
        timestamp -> Timestamptz,
        observed_timestamp -> Nullable<Timestamptz>,
        id -> Uuid,
        trace_id -> Nullable<Text>,
        span_id -> Nullable<Text>,
        trace_flags -> Nullable<Int4>,
        severity_text -> Nullable<Text>,
        severity_number -> Nullable<Int4>,
        body -> Nullable<Text>,
        event_name -> Nullable<Text>,
        source -> Nullable<Text>,
        service_name -> Nullable<Text>,
        service_version -> Nullable<Text>,
        service_instance -> Nullable<Text>,
        scope_name -> Nullable<Text>,
        scope_version -> Nullable<Text>,
        scope_attributes -> Nullable<Text>,
        attributes -> Nullable<Text>,
        resource_attributes -> Nullable<Text>,
        created_at -> Timestamptz,
        ingest_identity -> Text,
        ingest_agent_id -> Text,
        ingest_partition -> Text,
        source_ip -> Nullable<Text>,
    }
}

diesel::table! {
    use diesel::sql_types::*;

    service_status (timestamp, gateway_id, service_name) {
        timestamp -> Timestamptz,
        gateway_id -> Text,
        agent_id -> Nullable<Text>,
        service_id -> Nullable<Uuid>,
        service_name -> Text,
        service_type -> Nullable<Text>,
        available -> Bool,
        message -> Nullable<Text>,
        details -> Nullable<Text>,
        partition -> Nullable<Text>,
        created_at -> Timestamptz,
    }
}

diesel::table! {
    use diesel::pg::sql_types::Array;
    use diesel::sql_types::*;

    discovered_interfaces (device_id, interface_uid) {
        timestamp -> Timestamptz,
        agent_id -> Nullable<Text>,
        gateway_id -> Nullable<Text>,
        device_ip -> Nullable<Text>,
        device_id -> Nullable<Text>,
        interface_uid -> Text,
        if_index -> Nullable<Int4>,
        if_name -> Nullable<Text>,
        if_descr -> Nullable<Text>,
        if_alias -> Nullable<Text>,
        if_speed -> Nullable<Int8>,
        speed_bps -> Nullable<Int8>,
        mtu -> Nullable<Int4>,
        duplex -> Nullable<Text>,
        if_type -> Nullable<Int4>,
        if_type_name -> Nullable<Text>,
        interface_kind -> Nullable<Text>,
        if_phys_address -> Nullable<Text>,
        ip_addresses -> Nullable<Array<Text>>,
        if_admin_status -> Nullable<Int4>,
        if_oper_status -> Nullable<Int4>,
        oper_status_changed_at -> Nullable<Timestamp>,
        prev_if_oper_status -> Nullable<Int4>,
        last_up_at -> Nullable<Timestamp>,
        classifications -> Nullable<Array<Text>>,
        metadata -> Nullable<Jsonb>,
        available_metrics -> Nullable<Jsonb>,
        created_at -> Timestamptz,
    }
}

diesel::table! {
    use diesel::sql_types::*;

    otel_traces (timestamp, trace_id, span_id) {
        timestamp -> Timestamptz,
        trace_id -> Nullable<Text>,
        span_id -> Text,
        parent_span_id -> Nullable<Text>,
        trace_state -> Nullable<Text>,
        name -> Nullable<Text>,
        kind -> Nullable<Int4>,
        start_time_unix_nano -> Nullable<Int8>,
        end_time_unix_nano -> Nullable<Int8>,
        service_name -> Nullable<Text>,
        service_version -> Nullable<Text>,
        service_instance -> Nullable<Text>,
        service_namespace -> Text,
        deployment_environment -> Text,
        scope_name -> Nullable<Text>,
        scope_version -> Nullable<Text>,
        scope_attributes -> Nullable<Text>,
        status_code -> Nullable<Int4>,
        status_message -> Nullable<Text>,
        attributes -> Nullable<Text>,
        resource_attributes -> Nullable<Text>,
        events -> Nullable<Text>,
        links -> Nullable<Text>,
        dropped_attributes_count -> Int4,
        dropped_events_count -> Int4,
        dropped_links_count -> Int4,
        created_at -> Timestamptz,
        ingest_identity -> Text,
        ingest_agent_id -> Text,
        ingest_partition -> Text,
    }
}

diesel::table! {
    use diesel::sql_types::*;

    otel_metrics (timestamp, span_name, service_name, span_id) {
        timestamp -> Timestamptz,
        trace_id -> Nullable<Text>,
        span_id -> Nullable<Text>,
        service_name -> Nullable<Text>,
        span_name -> Nullable<Text>,
        span_kind -> Nullable<Text>,
        duration_ms -> Nullable<Float8>,
        duration_seconds -> Nullable<Float8>,
        metric_type -> Nullable<Text>,
        http_method -> Nullable<Text>,
        http_route -> Nullable<Text>,
        http_status_code -> Nullable<Text>,
        grpc_service -> Nullable<Text>,
        grpc_method -> Nullable<Text>,
        grpc_status_code -> Nullable<Text>,
        is_slow -> Nullable<Bool>,
        component -> Nullable<Text>,
        level -> Nullable<Text>,
        unit -> Nullable<Text>,
        created_at -> Timestamptz,
        ingest_identity -> Text,
        ingest_agent_id -> Text,
        ingest_partition -> Text,
    }
}

diesel::table! {
    use diesel::sql_types::*;

    otel_metric_points (timestamp, metric_name, service_name, attributes_hash) {
        timestamp -> Timestamptz,
        metric_name -> Text,
        metric_type -> Nullable<Text>,
        unit -> Nullable<Text>,
        temporality -> Nullable<Text>,
        is_monotonic -> Nullable<Bool>,
        service_name -> Text,
        attributes -> Nullable<Text>,
        attributes_hash -> Text,
        value -> Nullable<Float8>,
        count -> Nullable<Int8>,
        sum -> Nullable<Float8>,
        bucket_counts -> Nullable<Text>,
        explicit_bounds -> Nullable<Text>,
        start_time_unix_nano -> Nullable<Int8>,
        scope_name -> Text,
        service_instance_id -> Text,
        created_at -> Timestamptz,
        ingest_identity -> Text,
        ingest_agent_id -> Text,
        ingest_partition -> Text,
    }
}

diesel::table! {
    use diesel::sql_types::*;

    timeseries_metrics (timestamp, gateway_id, series_key) {
        timestamp -> Timestamptz,
        gateway_id -> Text,
        agent_id -> Nullable<Text>,
        series_key -> Text,
        metric_name -> Text,
        metric_type -> Text,
        device_id -> Nullable<Text>,
        value -> Float8,
        unit -> Nullable<Text>,
        tags -> Nullable<Jsonb>,
        partition -> Nullable<Text>,
        scale -> Nullable<Float8>,
        is_delta -> Nullable<Bool>,
        target_device_ip -> Nullable<Text>,
        if_index -> Nullable<Int4>,
        metadata -> Nullable<Jsonb>,
        created_at -> Timestamptz,
    }
}

diesel::table! {
    use diesel::sql_types::*;

    capacity_forecasts (forecasted_at, resource_key, metric_name, horizon_seconds) {
        forecasted_at -> Timestamptz,
        resource_key -> Text,
        resource_type -> Text,
        resource_id -> Text,
        resource_label -> Nullable<Text>,
        metric_class -> Text,
        metric_name -> Text,
        horizon_seconds -> Int8,
        horizon_ends_at -> Timestamptz,
        window_started_at -> Nullable<Timestamptz>,
        window_ended_at -> Nullable<Timestamptz>,
        sample_count -> Int4,
        model -> Text,
        status -> Text,
        skip_reason -> Nullable<Text>,
        current_value -> Nullable<Float8>,
        slope_per_second -> Nullable<Float8>,
        intercept -> Nullable<Float8>,
        projected_value -> Nullable<Float8>,
        projected_exhaustion_at -> Nullable<Timestamptz>,
        exhaustion_threshold -> Nullable<Float8>,
        confidence -> Nullable<Float8>,
        lower_bound -> Nullable<Float8>,
        upper_bound -> Nullable<Float8>,
        metadata -> Jsonb,
        inserted_at -> Timestamptz,
        updated_at -> Timestamptz,
    }
}

diesel::table! {
    use diesel::pg::sql_types::Array;
    use diesel::sql_types::*;

    alerts (id) {
        id -> Uuid,
        title -> Text,
        description -> Nullable<Text>,
        severity -> Text,
        status -> Text,
        source_type -> Nullable<Text>,
        source_id -> Nullable<Text>,
        service_check_id -> Nullable<Uuid>,
        device_uid -> Nullable<Text>,
        agent_uid -> Nullable<Text>,
        event_id -> Nullable<Uuid>,
        event_time -> Nullable<Timestamptz>,
        metric_name -> Nullable<Text>,
        metric_value -> Nullable<Float8>,
        threshold_value -> Nullable<Float8>,
        comparison -> Nullable<Text>,
        triggered_at -> Nullable<Timestamptz>,
        acknowledged_at -> Nullable<Timestamptz>,
        acknowledged_by -> Nullable<Text>,
        resolved_at -> Nullable<Timestamptz>,
        resolved_by -> Nullable<Text>,
        resolution_note -> Nullable<Text>,
        escalated_at -> Nullable<Timestamptz>,
        escalation_level -> Nullable<Int8>,
        escalation_reason -> Nullable<Text>,
        notification_count -> Nullable<Int8>,
        last_notification_at -> Nullable<Timestamptz>,
        suppressed_until -> Nullable<Timestamptz>,
        snooze_until -> Nullable<Timestamptz>,
        metadata -> Nullable<Jsonb>,
        tags -> Nullable<Array<Text>>,
        created_at -> Timestamptz,
        updated_at -> Timestamptz,
    }
}

diesel::table! {
    use diesel::sql_types::*;

    source_fact_disagreements (id) {
        id -> Uuid,
        device_uid -> Text,
        fact_key -> Text,
        status -> Text,
        compare_signature -> Text,
        values -> Jsonb,
        configuration_conflict -> Bool,
        first_detected_at -> Timestamptz,
        last_detected_at -> Timestamptz,
        cleared_at -> Nullable<Timestamptz>,
        dismissed_at -> Nullable<Timestamptz>,
        metadata -> Jsonb,
        inserted_at -> Timestamptz,
        updated_at -> Timestamptz,
    }
}

diesel::table! {
    use diesel::sql_types::*;

    /// Audit trail for device identity merges (`platform.merge_audit`).
    merge_audit (event_id) {
        event_id -> Uuid,
        from_device_id -> Text,
        to_device_id -> Text,
        reason -> Nullable<Text>,
        confidence_score -> Nullable<Numeric>,
        source -> Nullable<Text>,
        details -> Nullable<Jsonb>,
        created_at -> Nullable<Timestamptz>,
    }
}

diesel::table! {
    use diesel::sql_types::*;

    /// Append-only record of every soft-deleted device brought back to life.
    ///
    /// Written by the `trg_ocsf_devices_revival_audit` trigger, which captures
    /// the tombstone the revival is about to destroy.
    device_revival_audit (event_id) {
        event_id -> Int8,
        device_uid -> Text,
        previous_deleted_at -> Timestamptz,
        previous_deleted_by -> Nullable<Text>,
        previous_deleted_reason -> Nullable<Text>,
        revived_at -> Timestamptz,
        revived_by_application -> Nullable<Text>,
    }
}

diesel::table! {
    use diesel::sql_types::*;

    /// Identifier ownership: which device owns a MAC, agent id, serial, or
    /// integration id, within a partition.
    device_identifiers (id) {
        id -> Int8,
        device_id -> Text,
        identifier_type -> Text,
        identifier_value -> Text,
        partition -> Text,
        confidence -> Nullable<Text>,
        source -> Nullable<Text>,
        first_seen -> Nullable<Timestamptz>,
        last_seen -> Nullable<Timestamptz>,
        verified -> Nullable<Bool>,
        metadata -> Nullable<Jsonb>,
    }
}

diesel::table! {
    use diesel::sql_types::*;

    /// One row per scheduled identity reconciliation run.
    identity_reconciliation_runs (run_id) {
        run_id -> Uuid,
        started_at -> Timestamptz,
        completed_at -> Nullable<Timestamptz>,
        duration_ms -> Nullable<Int8>,
        status -> Text,
        error_summary -> Nullable<Text>,
        duplicate_identifier_count -> Int4,
        duplicate_components -> Int4,
        mergeable_components -> Int4,
        blocked_components -> Int4,
        blocked_devices -> Int4,
        largest_blocked_component -> Int4,
        merges -> Int4,
        errors -> Int4,
        max_merges_configured -> Nullable<Int4>,
        merge_cap_reached -> Bool,
        blocked_component_devices -> Jsonb,
        trigger -> Text,
        job_schedule_id -> Nullable<Int8>,
        blocked_merges -> Int4,
        blocked_unchanged -> Int4,
        succession_merges -> Int4,
        succession_reviews -> Int4,
        successions_skipped -> Int4,
        successions_deferred -> Int4,
        max_successions_configured -> Nullable<Int4>,
    }
}

diesel::table! {
    use diesel::pg::sql_types::Array;
    use diesel::sql_types::*;

    /// Sweep group definitions: which devices a group targets, on what
    /// schedule, and via which agent(s) (issue 4167).
    sweep_groups (id) {
        id -> Uuid,
        name -> Text,
        description -> Nullable<Text>,
        partition -> Text,
        agent_id -> Nullable<Text>,
        agent_ids -> Array<Text>,
        enabled -> Bool,
        interval -> Text,
        schedule_type -> Text,
        cron_expression -> Nullable<Text>,
        static_targets -> Array<Text>,
        ports -> Nullable<Array<Int8>>,
        sweep_modes -> Nullable<Array<Text>>,
        emit_availability_events -> Bool,
        discover_new_devices -> Bool,
        last_run_at -> Nullable<Timestamptz>,
        profile_id -> Nullable<Uuid>,
        inserted_at -> Timestamptz,
        updated_at -> Timestamptz,
        target_query -> Nullable<Text>,
    }
}

diesel::table! {
    use diesel::pg::sql_types::Array;
    use diesel::sql_types::*;

    /// Sweep scan profiles: port lists, timing, and banner-grab settings
    /// applied to sweep groups (issue 4167).
    ///
    /// The raw `banner_grab` jsonb column (timeouts, concurrency, rate
    /// limits, queue sizes, per-protocol ports) is deliberately NOT declared
    /// here. Only `enabled`/`protocols` carry diagnostic value, and omission
    /// from this `table!` block is this crate's real withholding mechanism —
    /// see `query/sweep_profiles.rs::select_tuple`, which selects the two
    /// narrowed fields as SQL expressions instead of the bare column, so the
    /// narrowing happens once, in SQL, and is visible on every consumer path
    /// (issue 4167 review finding 2).
    sweep_profiles (id) {
        id -> Uuid,
        name -> Text,
        description -> Nullable<Text>,
        ports -> Array<Int8>,
        sweep_modes -> Array<Text>,
        concurrency -> Int8,
        timeout -> Text,
        icmp_settings -> Jsonb,
        tcp_settings -> Jsonb,
        admin_only -> Bool,
        enabled -> Bool,
        inserted_at -> Timestamptz,
        updated_at -> Timestamptz,
    }
}

diesel::table! {
    use diesel::sql_types::*;

    /// Individual runs of a sweep group: status, timing, and result counts
    /// for a single scheduled or ad-hoc sweep execution (issue 4167).
    sweep_group_executions (id) {
        id -> Uuid,
        status -> Text,
        started_at -> Nullable<Timestamptz>,
        completed_at -> Nullable<Timestamptz>,
        duration_ms -> Nullable<Int8>,
        hosts_total -> Nullable<Int8>,
        hosts_available -> Nullable<Int8>,
        hosts_failed -> Nullable<Int8>,
        error_message -> Nullable<Text>,
        agent_id -> Nullable<Text>,
        config_version -> Nullable<Text>,
        sweep_group_id -> Uuid,
        scanner_metrics -> Jsonb,
        inserted_at -> Timestamptz,
        updated_at -> Timestamptz,
        banner_grab_summary -> Jsonb,
    }
}

diesel::table! {
    use diesel::pg::sql_types::Array;
    use diesel::sql_types::*;

    /// Per-host results from a sweep execution: reachability, open vs.
    /// scanned ports, and the requested-vs-observed sweep modes record
    /// (issue 4167).
    sweep_host_results (id) {
        id -> Uuid,
        ip -> Text,
        hostname -> Nullable<Text>,
        status -> Text,
        response_time_ms -> Nullable<Int8>,
        sweep_modes_results -> Jsonb,
        open_ports -> Array<Int8>,
        error_message -> Nullable<Text>,
        execution_id -> Uuid,
        device_id -> Nullable<Text>,
        inserted_at -> Timestamptz,
        scanned_ports -> Array<Int8>,
        agent_id -> Nullable<Text>,
        sweep_group_id -> Nullable<Uuid>,
    }
}

diesel::table! {
    use diesel::pg::sql_types::Array;
    use diesel::sql_types::*;

    /// Daily rollup of sweep coverage per device/IP: how many times a host
    /// was scanned, its port coverage, and requested-vs-observed sweep
    /// modes for that day (issue 4167).
    sweep_coverage_daily (id) {
        id -> Uuid,
        day -> Date,
        device_uid -> Nullable<Text>,
        ip -> Text,
        sweep_group_id -> Nullable<Uuid>,
        agent_id -> Nullable<Text>,
        execution_count -> Int8,
        available_count -> Int8,
        unavailable_count -> Int8,
        error_count -> Int8,
        first_seen_at -> Timestamptz,
        last_seen_at -> Timestamptz,
        scanned_ports -> Array<Int8>,
        open_ports -> Array<Int8>,
        modes_requested -> Array<Text>,
        modes_observed -> Array<Text>,
        last_status -> Nullable<Text>,
        last_response_time_ms -> Nullable<Int8>,
        inserted_at -> Timestamptz,
        updated_at -> Timestamptz,
    }
}

diesel::table! {
    use diesel::sql_types::*;

    /// Merged device availability history (`platform.device_availability_transitions`,
    /// a TimescaleDB hypertable on `changed_at`). One row per change of a device's
    /// merged availability state: the device was `from_state` from `from_since`
    /// until `changed_at`, when it became `to_state`.
    device_availability_transitions (device_uid, changed_at, to_state) {
        device_uid -> Text,
        changed_at -> Timestamptz,
        to_state -> Text,
        from_state -> Text,
        from_since -> Nullable<Timestamptz>,
        authority_class -> Nullable<Text>,
        source_kind -> Nullable<Text>,
        reporter_agent_id -> Nullable<Text>,
        rule -> Nullable<Text>,
        conflict -> Bool,
        created_at -> Timestamptz,
    }
}

diesel::table! {
    use diesel::sql_types::*;

    /// Boomerang RUM beacons (`platform.rum_beacons`, TimescaleDB hypertable on `observed_at`).
    rum_beacons (web_property_id, observed_at, beacon_id) {
        web_property_id -> Text,
        observed_at -> Timestamptz,
        beacon_id -> Text,
        canonical_origin -> Nullable<Text>,
        environment -> Nullable<Text>,
        url -> Nullable<Text>,
        host -> Nullable<Text>,
        path -> Nullable<Text>,
        metric_path -> Nullable<Text>,
        referrer -> Nullable<Text>,
        page_group -> Nullable<Text>,
        initiator -> Nullable<Text>,
        trace_id -> Nullable<Text>,
        span_id -> Nullable<Text>,
        session_id -> Nullable<Text>,
        user_agent -> Nullable<Text>,
        device_type -> Nullable<Text>,
        browser -> Nullable<Text>,
        os -> Nullable<Text>,
        lcp_ms -> Nullable<Float8>,
        inp_ms -> Nullable<Float8>,
        cls -> Nullable<Float8>,
        fcp_ms -> Nullable<Float8>,
        ttfb_ms -> Nullable<Float8>,
        page_load_ms -> Nullable<Float8>,
        dns_ms -> Nullable<Float8>,
        connect_ms -> Nullable<Float8>,
        tls_ms -> Nullable<Float8>,
        dom_ready_ms -> Nullable<Float8>,
        rage_clicks -> Int4,
        js_errors -> Int4,
        http_status -> Int4,
        has_error -> Bool,
        cdn_provider -> Nullable<Text>,
        cdn_cache_status -> Nullable<Text>,
        cdn_edge_rtt_ms -> Nullable<Float8>,
        cdn_origin_rtt_ms -> Nullable<Float8>,
        cdn_pop -> Nullable<Text>,
        server_timing_raw -> Nullable<Text>,
        client_ip -> Nullable<Text>,
        client_ip_anonymized -> Bool,
        country -> Nullable<Text>,
        region -> Nullable<Text>,
        city -> Nullable<Text>,
        asn -> Nullable<Int4>,
        as_org -> Nullable<Text>,
        prefix_tag -> Nullable<Text>,
        attributes -> Jsonb,
        created_at -> Timestamptz,
    }
}

diesel::table! {
    use diesel::pg::sql_types::Array;
    use diesel::sql_types::*;

    /// Current BGP peer session state (`platform.bmp_peer_sessions`).
    /// Timestamps use `:utc_datetime_usec` (naive UTC `timestamp without time zone`).
    bmp_peer_sessions (id) {
        id -> Uuid,
        router_ip -> Text,
        peer_type -> Int4,
        peer_distinguisher -> Text,
        peer_ip -> Text,
        peer_asn -> Int8,
        peer_bgp_id -> Nullable<Text>,
        local_asn -> Nullable<Int8>,
        state -> Text,
        confidence -> Text,
        last_transition_at -> Timestamp,
        last_reason_code -> Nullable<Int4>,
        last_reason -> Nullable<Text>,
        connection_id -> Text,
        last_stream_seq -> Nullable<Int8>,
        unknown_or_down_since -> Nullable<Timestamp>,
        device_uid -> Nullable<Text>,
        interface_uid -> Nullable<Text>,
        interface_join_status -> Text,
        interface_join_candidates -> Array<Text>,
        inserted_at -> Timestamp,
        updated_at -> Timestamp,
    }
}

diesel::table! {
    use diesel::pg::sql_types::Array;
    use diesel::sql_types::*;

    /// Current-state optical transceiver inventory and DOM thresholds (`platform.device_transceivers`).
    device_transceivers (id) {
        id -> Uuid,
        device_uid -> Text,
        if_index -> Nullable<Int4>,
        if_name -> Text,
        component_name -> Nullable<Text>,
        form_factor -> Nullable<Text>,
        vendor -> Nullable<Text>,
        part_number -> Nullable<Text>,
        serial_number -> Nullable<Text>,
        wavelength_nm -> Nullable<Float8>,
        health -> Text,
        rx_power_dbm -> Nullable<Float8>,
        tx_power_dbm -> Nullable<Float8>,
        bias_ma -> Nullable<Float8>,
        temp_c -> Nullable<Float8>,
        voltage_v -> Nullable<Float8>,
        pre_fec_ber -> Nullable<Float8>,
        post_fec_uncorrectable -> Nullable<Int8>,
        rx_low_alarm_dbm -> Nullable<Float8>,
        rx_low_warn_dbm -> Nullable<Float8>,
        rx_high_warn_dbm -> Nullable<Float8>,
        rx_high_alarm_dbm -> Nullable<Float8>,
        tx_low_alarm_dbm -> Nullable<Float8>,
        tx_low_warn_dbm -> Nullable<Float8>,
        tx_high_warn_dbm -> Nullable<Float8>,
        tx_high_alarm_dbm -> Nullable<Float8>,
        temp_high_warn_c -> Nullable<Float8>,
        temp_high_alarm_c -> Nullable<Float8>,
        rx_margin_db -> Nullable<Float8>,
        tx_margin_db -> Nullable<Float8>,
        rx_low_margin -> Bool,
        rx_high_margin -> Bool,
        tx_low_margin -> Bool,
        tx_high_margin -> Bool,
        margin_flags -> Array<Text>,
        lane_readings -> Jsonb,
        source -> Text,
        last_observed_at -> Nullable<Timestamp>,
        inserted_at -> Timestamp,
        updated_at -> Timestamp,
    }
}

diesel::table! {
    use diesel::sql_types::*;

    /// Current-state hardware environmental sensors (`platform.device_sensors`).
    device_sensors (id) {
        id -> Uuid,
        device_uid -> Text,
        sensor_index -> Text,
        entity_index -> Nullable<Text>,
        name -> Text,
        sensor_class -> Text,
        value -> Nullable<Float8>,
        unit -> Nullable<Text>,
        status -> Text,
        low_warn -> Nullable<Float8>,
        low_alarm -> Nullable<Float8>,
        high_warn -> Nullable<Float8>,
        high_alarm -> Nullable<Float8>,
        source -> Text,
        last_observed_at -> Nullable<Timestamp>,
        inserted_at -> Timestamp,
        updated_at -> Timestamp,
    }
}

diesel::table! {
    use diesel::sql_types::*;

    /// Current-state chassis/linecard/FRU entities (`platform.device_hardware_entities`).
    device_hardware_entities (id) {
        id -> Uuid,
        device_uid -> Text,
        entity_index -> Text,
        parent_index -> Nullable<Text>,
        name -> Text,
        description -> Nullable<Text>,
        entity_class -> Text,
        vendor -> Nullable<Text>,
        model_name -> Nullable<Text>,
        serial_number -> Nullable<Text>,
        hardware_rev -> Nullable<Text>,
        firmware_rev -> Nullable<Text>,
        software_rev -> Nullable<Text>,
        is_fru -> Bool,
        status -> Text,
        metadata -> Jsonb,
        last_observed_at -> Nullable<Timestamp>,
        inserted_at -> Timestamp,
        updated_at -> Timestamp,
    }
}

diesel::table! {
    use diesel::sql_types::*;

    /// Current-state forwarding/TCAM/QoS hardware resources (`platform.device_hardware_resources`).
    device_hardware_resources (id) {
        id -> Uuid,
        device_uid -> Text,
        resource_key -> Text,
        name -> Text,
        category -> Text,
        used -> Nullable<Float8>,
        limit_value -> Nullable<Float8>,
        utilization_pct -> Nullable<Float8>,
        unit -> Nullable<Text>,
        status -> Text,
        metadata -> Jsonb,
        source -> Text,
        last_observed_at -> Nullable<Timestamp>,
        inserted_at -> Timestamp,
        updated_at -> Timestamp,
    }
}

diesel::allow_tables_to_appear_in_same_query!(device_identifiers, ocsf_devices);

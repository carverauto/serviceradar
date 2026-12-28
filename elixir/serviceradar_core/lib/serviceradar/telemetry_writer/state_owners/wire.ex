defmodule ServiceRadar.TelemetryWriter.StateOwners.Wire do
  @moduledoc """
  Protobuf message definitions mirroring `proto/writer/telemetry_writer.proto`
  (`serviceradar.writer.v1`) for the `StateInput` envelope and its 18 payload
  messages. Field numbers and types must stay identical to the `.proto` file,
  which is the wire contract shared with `rust/telemetry-proto`.
  """
end

defmodule ServiceRadar.TelemetryWriter.StateOwners.Wire.StateFamily do
  @moduledoc false
  use Protobuf,
    enum: true,
    full_name: "serviceradar.writer.v1.StateFamily",
    syntax: :proto3

  field :STATE_FAMILY_UNSPECIFIED, 0
  field :STATE_FAMILY_SERVICE_CATALOG, 1
  field :STATE_FAMILY_PROMOTION_ALERT, 2
  field :STATE_FAMILY_DEVICE_SNMP_FACT, 3
  field :STATE_FAMILY_INTERFACE_HOST_OBSERVATION, 4
  field :STATE_FAMILY_TRACE_SUMMARY_REFRESH, 5
  field :STATE_FAMILY_NETFLOW_INTERFACE_CACHE, 6
  field :STATE_FAMILY_BGP_ROUTING_OBSERVATION, 7
  field :STATE_FAMILY_MTR_PATH_OBSERVATION, 8
  field :STATE_FAMILY_ADHOC_SCAN_RESULT, 9
  field :STATE_FAMILY_EXPOSURE_DELIVERY, 10
  field :STATE_FAMILY_TRIVY_REPORT, 11
  field :STATE_FAMILY_K8S_NODE_SNAPSHOT, 12
  field :STATE_FAMILY_K8S_PUBLIC_ENDPOINTS, 13
  field :STATE_FAMILY_BMP_ROUTER_STATE, 14
  field :STATE_FAMILY_BMP_PEER_SESSION, 15
  field :STATE_FAMILY_ANALYTICS_PREDICTION, 16
  field :STATE_FAMILY_ANALYTICS_INVENTORY, 17
  field :STATE_FAMILY_EDGE_RECORD_LEDGER, 18
end

defmodule ServiceRadar.TelemetryWriter.StateOwners.Wire.ExposureDeliveryKind do
  @moduledoc false
  use Protobuf,
    enum: true,
    full_name: "serviceradar.writer.v1.ExposureDeliveryKind",
    syntax: :proto3

  field :EXPOSURE_DELIVERY_KIND_UNSPECIFIED, 0
  field :EXPOSURE_DELIVERY_KIND_TRANSITIONS, 1
  field :EXPOSURE_DELIVERY_KIND_DIMENSIONS, 2
  field :EXPOSURE_DELIVERY_KIND_SNAPSHOT, 3
end

defmodule ServiceRadar.TelemetryWriter.StateOwners.Wire.HeaderEntry do
  @moduledoc false
  use Protobuf, full_name: "serviceradar.writer.v1.HeaderEntry", syntax: :proto3

  field :key, 1, type: :string
  field :value, 2, type: :string
end

defmodule ServiceRadar.TelemetryWriter.StateOwners.Wire.ServiceCatalogObservation do
  @moduledoc false
  use Protobuf, full_name: "serviceradar.writer.v1.ServiceCatalogObservation", syntax: :proto3

  field :signal, 1, type: :string
  field :service_names, 2, repeated: true, type: :string
  field :seen_at_ns, 3, type: :int64
end

defmodule ServiceRadar.TelemetryWriter.StateOwners.Wire.PromotionAlertRequest do
  @moduledoc false
  use Protobuf, full_name: "serviceradar.writer.v1.PromotionAlertRequest", syntax: :proto3

  field :promotion_rule_id, 1, type: :string
  field :event_id, 2, type: :string
  field :fire_key, 3, type: :string
  field :alert_config_json, 4, type: :string
  field :title, 5, type: :string
  field :description, 6, type: :string
  field :severity, 7, type: :string
  field :severity_id, 8, type: :int32
  field :device_uid, 9, type: :string
  field :service_name, 10, type: :string
  field :event_timestamp_ns, 11, type: :int64
end

defmodule ServiceRadar.TelemetryWriter.StateOwners.Wire.DeviceSnmpFact do
  @moduledoc false
  use Protobuf, full_name: "serviceradar.writer.v1.DeviceSnmpFact", syntax: :proto3

  field :device_uid, 1, type: :string
  field :partition, 2, type: :string
  field :agent_id, 3, type: :string
  field :observed_at_ns, 4, type: :int64
  field :facts_json, 5, type: :string
end

defmodule ServiceRadar.TelemetryWriter.StateOwners.Wire.InterfaceHostObservation do
  @moduledoc false
  use Protobuf, full_name: "serviceradar.writer.v1.InterfaceHostObservation", syntax: :proto3

  field :device_uid, 1, type: :string
  field :interface_uid, 2, type: :string
  field :if_index, 3, type: :int32
  field :host_ip, 4, type: :string
  field :host_id, 5, type: :string
  field :partition, 6, type: :string
  field :observed_at_ns, 7, type: :int64
  field :attributes_json, 8, type: :string
end

defmodule ServiceRadar.TelemetryWriter.StateOwners.Wire.TraceSummaryRefreshRequest do
  @moduledoc false
  use Protobuf, full_name: "serviceradar.writer.v1.TraceSummaryRefreshRequest", syntax: :proto3

  field :window_start_ns, 1, type: :int64
  field :window_end_ns, 2, type: :int64
  field :trace_ids, 3, repeated: true, type: :string
  field :reason, 4, type: :string
end

defmodule ServiceRadar.TelemetryWriter.StateOwners.Wire.NetflowInterfaceCacheEntry do
  @moduledoc false
  use Protobuf, full_name: "serviceradar.writer.v1.NetflowInterfaceCacheEntry", syntax: :proto3

  field :exporter_ip, 1, type: :string
  field :if_index, 2, type: :int32
  field :interface_name, 3, type: :string
  field :interface_alias, 4, type: :string
  field :device_uid, 5, type: :string
  field :partition, 6, type: :string
  field :observed_at_ns, 7, type: :int64
  field :metadata_json, 8, type: :string
end

defmodule ServiceRadar.TelemetryWriter.StateOwners.Wire.BgpRoutingObservation do
  @moduledoc false
  use Protobuf, full_name: "serviceradar.writer.v1.BgpRoutingObservation", syntax: :proto3

  field :observation_key, 1, type: :string
  field :router_ip, 2, type: :string
  field :peer_ip, 3, type: :string
  field :peer_as, 4, type: :uint32
  field :local_as, 5, type: :uint32
  field :prefix, 6, type: :string
  field :next_hop, 7, type: :string
  field :origin, 8, type: :string
  field :observed_at_ns, 9, type: :int64
  field :event_count, 10, type: :uint64
  field :metadata_json, 11, type: :string
end

defmodule ServiceRadar.TelemetryWriter.StateOwners.Wire.MtrPathObservation do
  @moduledoc false
  use Protobuf, full_name: "serviceradar.writer.v1.MtrPathObservation", syntax: :proto3

  field :trace_id, 1, type: :string
  field :agent_id, 2, type: :string
  field :partition, 3, type: :string
  field :source_ip, 4, type: :string
  field :target_ip, 5, type: :string
  field :device_uid, 6, type: :string
  field :observed_at_ns, 7, type: :int64
  field :hops_json, 8, type: :string
end

defmodule ServiceRadar.TelemetryWriter.StateOwners.Wire.AdhocScanResult do
  @moduledoc false
  use Protobuf, full_name: "serviceradar.writer.v1.AdhocScanResult", syntax: :proto3

  field :id, 1, type: :string
  field :scan_run_id, 2, type: :string
  field :agent_id, 3, type: :string
  field :gateway_id, 4, type: :string
  field :partition, 5, type: :string
  field :target_ip, 6, type: :string
  field :mode, 7, type: :string
  field :port, 8, proto3_optional: true, type: :int32
  field :available, 9, type: :bool
  field :response_ms, 10, proto3_optional: true, type: :double
  field :service, 11, type: :string
  field :timestamp_ns, 12, type: :int64
  field :trace_json, 13, type: :string
end

defmodule ServiceRadar.TelemetryWriter.StateOwners.Wire.ExposureDeliveryInput do
  @moduledoc false
  use Protobuf, full_name: "serviceradar.writer.v1.ExposureDeliveryInput", syntax: :proto3

  field :kind, 1,
    type: ServiceRadar.TelemetryWriter.StateOwners.Wire.ExposureDeliveryKind,
    enum: true

  field :batch_id, 2, type: :string
  field :bucket_id, 3, type: :uint32
  field :generation, 4, type: :uint64
  field :fence_epoch, 5, type: :uint64
  field :row_count, 6, type: :uint64
  field :journal_state, 7, type: :string
  field :metadata_json, 8, type: :string
  field :payload_json, 9, type: :bytes
end

defmodule ServiceRadar.TelemetryWriter.StateOwners.Wire.TrivyReportInput do
  @moduledoc false
  use Protobuf, full_name: "serviceradar.writer.v1.TrivyReportInput", syntax: :proto3

  field :report_key, 1, type: :string
  field :report_kind, 2, type: :string
  field :cluster_id, 3, type: :string
  field :namespace, 4, type: :string
  field :resource_name, 5, type: :string
  field :resource_kind, 6, type: :string
  field :device_uid, 7, type: :string
  field :content_digest, 8, type: :string
  field :max_severity, 9, type: :string
  field :severity_id, 10, type: :int32
  field :finding_count, 11, type: :uint32
  field :observed_at_ns, 12, type: :int64
  field :report_json, 13, type: :string
  field :observation_id, 14, type: :string
end

defmodule ServiceRadar.TelemetryWriter.StateOwners.Wire.K8sNodeSnapshotInput do
  @moduledoc false
  use Protobuf, full_name: "serviceradar.writer.v1.K8sNodeSnapshotInput", syntax: :proto3

  field :cluster_id, 1, type: :string
  field :snapshot_at_ns, 2, type: :int64
  field :node_count, 3, type: :uint32
  field :nodes_json, 4, type: :string
end

defmodule ServiceRadar.TelemetryWriter.StateOwners.Wire.K8sPublicEndpointsInput do
  @moduledoc false
  use Protobuf, full_name: "serviceradar.writer.v1.K8sPublicEndpointsInput", syntax: :proto3

  field :cluster_id, 1, type: :string
  field :source, 2, type: :string
  field :snapshot_at_ns, 3, type: :int64
  field :endpoint_count, 4, type: :uint32
  field :endpoints_json, 5, type: :string
  field :correlation_hints_json, 6, type: :string
end

defmodule ServiceRadar.TelemetryWriter.StateOwners.Wire.BmpRouterEvent do
  @moduledoc false
  use Protobuf, full_name: "serviceradar.writer.v1.BmpRouterEvent", syntax: :proto3

  field :router_addr, 1, type: :string
  field :state, 2, type: :string
  field :event, 3, type: :string
  field :connection_id, 4, type: :string
  field :timestamp_ns, 5, type: :int64
end

defmodule ServiceRadar.TelemetryWriter.StateOwners.Wire.BmpPeerEvent do
  @moduledoc false
  use Protobuf, full_name: "serviceradar.writer.v1.BmpPeerEvent", syntax: :proto3

  field :router_addr, 1, type: :string
  field :peer_type, 2, type: :string
  field :peer_distinguisher, 3, type: :string
  field :peer_addr, 4, type: :string
  field :peer_bgp_id, 5, type: :string
  field :peer_asn, 6, type: :uint32
  field :local_asn, 7, proto3_optional: true, type: :uint32
  field :state, 8, type: :string
  field :reason_code, 9, proto3_optional: true, type: :uint32
  field :reason, 10, proto3_optional: true, type: :string
  field :timestamp_ns, 11, type: :int64
  field :connection_id, 12, type: :string
end

defmodule ServiceRadar.TelemetryWriter.StateOwners.Wire.BmpRouterStateInput do
  @moduledoc false
  use Protobuf, full_name: "serviceradar.writer.v1.BmpRouterStateInput", syntax: :proto3

  field :router_id, 1, type: :string
  field :router_ip, 2, type: :string
  field :state, 3, type: :string
  field :collector_id, 4, type: :string
  field :observed_at_ns, 5, type: :int64
  field :stream_sequence, 6, type: :uint64
  field :event, 8, type: ServiceRadar.TelemetryWriter.StateOwners.Wire.BmpRouterEvent
end

defmodule ServiceRadar.TelemetryWriter.StateOwners.Wire.BmpPeerSessionInput do
  @moduledoc false
  use Protobuf, full_name: "serviceradar.writer.v1.BmpPeerSessionInput", syntax: :proto3

  field :router_id, 1, type: :string
  field :peer_ip, 2, type: :string
  field :peer_as, 3, type: :uint32
  field :session_state, 4, type: :string
  field :confidence, 5, type: :string
  field :observed_at_ns, 6, type: :int64
  field :event, 8, type: ServiceRadar.TelemetryWriter.StateOwners.Wire.BmpPeerEvent
end

defmodule ServiceRadar.TelemetryWriter.StateOwners.Wire.AnalyticsPredictionInput do
  @moduledoc false
  use Protobuf, full_name: "serviceradar.writer.v1.AnalyticsPredictionInput", syntax: :proto3

  field :series_key, 1, type: :string
  field :transition_kind, 2, type: :string
  field :severity, 3, type: :string
  field :observed_at_ns, 4, type: :int64
  field :payload_json, 5, type: :string
end

defmodule ServiceRadar.TelemetryWriter.StateOwners.Wire.AnalyticsInventoryInput do
  @moduledoc false
  use Protobuf, full_name: "serviceradar.writer.v1.AnalyticsInventoryInput", syntax: :proto3

  field :entity_key, 1, type: :string
  field :finding_id, 2, type: :string
  field :fence_key, 6, type: :string
  field :version_fence, 3, type: :uint64
  field :observed_at_ns, 4, type: :int64
  field :payload_json, 5, type: :string
end

defmodule ServiceRadar.TelemetryWriter.StateOwners.Wire.EdgeRecordLedgerInput do
  @moduledoc false
  use Protobuf, full_name: "serviceradar.writer.v1.EdgeRecordLedgerInput", syntax: :proto3

  field :scope, 1, type: :string
  field :agent_id, 2, type: :string
  field :spool_id, 3, type: :string
  field :sequence, 4, type: :uint64
  field :event_id, 5, type: :string
  field :digest, 6, type: :string
  field :contract, 7, type: :string
  field :decoded_payload, 8, proto3_optional: true, type: :bytes
  field :decoded_contract_type, 9, type: :string

  field :headers, 10,
    repeated: true,
    type: ServiceRadar.TelemetryWriter.StateOwners.Wire.HeaderEntry

  field :semantic_envelope_sha256, 11, type: :string
end

defmodule ServiceRadar.TelemetryWriter.StateOwners.Wire.StateInput do
  @moduledoc false
  use Protobuf, full_name: "serviceradar.writer.v1.StateInput", syntax: :proto3

  alias ServiceRadar.TelemetryWriter.StateOwners.Wire

  oneof(:payload, 0)

  field :family, 1, type: Wire.StateFamily, enum: true
  field :contract_version, 2, type: :uint32
  field :idempotency_key, 3, type: :string
  field :block, 4, type: :uint32
  field :source_stream, 5, type: :string
  field :source_sequence, 6, type: :uint64
  field :source_subject, 7, type: :string
  field :received_at_ns, 8, type: :int64

  field :service_catalog_observation, 10, type: Wire.ServiceCatalogObservation, oneof: 0
  field :promotion_alert_request, 11, type: Wire.PromotionAlertRequest, oneof: 0
  field :device_snmp_fact, 12, type: Wire.DeviceSnmpFact, oneof: 0
  field :interface_host_observation, 13, type: Wire.InterfaceHostObservation, oneof: 0
  field :trace_summary_refresh_request, 14, type: Wire.TraceSummaryRefreshRequest, oneof: 0
  field :netflow_interface_cache_entry, 15, type: Wire.NetflowInterfaceCacheEntry, oneof: 0
  field :bgp_routing_observation, 16, type: Wire.BgpRoutingObservation, oneof: 0
  field :mtr_path_observation, 17, type: Wire.MtrPathObservation, oneof: 0
  field :adhoc_scan_result, 18, type: Wire.AdhocScanResult, oneof: 0
  field :exposure_delivery_input, 19, type: Wire.ExposureDeliveryInput, oneof: 0
  field :trivy_report_input, 20, type: Wire.TrivyReportInput, oneof: 0
  field :k8s_node_snapshot_input, 21, type: Wire.K8sNodeSnapshotInput, oneof: 0
  field :k8s_public_endpoints_input, 22, type: Wire.K8sPublicEndpointsInput, oneof: 0
  field :bmp_router_state_input, 23, type: Wire.BmpRouterStateInput, oneof: 0
  field :bmp_peer_session_input, 24, type: Wire.BmpPeerSessionInput, oneof: 0
  field :analytics_prediction_input, 25, type: Wire.AnalyticsPredictionInput, oneof: 0
  field :analytics_inventory_input, 26, type: Wire.AnalyticsInventoryInput, oneof: 0
  field :edge_record_ledger_input, 27, type: Wire.EdgeRecordLedgerInput, oneof: 0
end

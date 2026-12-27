defmodule ServiceRadarWebNGWeb.OpenAPI.OperatorActionsSpec do
  @moduledoc false

  alias ServiceRadarWebNG.AlertActions

  def paths do
    %{
      "/api/v1/devices/{uid}/endpoint-inventory/query" => %{
        "post" =>
          op("Query device endpoint inventory cache", "Endpoint Inventory",
            params: [path_param("uid", "Device UID")],
            body: "EndpointInventoryQueryRequest",
            response: "AnyObject",
            status: "202",
            description: "Requires endpoint_inventory.query and an active user-bound credential."
          )
      },
      "/api/v1/endpoint-inventory/cohort-query" => %{
        "post" =>
          op("Query endpoint inventory across a cohort of agents", "Endpoint Inventory",
            body: "EndpointInventoryCohortQueryRequest",
            response: "AnyObject",
            description: "Requires endpoint_inventory.query and an active user-bound credential."
          )
      },
      "/api/v1/devices/{uid}/endpoint-inventory/scan" => %{
        "post" =>
          op("Force a fresh endpoint inventory scan on a device", "Endpoint Inventory",
            params: [path_param("uid", "Device UID")],
            body: "EndpointInventoryScanRequest",
            response: "AnyObject",
            status: "202",
            description: "Requires endpoint_inventory.force_fresh_scan and an active user-bound credential."
          )
      },
      "/api/v1/northbound-actions" => %{
        "get" =>
          op("List active northbound device actions", "Northbound Actions",
            response: "AnyObject",
            description: "Requires northbound.actions.view."
          )
      },
      "/api/v1/northbound-actions/launch" => %{
        "post" =>
          op("Launch a provider-neutral northbound action", "Northbound Actions",
            body: "NorthboundActionLaunchRequest",
            response: "AnyObject",
            status: "202",
            description: "Requires northbound.actions.launch and an active user-bound credential."
          )
      },
      "/api/v1/diagnostics/mtr" => %{
        "post" =>
          op("Dispatch an on-demand MTR trace", "Diagnostics",
            body: "MtrRunRequest",
            response: "AnyObject",
            status: "202",
            description: "Requires scans.execute and an active user-bound credential."
          )
      },
      "/api/v1/diagnostics/mtr/bulk" => %{
        "post" =>
          op("Dispatch a bulk MTR job", "Diagnostics",
            body: "MtrBulkRunRequest",
            response: "AnyObject",
            status: "202",
            description: "Requires scans.execute and an active user-bound credential."
          )
      },
      "/api/v1/alerts/bulk/acknowledge" => %{
        "post" =>
          op("Bulk acknowledge alerts", "Alerts",
            body: "AlertBulkActionRequest",
            response: "AlertBulkResult",
            description: "Requires observability.alerts.manage and an active user-bound credential."
          )
      },
      "/api/v1/alerts/bulk/snooze" => %{
        "post" =>
          op("Bulk snooze alerts", "Alerts",
            body: "AlertBulkSnoozeRequest",
            response: "AlertBulkResult",
            description: "Requires observability.alerts.manage and an active user-bound credential."
          )
      },
      "/api/v1/alerts/bulk/unsnooze" => %{
        "post" =>
          op("Bulk unsnooze alerts", "Alerts",
            body: "AlertBulkUnsnoozeRequest",
            response: "AlertBulkResult",
            description: "Requires observability.alerts.manage and an active user-bound credential."
          )
      },
      "/api/admin/jobs" => %{
        "get" =>
          op("List scheduled and manual background jobs", "Jobs",
            response: "AnyObject",
            description: "Requires settings.jobs.manage."
          )
      },
      "/api/admin/jobs/{id}/trigger" => %{
        "post" =>
          op("Trigger a manual run of a background job", "Jobs",
            params: [path_param("id", "Job ID from the catalog listing, percent-encoded as a path segment")],
            response: "AnyObject",
            status: "202",
            description: "Requires settings.jobs.manage and an active user-bound credential."
          )
      },
      "/api/admin/edge/dead-letters" => %{
        "get" =>
          op("Inspect grouped edge-record dead-letter inventory", "Edge Dead Letters",
            response: "AnyObject",
            description: "Requires settings.edge.manage."
          )
      },
      "/api/admin/edge/dead-letters/replay" => %{
        "post" =>
          op("Replay selected edge-record dead letters", "Edge Dead Letters",
            body: "DeadLetterActionRequest",
            response: "AnyObject",
            description: "Requires settings.edge.manage and an active user-bound credential."
          )
      },
      "/api/admin/edge/dead-letters/purge" => %{
        "post" =>
          op("Purge selected edge-record dead letters", "Edge Dead Letters",
            body: "DeadLetterActionRequest",
            response: "AnyObject",
            description: "Requires settings.edge.manage and an active user-bound credential."
          )
      },
      "/api/admin/netperf/policies" => %{
        "get" => op("List Netperf policies", "Netperf", response: "AnyObject"),
        "post" =>
          op("Create Netperf policy", "Netperf",
            body: "NetperfPolicyCreateRequest",
            response: "AnyObject",
            status: "201"
          )
      },
      "/api/admin/netperf/policies/{id}" => %{
        "get" => op("Get Netperf policy", "Netperf", params: [id_param()], response: "AnyObject"),
        "patch" =>
          op("Update Netperf policy", "Netperf",
            params: [id_param()],
            body: "NetperfPolicyUpdateRequest",
            response: "AnyObject"
          ),
        "delete" => op("Delete Netperf policy", "Netperf", params: [id_param()], response: nil, status: "204")
      },
      "/api/admin/netperf/policies/{id}/enable" => %{
        "post" => op("Enable Netperf policy", "Netperf", params: [id_param()], response: "AnyObject")
      },
      "/api/admin/netperf/policies/{id}/disable" => %{
        "post" => op("Disable Netperf policy", "Netperf", params: [id_param()], response: "AnyObject")
      },
      "/api/admin/netperf/responders" => %{
        "get" => op("List Netperf Hub Responders", "Netperf", response: "AnyObject"),
        "post" =>
          op("Create Netperf Hub Responder", "Netperf",
            body: "NetperfResponderCreateRequest",
            response: "AnyObject",
            status: "201"
          )
      },
      "/api/admin/netperf/responders/{id}" => %{
        "get" => op("Get Netperf Hub Responder", "Netperf", params: [id_param()], response: "AnyObject"),
        "patch" =>
          op("Update Netperf Hub Responder", "Netperf",
            params: [id_param()],
            body: "NetperfResponderUpdateRequest",
            response: "AnyObject"
          ),
        "delete" =>
          op("Delete Netperf Hub Responder", "Netperf",
            params: [id_param()],
            response: nil,
            status: "204"
          )
      },
      "/api/admin/netperf/responders/{id}/enable" => %{
        "post" => op("Enable Netperf Hub Responder", "Netperf", params: [id_param()], response: "AnyObject")
      },
      "/api/admin/netperf/responders/{id}/disable" => %{
        "post" =>
          op("Disable Netperf Hub Responder and bump authority epoch", "Netperf",
            params: [id_param()],
            response: "AnyObject"
          )
      },
      "/api/admin/netperf/responders/{id}/bump-authority-epoch" => %{
        "post" =>
          op("Bump Netperf Hub Responder authority epoch", "Netperf",
            params: [id_param()],
            response: "AnyObject"
          )
      },
      "/api/admin/netperf/profiles" => %{
        "get" => op("List Netperf profiles", "Netperf", response: "AnyObject"),
        "post" =>
          op("Create Netperf profile", "Netperf",
            body: "NetperfProfileCreateRequest",
            response: "AnyObject",
            status: "201"
          )
      },
      "/api/admin/netperf/profiles/{id}" => %{
        "get" => op("Get Netperf profile", "Netperf", params: [id_param()], response: "AnyObject"),
        "patch" =>
          op("Update Netperf profile", "Netperf",
            params: [id_param()],
            body: "NetperfProfileUpdateRequest",
            response: "AnyObject"
          ),
        "delete" =>
          op("Delete Netperf profile", "Netperf",
            params: [id_param()],
            response: nil,
            status: "204"
          )
      },
      "/api/admin/netperf/runs" => %{
        "post" =>
          op("Dispatch an on-demand netperf.run command", "Netperf",
            body: "NetperfRunRequest",
            response: "AnyObject",
            status: "202"
          )
      }
    }
  end

  def schemas do
    %{
      "EndpointInventoryQueryRequest" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["name"],
        "properties" => %{
          "name" => %{"type" => "string"},
          "version" => %{"type" => "string"},
          "source" => %{"type" => "string"},
          "mode" => %{"type" => "string", "enum" => ["detail", "count"]},
          "limit" => %{
            "type" => "integer",
            "minimum" => 1,
            "maximum" => 100,
            "description" => "Accepted only in detail mode."
          }
        }
      },
      "EndpointInventoryCohortQueryRequest" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["name"],
        "properties" => %{
          "name" => %{"type" => "string"},
          "version" => %{"type" => "string"},
          "source" => %{"type" => "string"},
          "hosts" => %{"type" => "string", "enum" => ["all", "selected"]},
          "agent_ids" => %{"type" => "array", "minItems" => 1, "items" => %{"type" => "string", "minLength" => 1}},
          "partition_id" => %{"type" => "string", "minLength" => 1},
          "timeout_ms" => %{"type" => "integer", "minimum" => 1000, "maximum" => 15_000}
        }
      },
      "EndpointInventoryScanRequest" => %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{
          "sources" => %{
            "description" =>
              "Agent inventory sources to scan, such as dpkg or rpm. Omit to scan every source the agent has enabled.",
            "type" => "array",
            "minItems" => 1,
            "maxItems" => 16,
            "items" => %{"type" => "string", "minLength" => 1}
          }
        }
      },
      "NorthboundActionLaunchRequest" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["descriptor_id", "device_uids"],
        "properties" => %{
          "descriptor_id" => %{"type" => "string", "format" => "uuid", "minLength" => 36, "maxLength" => 36},
          "device_uids" => %{
            "type" => "array",
            "minItems" => 1,
            "maxItems" => 1_000,
            "items" => %{"type" => "string", "minLength" => 1}
          },
          "input" => %{
            "type" => "object",
            "additionalProperties" => true,
            "description" =>
              "Values keyed by the action's input_schema properties. Each value must match the property's JSON type and any declared enum; unknown keys and null values are rejected."
          },
          "stop_on_error" => %{"type" => "boolean"}
        }
      },
      "MtrRunRequest" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["agent_id", "target"],
        "properties" => %{
          "agent_id" => %{"type" => "string"},
          "target" => %{"type" => "string"},
          "protocol" => %{"type" => "string", "enum" => ["icmp", "udp", "tcp"]}
        }
      },
      "MtrBulkRunRequest" => %{
        "type" => "object",
        "additionalProperties" => false,
        "description" => "Provide exactly one of targets or target_query.",
        "required" => ["agent_id"],
        "properties" => %{
          "agent_id" => %{"type" => "string"},
          "targets" => %{"type" => "array", "items" => %{"type" => "string"}},
          "target_query" => %{"type" => "string"},
          "protocol" => %{"type" => "string", "enum" => ["icmp", "udp", "tcp"]},
          "execution_profile" => %{"type" => "string", "enum" => ["fast", "balanced", "deep"]},
          "concurrency" => %{"type" => "integer", "minimum" => 1, "maximum" => 256},
          "selector_limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 500},
          "tcp_port" => %{
            "type" => "integer",
            "minimum" => 1,
            "maximum" => 65_535,
            "description" => "Requires protocol tcp."
          },
          "max_hops" => %{"type" => "integer", "minimum" => 1, "maximum" => 64}
        }
      },
      "AlertBulkActionRequest" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["alert_ids"],
        "properties" => %{
          "alert_ids" => %{
            "type" => "array",
            "items" => %{"type" => "string", "format" => "uuid", "minLength" => 36, "maxLength" => 36}
          },
          "note" => %{"type" => "string"}
        }
      },
      "AlertBulkUnsnoozeRequest" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["alert_ids"],
        "properties" => %{
          "alert_ids" => %{
            "type" => "array",
            "items" => %{"type" => "string", "format" => "uuid", "minLength" => 36, "maxLength" => 36}
          }
        }
      },
      "AlertBulkSnoozeRequest" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["alert_ids", "duration"],
        "properties" => %{
          "alert_ids" => %{
            "type" => "array",
            "items" => %{"type" => "string", "format" => "uuid", "minLength" => 36, "maxLength" => 36}
          },
          "duration" => %{
            "type" => "string",
            "enum" => Enum.map(AlertActions.snooze_options(), & &1.value) ++ [AlertActions.custom_snooze_value()]
          },
          "custom_minutes" => %{
            "description" =>
              "Required with, and accepted only with, duration #{AlertActions.custom_snooze_value()}: " <>
                "#{AlertActions.min_custom_snooze_minutes()}..#{AlertActions.max_custom_snooze_minutes()} minutes, " <>
                "as an integer or a decimal string.",
            "oneOf" => [
              %{
                "type" => "integer",
                "minimum" => AlertActions.min_custom_snooze_minutes(),
                "maximum" => AlertActions.max_custom_snooze_minutes()
              },
              %{"type" => "string", "pattern" => "^[0-9]+$"}
            ]
          },
          "note" => %{"type" => "string"}
        }
      },
      "AlertBulkResult" => %{
        "type" => "object",
        "required" => ["succeeded", "failed"],
        "properties" => %{
          "succeeded" => %{
            "type" => "array",
            "items" => %{"type" => "string", "format" => "uuid", "minLength" => 36, "maxLength" => 36}
          },
          "failed" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "required" => ["id", "reason"],
              "properties" => %{
                "id" => %{"type" => "string"},
                "reason" => %{"type" => "string"}
              }
            }
          }
        }
      },
      "DeadLetterActionRequest" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["through_sequence"],
        "properties" => %{
          "contract" => %{"type" => "string", "nullable" => true},
          "reason" => %{"type" => "string", "nullable" => true},
          "all" => %{
            "type" => "boolean",
            "description" => "Select every held dead letter. May not be combined with contract or reason."
          },
          "through_sequence" => %{
            "type" => "integer",
            "minimum" => 1,
            "description" => "The through_sequence of the inspected inventory; later messages are not selected."
          }
        }
      },
      "NetperfPolicyCreateRequest" => Map.put(netperf_policy_request(), "required", ["name", "profile_id"]),
      "NetperfPolicyUpdateRequest" => netperf_policy_request(),
      "NetperfResponderCreateRequest" =>
        netperf_responder_request()
        |> put_in(["properties", "agent_uid"], %{"type" => "string", "minLength" => 1})
        |> Map.put("required", ["agent_uid", "name"]),
      "NetperfResponderUpdateRequest" => netperf_responder_request(),
      "NetperfProfileCreateRequest" => Map.put(netperf_profile_request(), "required", ["name"]),
      "NetperfProfileUpdateRequest" => netperf_profile_request(),
      "NetperfRunRequest" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["sender_agent_id", "responder_agent_id", "target_address"],
        "properties" => %{
          "sender_agent_id" => %{"type" => "string"},
          "responder_agent_id" => %{"type" => "string"},
          "target_address" => %{"type" => "string"},
          "target_port" => %{"type" => "integer", "minimum" => 1, "maximum" => 65_535},
          "protocol" => %{"type" => "string", "enum" => ["tcp", "udp"]},
          "direction" => %{"type" => "string", "enum" => ["upload", "download", "bidirectional"]},
          "bandwidth_bps" => %{"type" => "integer", "minimum" => 100_000, "maximum" => 10_000_000_000},
          "duration_sec" => %{"type" => "integer", "minimum" => 1, "maximum" => 30},
          "omit_sec" => %{
            "type" => "integer",
            "minimum" => 0,
            "maximum" => 5,
            "description" => "Must be less than duration_sec. Defaults to min(1, duration_sec - 1)."
          },
          "parallel" => %{"type" => "integer", "minimum" => 1, "maximum" => 8},
          "packet_length" => %{"type" => "integer", "minimum" => 64, "maximum" => 65_507}
        }
      }
    }
  end

  defp netperf_policy_request do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "name" => %{"type" => "string"},
        "description" => %{"type" => "string", "nullable" => true},
        "enabled" => %{"type" => "boolean"},
        "mode" => %{"type" => "string", "enum" => ["hub_and_spoke", "hub_mesh"]},
        "profile_id" => %{"type" => "string", "format" => "uuid", "minLength" => 36, "maxLength" => 36},
        "responder_ids" => %{
          "type" => "array",
          "items" => %{"type" => "string", "format" => "uuid", "minLength" => 36, "maxLength" => 36}
        },
        "spoke_selector" => %{
          "type" => "object",
          "additionalProperties" => false,
          "description" => "Omit a filter to match every agent; null or empty filters are rejected.",
          "properties" => %{
            "partition_id" => %{"type" => "string", "minLength" => 1},
            "srql_query" => %{"type" => "string", "minLength" => 1},
            "agent_uids" => %{
              "type" => "array",
              "minItems" => 1,
              "items" => %{"type" => "string", "minLength" => 1}
            },
            "tags" => %{
              "type" => "object",
              "minProperties" => 1,
              "additionalProperties" => %{
                "oneOf" => [%{"type" => "string"}, %{"type" => "number"}, %{"type" => "boolean"}]
              }
            }
          }
        }
      }
    }
  end

  defp netperf_responder_request do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "name" => %{"type" => "string"},
        "enabled" => %{"type" => "boolean"},
        "advertise_address" => %{"type" => "string", "nullable" => true},
        "listen_port" => %{"type" => "integer", "minimum" => 1, "maximum" => 65_535},
        "udp_enabled" => %{"type" => "boolean"},
        "max_concurrent_sessions" => %{"type" => "integer", "minimum" => 1, "maximum" => 64},
        "max_total_bandwidth_bps" => %{
          "type" => "integer",
          "minimum" => 100_000,
          "maximum" => 100_000_000_000
        }
      }
    }
  end

  defp netperf_profile_request do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "name" => %{"type" => "string"},
        "description" => %{"type" => "string", "nullable" => true},
        "protocol" => %{"type" => "string", "enum" => ["tcp", "udp"]},
        "direction" => %{"type" => "string", "enum" => ["upload", "download", "bidirectional"]},
        "bandwidth_bps" => %{"type" => "integer", "minimum" => 100_000, "maximum" => 10_000_000_000},
        "duration_sec" => %{"type" => "integer", "minimum" => 1, "maximum" => 30},
        "omit_sec" => %{"type" => "integer", "minimum" => 0, "maximum" => 5},
        "parallel" => %{"type" => "integer", "minimum" => 1, "maximum" => 8},
        "packet_length" => %{"type" => "integer", "minimum" => 64, "maximum" => 65_507},
        "interval_seconds" => %{"type" => "integer", "minimum" => 60, "maximum" => 86_400}
      }
    }
  end

  defp op(summary, tag, opts) do
    status = Keyword.get(opts, :status, "200")
    response_schema = Keyword.get(opts, :response, "AnyObject")

    success =
      if response_schema do
        %{
          "description" => "Success",
          "content" => %{
            "application/json" => %{
              "schema" => %{"$ref" => "#/components/schemas/#{response_schema}"}
            }
          }
        }
      else
        %{"description" => "Success"}
      end

    base = %{
      "summary" => summary,
      "tags" => [tag],
      "security" => [%{"bearerAuth" => []}, %{"apiKeyAuth" => []}],
      "responses" => %{
        status => success,
        "400" => %{"description" => "Bad request"},
        "401" => %{"description" => "Authentication required"},
        "403" => %{"description" => "Forbidden"},
        "404" => %{"description" => "Not found"},
        "422" => %{"description" => "Validation error"}
      }
    }

    base
    |> maybe_put("description", Keyword.get(opts, :description))
    |> maybe_put("parameters", Keyword.get(opts, :params))
    |> maybe_put("requestBody", request_body(Keyword.get(opts, :body)))
  end

  defp id_param, do: %{"$ref" => "#/components/parameters/IdPathParam"}

  defp path_param(name, description) do
    %{
      "name" => name,
      "in" => "path",
      "required" => true,
      "description" => description,
      "schema" => %{"type" => "string"}
    }
  end

  defp request_body(nil), do: nil

  defp request_body(schema_name) do
    %{
      "required" => true,
      "content" => %{
        "application/json" => %{
          "schema" => %{"$ref" => "#/components/schemas/#{schema_name}"}
        }
      }
    }
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end

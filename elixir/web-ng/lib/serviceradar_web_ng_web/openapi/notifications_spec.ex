defmodule ServiceRadarWebNGWeb.OpenAPI.NotificationsSpec do
  @moduledoc false

  @base "/api/admin/notifications"

  def paths do
    %{}
    |> Map.merge(channel_paths())
    |> Map.merge(silence_paths())
    |> Map.merge(provider_paths())
    |> Map.merge(route_paths())
    |> Map.merge(escalation_paths())
    |> Map.merge(delivery_paths())
  end

  def schemas do
    %{
      "NotificationChannel" => channel_schema(),
      "NotificationChannelUpsert" => channel_upsert_schema(),
      "NotificationChannelTestSend" => %{
        "type" => "object",
        "properties" => %{
          "provider_id" => uuid(false),
          "provider_key" => %{"type" => "string"},
          "name" => %{"type" => "string"},
          "config" => obj(),
          "secrets" => obj(),
          "secret_refs" => obj(),
          "execution_route" => %{"type" => "string", "enum" => ["control_plane", "edge_agent"]},
          "agent_uid" => %{"type" => "string", "nullable" => true},
          "partition_id" => %{"type" => "string", "nullable" => true}
        }
      },
      "NotificationChannelTestSendResult" =>
        object(%{
          "status" => %{"type" => "string", "enum" => ["ok", "error"]},
          "headline" => %{"type" => "string"},
          "detail" => %{"type" => "string", "nullable" => true},
          "error_class" => %{"type" => "string", "nullable" => true},
          "summary" => obj(),
          "redaction_policy" => %{"type" => "string"}
        }),
      "NotificationSilence" => silence_schema(),
      "NotificationSilenceUpsert" => %{
        "type" => "object",
        "properties" => %{
          "name" => %{"type" => "string"},
          "comment" => %{"type" => "string", "nullable" => true},
          "matchers" => obj(),
          "rows" => %{"type" => "array", "items" => obj()},
          "combinator" => %{"type" => "string", "enum" => ["all", "any"]},
          "starts_at" => %{"type" => "string", "format" => "date-time"},
          "ends_at" => %{"type" => "string", "format" => "date-time"}
        }
      },
      "NotificationProvider" => provider_schema(),
      "NotificationProviderUpload" => %{
        "type" => "object",
        "required" => ["document"],
        "properties" => %{
          "document" => %{
            "description" => "Declarative provider YAML/JSON string or JSON object.",
            "oneOf" => [%{"type" => "string"}, obj()]
          },
          "dry_run" => %{"type" => "boolean"}
        }
      },
      "NotificationProviderVersion" =>
        object(%{
          "version" => %{"type" => "integer"},
          "definition" => obj(),
          "recorded_at" => %{"type" => "string", "format" => "date-time", "nullable" => true},
          "action" => %{"type" => "string"},
          "current" => %{"type" => "boolean"}
        }),
      "NotificationProviderVersionsResponse" =>
        object(%{
          "provider" => schema_ref("NotificationProvider"),
          "versions" => %{
            "type" => "array",
            "items" => schema_ref("NotificationProviderVersion")
          },
          "channels" => %{
            "type" => "array",
            "items" =>
              object(%{
                "id" => uuid(false),
                "name" => %{"type" => "string"},
                "enabled" => %{"type" => "boolean"}
              })
          }
        }),
      "NotificationProviderRollback" => %{
        "type" => "object",
        "required" => ["version"],
        "properties" => %{
          "version" => %{"type" => "integer", "minimum" => 1}
        }
      },
      "NotificationRoute" => route_schema(),
      "NotificationRouteUpsert" => %{
        "type" => "object",
        "properties" => %{
          "name" => %{"type" => "string"},
          "description" => %{"type" => "string", "nullable" => true},
          "priority" => %{"type" => "integer", "minimum" => 0},
          "match_expression" => obj(),
          "rows" => %{"type" => "array", "items" => obj()},
          "combinator" => %{"type" => "string", "enum" => ["all", "any"]},
          "escalation_policy_id" => uuid(false),
          "schedule_id" => uuid(true),
          "dedupe_key_template" => %{"type" => "string", "nullable" => true},
          "throttle_seconds" => %{"type" => "integer", "minimum" => 0, "nullable" => true},
          "group_wait_seconds" => %{"type" => "integer", "minimum" => 0},
          "group_interval_seconds" => %{"type" => "integer", "minimum" => 0, "nullable" => true},
          "continue" => %{"type" => "boolean"}
        }
      },
      "NotificationRouteReorder" => %{
        "type" => "object",
        "required" => ["route_ids"],
        "properties" => %{
          "route_ids" => %{"type" => "array", "items" => uuid(false)},
          "ordered_ids" => %{"type" => "array", "items" => uuid(false)},
          "routes" => %{
            "type" => "array",
            "items" =>
              object(%{
                "id" => uuid(false),
                "priority" => %{"type" => "integer", "minimum" => 0}
              })
          }
        }
      },
      "NotificationRoutePreviewRequest" => %{
        "type" => "object",
        "properties" => %{
          "alert_id" => uuid(false),
          "alert" => obj(),
          "id" => %{"type" => "string"},
          "title" => %{"type" => "string"},
          "description" => %{"type" => "string"},
          "severity" => %{"type" => "string"},
          "status" => %{"type" => "string"},
          "source_type" => %{"type" => "string"},
          "source_id" => %{"type" => "string"},
          "alert_type" => %{"type" => "string"},
          "service" => %{"type" => "string"},
          "device_uid" => %{"type" => "string"},
          "agent_uid" => %{"type" => "string"},
          "partition_id" => %{"type" => "string"},
          "rule_id" => %{"type" => "string"},
          "tags" => obj(),
          "metadata" => obj()
        }
      },
      "NotificationEscalationPolicy" =>
        object(%{
          "id" => uuid(false),
          "name" => %{"type" => "string"},
          "description" => %{"type" => "string", "nullable" => true},
          "enabled" => %{"type" => "boolean"},
          "repeat_count" => %{"type" => "integer", "minimum" => 0},
          "repeat_interval_seconds" => %{"type" => "integer", "nullable" => true},
          "resolve_notifies" => %{"type" => "boolean"},
          "steps" => %{
            "type" => "array",
            "items" => schema_ref("NotificationEscalationStep")
          },
          "edge_route_safety" => obj(),
          "inserted_at" => %{"type" => "string", "format" => "date-time", "nullable" => true},
          "updated_at" => %{"type" => "string", "format" => "date-time", "nullable" => true}
        }),
      "NotificationEscalationPolicyUpsert" => %{
        "type" => "object",
        "properties" => %{
          "name" => %{"type" => "string"},
          "description" => %{"type" => "string", "nullable" => true},
          "repeat_count" => %{"type" => "integer", "minimum" => 0},
          "repeat_interval_seconds" => %{"type" => "integer", "nullable" => true},
          "resolve_notifies" => %{"type" => "boolean"},
          "enabled" => %{"type" => "boolean"},
          "steps" => %{
            "type" => "array",
            "items" => schema_ref("NotificationEscalationStepUpsert")
          }
        }
      },
      "NotificationEscalationStep" =>
        object(%{
          "id" => uuid(false),
          "policy_id" => uuid(false),
          "step_number" => %{"type" => "integer"},
          "delay_seconds" => %{"type" => "integer"},
          "condition" => %{"type" => "string", "enum" => ["always", "if_unacknowledged"]},
          "channel_ids" => %{"type" => "array", "items" => uuid(false)},
          "step_channels" => %{
            "type" => "array",
            "items" => schema_ref("NotificationEscalationStepChannel")
          },
          "inserted_at" => %{"type" => "string", "format" => "date-time", "nullable" => true},
          "updated_at" => %{"type" => "string", "format" => "date-time", "nullable" => true}
        }),
      "NotificationEscalationStepUpsert" => %{
        "type" => "object",
        "properties" => %{
          "step_number" => %{"type" => "integer", "minimum" => 1},
          "delay_seconds" => %{"type" => "integer", "minimum" => 0},
          "condition" => %{"type" => "string", "enum" => ["always", "if_unacknowledged"]},
          "channel_ids" => %{"type" => "array", "items" => uuid(false)}
        }
      },
      "NotificationEscalationStepReorder" => %{
        "type" => "object",
        "required" => ["ordered_step_ids"],
        "properties" => %{
          "ordered_step_ids" => %{"type" => "array", "items" => uuid(false)},
          "step_ids" => %{"type" => "array", "items" => uuid(false)}
        }
      },
      "NotificationEscalationStepChannel" =>
        object(%{
          "id" => uuid(false),
          "step_id" => uuid(false),
          "channel_id" => uuid(false),
          "inserted_at" => %{"type" => "string", "format" => "date-time", "nullable" => true},
          "updated_at" => %{"type" => "string", "format" => "date-time", "nullable" => true},
          "channel" => obj()
        }),
      "NotificationEscalationStepChannelAttach" => %{
        "type" => "object",
        "properties" => %{
          "channel_id" => uuid(false),
          "channel_ids" => %{"type" => "array", "items" => uuid(false)}
        }
      },
      "NotificationDelivery" => delivery_schema(),
      "NotificationDeliveryMember" =>
        object(%{
          "id" => uuid(false),
          "delivery_id" => uuid(false),
          "alert_id" => uuid(false),
          "source_due_at" => %{"type" => "string", "format" => "date-time"},
          "alert_snapshot" => obj()
        })
    }
  end

  defp channel_paths do
    %{
      (@base <> "/channels") => %{
        "get" => op("List notification channels", "NotificationChannel", list: true),
        "post" =>
          op("Create a notification channel", "NotificationChannel", body: "NotificationChannelUpsert", status: "201")
      },
      (@base <> "/channels/test-send") => %{
        "post" =>
          op("Test-send an unsaved notification channel payload", "NotificationChannelTestSendResult",
            body: "NotificationChannelTestSend",
            description: "Performs SSRF validation via OutboundURLPolicy and writes zero database rows."
          )
      },
      (@base <> "/channels/{id}") => item_ops("notification channel", "NotificationChannel", "NotificationChannelUpsert"),
      (@base <> "/channels/{id}/enable") => %{
        "post" => op("Enable a notification channel", "NotificationChannel", parameters: [id_param()])
      },
      (@base <> "/channels/{id}/disable") => %{
        "post" => op("Disable a notification channel", "NotificationChannel", parameters: [id_param()])
      },
      (@base <> "/channels/{id}/test-send") => %{
        "post" =>
          op("Test-send a saved notification channel", "NotificationChannelTestSendResult",
            parameters: [id_param()],
            body: "NotificationChannelTestSend"
          )
      }
    }
  end

  defp silence_paths do
    %{
      (@base <> "/silences") => %{
        "get" => op("List notification silences", "NotificationSilence", list: true),
        "post" =>
          op("Create a notification silence", "NotificationSilence", body: "NotificationSilenceUpsert", status: "201")
      },
      (@base <> "/silences/{id}") => item_ops("notification silence", "NotificationSilence", "NotificationSilenceUpsert"),
      (@base <> "/silences/{id}/cancel") => %{
        "post" => op("Cancel a notification silence", "NotificationSilence", parameters: [id_param()])
      }
    }
  end

  defp provider_paths do
    %{
      (@base <> "/providers") => %{
        "get" => op("List notification providers", "NotificationProvider", list: true)
      },
      (@base <> "/providers/upload") => %{
        "post" =>
          op("Preview or upload a declarative notification provider", "NotificationProvider",
            body: "NotificationProviderUpload"
          )
      },
      (@base <> "/providers/{id}") => %{
        "get" => op("Get a notification provider", "NotificationProvider", parameters: [id_param()])
      },
      (@base <> "/providers/{id}/enable") => %{
        "post" => op("Activate a notification provider", "NotificationProvider", parameters: [id_param()])
      },
      (@base <> "/providers/{id}/disable") => %{
        "post" => op("Disable a notification provider", "NotificationProvider", parameters: [id_param()])
      },
      (@base <> "/providers/{id}/versions") => %{
        "get" => op("List provider contract versions", "NotificationProviderVersionsResponse", parameters: [id_param()])
      },
      (@base <> "/providers/{id}/rollback") => %{
        "post" =>
          op("Rollback a declarative notification provider to a prior version", "NotificationProvider",
            parameters: [id_param()],
            body: "NotificationProviderRollback"
          )
      }
    }
  end

  defp route_paths do
    %{
      (@base <> "/routes") => %{
        "get" => op("List notification routes", "NotificationRoute", list: true),
        "post" => op("Create a notification route", "NotificationRoute", body: "NotificationRouteUpsert", status: "201")
      },
      (@base <> "/routes/reorder") => %{
        "post" =>
          op("Reorder notification route priorities", "NotificationRoute", body: "NotificationRouteReorder", list: true)
      },
      (@base <> "/routes/preview") => %{
        "get" =>
          op("Preview notification routing for a synthetic alert", "AnyObject", parameters: route_preview_params()),
        "post" =>
          op("Preview notification routing for a synthetic alert payload", "AnyObject",
            body: "NotificationRoutePreviewRequest"
          )
      },
      (@base <> "/routes/{id}") => item_ops("notification route", "NotificationRoute", "NotificationRouteUpsert"),
      (@base <> "/routes/{id}/enable") => %{
        "post" => op("Enable a notification route", "NotificationRoute", parameters: [id_param()])
      },
      (@base <> "/routes/{id}/disable") => %{
        "post" => op("Disable a notification route", "NotificationRoute", parameters: [id_param()])
      }
    }
  end

  defp escalation_paths do
    policy_param = path_param("policy_id", "Escalation policy UUID")
    step_param = path_param("step_id", "Escalation step UUID")
    channel_param = path_param("channel_id", "Notification channel UUID")

    %{
      (@base <> "/escalation-policies") => %{
        "get" => op("List escalation policies", "NotificationEscalationPolicy", list: true),
        "post" =>
          op("Create an escalation policy", "NotificationEscalationPolicy",
            body: "NotificationEscalationPolicyUpsert",
            status: "201"
          )
      },
      (@base <> "/escalation-policies/{id}") =>
        item_ops("escalation policy", "NotificationEscalationPolicy", "NotificationEscalationPolicyUpsert"),
      (@base <> "/escalation-policies/{id}/enable") => %{
        "post" => op("Enable an escalation policy", "NotificationEscalationPolicy", parameters: [id_param()])
      },
      (@base <> "/escalation-policies/{id}/disable") => %{
        "post" => op("Disable an escalation policy", "NotificationEscalationPolicy", parameters: [id_param()])
      },
      (@base <> "/escalation-policies/{policy_id}/steps") => %{
        "get" => op("List escalation policy steps", "NotificationEscalationStep", parameters: [policy_param], list: true),
        "post" =>
          op("Create an escalation policy step", "NotificationEscalationStep",
            parameters: [policy_param],
            body: "NotificationEscalationStepUpsert",
            status: "201"
          )
      },
      (@base <> "/escalation-policies/{policy_id}/steps/reorder") => %{
        "post" =>
          op("Reorder escalation policy steps", "NotificationEscalationStep",
            parameters: [policy_param],
            body: "NotificationEscalationStepReorder",
            list: true
          )
      },
      (@base <> "/escalation-policies/{policy_id}/steps/{id}") =>
        item_ops(
          "escalation step",
          "NotificationEscalationStep",
          "NotificationEscalationStepUpsert",
          [policy_param, id_param()]
        ),
      (@base <> "/escalation-policies/{policy_id}/steps/{step_id}/channels") => %{
        "get" =>
          op("List channels attached to an escalation step", "NotificationEscalationStepChannel",
            parameters: [policy_param, step_param],
            list: true
          ),
        "post" =>
          op("Attach a channel to an escalation step", "NotificationEscalationStepChannel",
            parameters: [policy_param, step_param],
            body: "NotificationEscalationStepChannelAttach",
            status: "201"
          )
      },
      (@base <> "/escalation-policies/{policy_id}/steps/{step_id}/channels/{channel_id}") => %{
        "delete" =>
          op("Detach a channel from an escalation step", nil,
            parameters: [policy_param, step_param, channel_param],
            status: "204"
          )
      }
    }
  end

  defp delivery_paths do
    %{
      (@base <> "/deliveries") => %{
        "get" =>
          op("List notification deliveries", "NotificationDelivery", parameters: delivery_filter_params(), list: true)
      },
      (@base <> "/deliveries/{id}") => %{
        "get" =>
          op("Get notification delivery details with failover chain and grouped members", "NotificationDelivery",
            parameters: [id_param()]
          )
      }
    }
  end

  defp item_ops(label, schema_name, update_schema, params \\ [id_param()]) do
    %{
      "get" => op("Get #{label}", schema_name, parameters: params),
      "patch" => op("Update #{label}", schema_name, parameters: params, body: update_schema),
      "put" => op("Replace #{label}", schema_name, parameters: params, body: update_schema),
      "delete" => op("Delete #{label}", nil, parameters: params, status: "204")
    }
  end

  defp op(summary, schema_name, opts) do
    status = Keyword.get(opts, :status, "200")
    params = Keyword.get(opts, :parameters, [])
    body = Keyword.get(opts, :body)
    description = Keyword.get(opts, :description)
    list? = Keyword.get(opts, :list, false)

    response =
      case schema_name do
        nil ->
          %{"description" => "No Content"}

        name ->
          %{"description" => summary, "content" => %{"application/json" => %{"schema" => data_wrapper(name, list?)}}}
      end

    base = %{
      "tags" => ["Notifications"],
      "summary" => summary,
      "security" => [%{"bearerAuth" => []}, %{"apiKeyAuth" => []}],
      "responses" => %{
        status => response,
        "401" => error_response("Unauthorized"),
        "403" => error_response("Forbidden")
      }
    }

    base
    |> maybe_put("description", description)
    |> maybe_put("parameters", if(params == [], do: nil, else: params))
    |> maybe_put(
      "requestBody",
      body && %{"required" => true, "content" => %{"application/json" => %{"schema" => schema_ref(body)}}}
    )
  end

  defp data_wrapper(schema_name, true) do
    %{
      "type" => "object",
      "properties" => %{"data" => %{"type" => "array", "items" => schema_ref(schema_name)}}
    }
  end

  defp data_wrapper(schema_name, false) do
    %{"type" => "object", "properties" => %{"data" => schema_ref(schema_name)}}
  end

  defp error_response(desc) do
    %{"description" => desc, "content" => %{"application/json" => %{"schema" => schema_ref("Error")}}}
  end

  defp schema_ref(name), do: %{"$ref" => "#/components/schemas/#{name}"}

  defp id_param, do: %{"$ref" => "#/components/parameters/IdPathParam"}

  defp path_param(name, desc) do
    %{"name" => name, "in" => "path", "required" => true, "description" => desc, "schema" => uuid(false)}
  end

  defp route_preview_params do
    Enum.map(
      [
        "alert_id",
        "title",
        "severity",
        "status",
        "alert_type",
        "service",
        "device_uid",
        "agent_uid",
        "partition_id",
        "rule_id"
      ],
      fn name -> %{"name" => name, "in" => "query", "required" => false, "schema" => %{"type" => "string"}} end
    )
  end

  defp delivery_filter_params do
    Enum.map(
      [
        "alert_id",
        "channel_id",
        "route_id",
        "state",
        "suppression_reason",
        "execution_route",
        "payload_format",
        "provider_version",
        "is_test",
        "window",
        "limit"
      ],
      fn name -> %{"name" => name, "in" => "query", "required" => false, "schema" => %{"type" => "string"}} end
    )
  end

  defp channel_schema do
    object(%{
      "id" => uuid(false),
      "name" => %{"type" => "string"},
      "description" => %{"type" => "string", "nullable" => true},
      "provider_id" => uuid(false),
      "enabled" => %{"type" => "boolean"},
      "config" => obj(),
      "secret_refs" => obj(),
      "configured_secret_fields" => %{"type" => "array", "items" => %{"type" => "string"}},
      "execution_route" => %{"type" => "string", "enum" => ["control_plane", "edge_agent"]},
      "agent_uid" => %{"type" => "string", "nullable" => true},
      "partition_id" => %{"type" => "string", "nullable" => true},
      "fallback_channel_id" => uuid(true),
      "fail_closed" => %{"type" => "boolean"},
      "rate_limit_per_minute" => %{"type" => "integer"},
      "max_attempts" => %{"type" => "integer"},
      "health" => %{"type" => "string"}
    })
  end

  defp channel_upsert_schema do
    %{
      "type" => "object",
      "properties" => %{
        "name" => %{"type" => "string"},
        "description" => %{"type" => "string", "nullable" => true},
        "provider_id" => uuid(false),
        "provider_key" => %{"type" => "string"},
        "config" => obj(),
        "secrets" => obj(),
        "secret_refs" => obj(),
        "execution_route" => %{"type" => "string", "enum" => ["control_plane", "edge_agent"]},
        "agent_uid" => %{"type" => "string", "nullable" => true},
        "partition_id" => %{"type" => "string", "nullable" => true},
        "fallback_channel_id" => uuid(true),
        "fail_closed" => %{"type" => "boolean"},
        "rate_limit_per_minute" => %{"type" => "integer", "minimum" => 1},
        "max_attempts" => %{"type" => "integer", "minimum" => 1},
        "metadata" => obj()
      }
    }
  end

  defp silence_schema do
    object(%{
      "id" => uuid(false),
      "name" => %{"type" => "string"},
      "comment" => %{"type" => "string", "nullable" => true},
      "matchers" => obj(),
      "starts_at" => %{"type" => "string", "format" => "date-time"},
      "ends_at" => %{"type" => "string", "format" => "date-time"},
      "state" => %{"type" => "string"},
      "created_by_user_id" => uuid(true),
      "created_by" => %{"type" => "string", "nullable" => true}
    })
  end

  defp provider_schema do
    object(%{
      "id" => uuid(false),
      "provider_key" => %{"type" => "string"},
      "provider_type" => %{"type" => "string"},
      "display_name" => %{"type" => "string"},
      "description" => %{"type" => "string", "nullable" => true},
      "config_schema" => obj(),
      "definition" => %{"type" => "object", "nullable" => true},
      "definition_version" => %{"type" => "integer", "nullable" => true},
      "source" => %{"type" => "string"},
      "status" => %{"type" => "string"}
    })
  end

  defp route_schema do
    object(%{
      "id" => uuid(false),
      "name" => %{"type" => "string"},
      "description" => %{"type" => "string", "nullable" => true},
      "enabled" => %{"type" => "boolean"},
      "priority" => %{"type" => "integer"},
      "match_expression" => obj(),
      "escalation_policy_id" => uuid(true),
      "schedule_id" => uuid(true),
      "dedupe_key_template" => %{"type" => "string", "nullable" => true},
      "throttle_seconds" => %{"type" => "integer", "nullable" => true},
      "group_wait_seconds" => %{"type" => "integer"},
      "group_interval_seconds" => %{"type" => "integer", "nullable" => true},
      "continue" => %{"type" => "boolean"},
      "inserted_at" => %{"type" => "string", "format" => "date-time", "nullable" => true},
      "updated_at" => %{"type" => "string", "format" => "date-time", "nullable" => true}
    })
  end

  defp delivery_schema do
    object(%{
      "id" => uuid(false),
      "alert_id" => uuid(true),
      "alert_snapshot" => obj(),
      "route_id" => uuid(true),
      "policy_id" => uuid(true),
      "step_number" => %{"type" => "integer", "nullable" => true},
      "channel_id" => uuid(true),
      "originating_delivery_id" => uuid(true),
      "state" => %{"type" => "string"},
      "suppression_reason" => %{"type" => "string", "nullable" => true},
      "occurrence_count" => %{"type" => "integer"},
      "attempt_count" => %{"type" => "integer"},
      "is_test" => %{"type" => "boolean"},
      "execution_route" => %{"type" => "string", "nullable" => true}
    })
  end

  defp object(properties), do: %{"type" => "object", "properties" => properties}
  defp obj, do: %{"type" => "object", "additionalProperties" => true}
  defp uuid(nullable), do: %{"type" => "string", "format" => "uuid", "nullable" => nullable}

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)
end

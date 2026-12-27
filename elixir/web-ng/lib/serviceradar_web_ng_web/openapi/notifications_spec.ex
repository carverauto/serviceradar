defmodule ServiceRadarWebNGWeb.OpenAPI.NotificationsSpec do
  @moduledoc false

  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.DeliveryFilters
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Presentation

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
      "NotificationChannelCreate" =>
        channel_write_schema()
        |> put_in(["properties", "provider_id"], uuid(false))
        |> Map.put("required", ["name", "provider_id"]),
      "NotificationChannelUpdate" => channel_write_schema(),
      "NotificationChannelTestSend" => %{
        "type" => "object",
        "required" => ["provider_id"],
        "properties" => %{
          "provider_id" => uuid(false),
          "config" => obj(),
          "secrets" => obj()
        }
      },
      "NotificationChannelSavedTestSend" =>
        object(%{
          "data" => schema_ref("NotificationDelivery"),
          "outcome" =>
            object(%{
              "result" => %{"type" => "string", "enum" => ["sent", "suppressed", "failed", "dispatching"]}
            })
        }),
      "NotificationChannelSavedTestSendRefused" =>
        object(%{
          "error" => %{"type" => "string", "enum" => ["rate_limited", "dispatch_failed"]},
          "message" => %{"type" => "string"},
          "retry_at" => %{
            "type" => "string",
            "format" => "date-time",
            "description" => "When the channel's rate limit admits another send; present only for rate_limited"
          },
          "data" => schema_ref("NotificationDelivery")
        }),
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
      "NotificationSilenceCreate" => Map.put(silence_write_schema(), "required", ["comment", "ends_at"]),
      "NotificationSilenceUpdate" => silence_write_schema(),
      "NotificationProvider" => provider_schema(),
      "NotificationProviderUpload" => %{
        "type" => "object",
        "required" => ["document"],
        "properties" => %{
          "document" => %{
            "description" => "Declarative provider YAML/JSON document string.",
            "type" => "string"
          }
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
      "NotificationRouteCreate" => Map.put(route_write_schema(), "required", ["name", "escalation_policy_id"]),
      "NotificationRouteUpdate" => route_write_schema(),
      "NotificationRouteReorder" => %{
        "type" => "object",
        "required" => ["route_ids"],
        "description" => "Must list every notification route exactly once, as returned by the route index.",
        "properties" => %{
          "route_ids" => %{"type" => "array", "items" => uuid(false)}
        }
      },
      "NotificationRoutePreviewRequest" => %{
        "type" => "object",
        "properties" => %{
          "alert_id" => uuid(false),
          "alert" => obj()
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
          "edge_route_safety" => Map.put(obj(), "nullable", true),
          "inserted_at" => %{"type" => "string", "format" => "date-time", "nullable" => true},
          "updated_at" => %{"type" => "string", "format" => "date-time", "nullable" => true}
        }),
      "NotificationEscalationPolicyCreate" => Map.put(policy_write_schema(), "required", ["name"]),
      "NotificationEscalationPolicyUpdate" => policy_write_schema(),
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
        "description" => "A new step is appended after the last one; use the reorder operation to change positions.",
        "properties" => %{
          "delay_seconds" => %{"type" => "integer", "minimum" => 0},
          "condition" => %{"type" => "string", "enum" => ["always", "if_unacknowledged"]}
        }
      },
      "NotificationEscalationStepReorder" => %{
        "type" => "object",
        "required" => ["ordered_step_ids"],
        "properties" => %{
          "ordered_step_ids" => %{"type" => "array", "items" => uuid(false)}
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
        "required" => ["channel_id"],
        "properties" => %{
          "channel_id" => uuid(false)
        }
      },
      "NotificationDelivery" => delivery_schema(),
      "NotificationDeliveryMember" =>
        object(%{
          "id" => uuid(false),
          "delivery_id" => uuid(false),
          "alert_id" => uuid(false),
          "source_due_at" => %{"type" => "string", "format" => "date-time"},
          "alert_snapshot" => obj(),
          "outcome" =>
            object(%{
              "state" => %{"type" => "string"},
              "suppression_reason" => %{"type" => "string", "nullable" => true},
              "error_class" => %{"type" => "string", "nullable" => true},
              "error_message" => %{"type" => "string", "nullable" => true},
              "attempt_count" => %{"type" => "integer"},
              "finished_at" => %{"type" => "string", "format" => "date-time", "nullable" => true}
            }),
          "inserted_at" => %{"type" => "string", "format" => "date-time", "nullable" => true},
          "updated_at" => %{"type" => "string", "format" => "date-time", "nullable" => true}
        }),
      "NotificationDeliveryDetail" =>
        object(%{
          "data" => schema_ref("NotificationDelivery"),
          "failover_chain" =>
            object(%{
              "origin" => Map.put(delivery_schema(), "nullable", true),
              "successors" => %{"type" => "array", "items" => schema_ref("NotificationDelivery")}
            }),
          "members" => %{"type" => "array", "items" => schema_ref("NotificationDeliveryMember")}
        })
    }
  end

  defp channel_paths do
    %{
      (@base <> "/channels") => %{
        "get" => op("List notification channels", "NotificationChannel", list: true),
        "post" =>
          op("Create a notification channel", "NotificationChannel",
            body: "NotificationChannelCreate",
            status: "201",
            responses: %{"422" => save_rejected_response()}
          )
      },
      (@base <> "/channels/test-send") => %{
        "post" =>
          op("Test-send an unsaved notification channel payload", "NotificationChannelTestSendResult",
            body: "NotificationChannelTestSend",
            description: "Performs SSRF validation via OutboundURLPolicy and writes zero database rows."
          )
      },
      (@base <> "/channels/{id}") =>
        "notification channel"
        |> item_ops("NotificationChannel", "NotificationChannelUpdate")
        |> put_in(["patch", "responses", "422"], save_rejected_response()),
      (@base <> "/channels/{id}/enable") => %{
        "post" =>
          op("Enable a notification channel", "NotificationChannel",
            parameters: [id_param()],
            responses: %{"422" => save_rejected_response()}
          )
      },
      (@base <> "/channels/{id}/disable") => %{
        "post" => op("Disable a notification channel", "NotificationChannel", parameters: [id_param()])
      },
      (@base <> "/channels/{id}/test-send") => %{
        "post" =>
          op("Test-send a saved notification channel", nil,
            parameters: [id_param()],
            description:
              "Records an auditable test delivery and dispatches it like a real notification: the channel's " <>
                "execution route, rate limit and saved credentials apply. A test send is never queued or retried: " <>
                "an exhausted rate limit answers 429 with retry_at, and 202 means only that an edge agent is " <>
                "still dispatching it.",
            responses: %{
              "200" => saved_test_response("Test delivery settled as sent, suppressed or failed"),
              "202" => saved_test_response("Test delivery handed to the edge agent and still dispatching"),
              "429" =>
                saved_test_refused_response(
                  "The channel's rate limit is exhausted (rate_limited); the test delivery is cancelled, not retried"
                ),
              "500" =>
                saved_test_refused_response(
                  "The test delivery could not be dispatched (dispatch_failed); it is cancelled if it was never attempted"
                )
            }
          )
      }
    }
  end

  defp silence_paths do
    %{
      (@base <> "/silences") => %{
        "get" => op("List notification silences", "NotificationSilence", list: true),
        "post" =>
          op("Create a notification silence", "NotificationSilence", body: "NotificationSilenceCreate", status: "201")
      },
      (@base <> "/silences/{id}") =>
        item_ops("notification silence", "NotificationSilence", "NotificationSilenceUpdate"),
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
          op("Upload or replace a declarative notification provider", "NotificationProvider",
            body: "NotificationProviderUpload",
            status: "201",
            responses: %{
              "200" => data_response("Replaced an existing declarative provider", "NotificationProvider"),
              "409" => error_response("The provider definition changed while this upload was being applied")
            }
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
            body: "NotificationProviderRollback",
            responses: %{
              "404" =>
                error_response("No superseded version with that number; the current version is not a rollback target"),
              "409" => error_response("The provider definition changed while this rollback was being applied")
            }
          )
      }
    }
  end

  defp route_paths do
    %{
      (@base <> "/routes") => %{
        "get" =>
          op("List notification routes", "NotificationRoute",
            list: true,
            description: "Returns every route in priority order without pagination, so the result can seed a reorder."
          ),
        "post" => op("Create a notification route", "NotificationRoute", body: "NotificationRouteCreate", status: "201")
      },
      (@base <> "/routes/reorder") => %{
        "post" =>
          op("Reorder notification route priorities", "NotificationRoute", body: "NotificationRouteReorder", list: true)
      },
      (@base <> "/routes/preview") => %{
        "post" =>
          op("Preview notification routing for a synthetic alert payload", "AnyObject",
            body: "NotificationRoutePreviewRequest"
          )
      },
      (@base <> "/routes/{id}") => item_ops("notification route", "NotificationRoute", "NotificationRouteUpdate"),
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
            body: "NotificationEscalationPolicyCreate",
            status: "201"
          )
      },
      (@base <> "/escalation-policies/{id}") =>
        "escalation policy"
        |> item_ops("NotificationEscalationPolicy", "NotificationEscalationPolicyUpdate")
        |> put_in(
          ["delete", "responses", "409"],
          error_response("Escalation policy is referenced by one or more notification routes")
        ),
      (@base <> "/escalation-policies/{id}/enable") => %{
        "post" => op("Enable an escalation policy", "NotificationEscalationPolicy", parameters: [id_param()])
      },
      (@base <> "/escalation-policies/{id}/disable") => %{
        "post" => op("Disable an escalation policy", "NotificationEscalationPolicy", parameters: [id_param()])
      },
      (@base <> "/escalation-policies/{policy_id}/steps") => %{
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
        "escalation step"
        |> item_ops("NotificationEscalationStep", "NotificationEscalationStepUpsert", [policy_param, id_param()])
        |> Map.delete("get"),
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
          op("Get notification delivery details with failover chain and grouped members", nil,
            parameters: [id_param()],
            responses: %{
              "200" => %{
                "description" => "Delivery with failover chain and grouped members",
                "content" => %{"application/json" => %{"schema" => schema_ref("NotificationDeliveryDetail")}}
              }
            }
          )
      }
    }
  end

  defp item_ops(label, schema_name, update_schema, params \\ [id_param()]) do
    %{
      "get" => op("Get #{label}", schema_name, parameters: params),
      "patch" => op("Update #{label}", schema_name, parameters: params, body: update_schema),
      "delete" => op("Delete #{label}", nil, parameters: params, status: "204")
    }
  end

  defp op(summary, schema_name, opts) do
    status = Keyword.get(opts, :status, "200")
    params = Keyword.get(opts, :parameters, [])
    body = Keyword.get(opts, :body)
    description = Keyword.get(opts, :description)
    list? = Keyword.get(opts, :list, false)
    extra_responses = Keyword.get(opts, :responses, %{})

    primary =
      case schema_name do
        nil -> %{status => %{"description" => "No Content"}}
        name -> %{status => data_response(summary, name, list?)}
      end

    base = %{
      "tags" => ["Notifications"],
      "summary" => summary,
      "security" => [%{"bearerAuth" => []}, %{"apiKeyAuth" => []}],
      "responses" =>
        primary
        |> Map.merge(extra_responses)
        |> Map.merge(%{
          "401" => error_response("Unauthorized"),
          "403" => error_response("Forbidden")
        })
    }

    base
    |> maybe_put("description", description)
    |> maybe_put("parameters", if(params == [], do: nil, else: params))
    |> maybe_put(
      "requestBody",
      body && %{"required" => true, "content" => %{"application/json" => %{"schema" => schema_ref(body)}}}
    )
  end

  defp data_response(desc, schema_name, list? \\ false) do
    %{"description" => desc, "content" => %{"application/json" => %{"schema" => data_wrapper(schema_name, list?)}}}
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

  defp saved_test_response(desc) do
    %{
      "description" => desc,
      "content" => %{"application/json" => %{"schema" => schema_ref("NotificationChannelSavedTestSend")}}
    }
  end

  defp saved_test_refused_response(desc) do
    %{
      "description" => desc,
      "content" => %{"application/json" => %{"schema" => schema_ref("NotificationChannelSavedTestSendRefused")}}
    }
  end

  defp save_rejected_response do
    error_response(
      "The saved configuration is refused: a URL fails the outbound URL policy (outbound_url_refused), " <>
        "or the provider's transport would always reject it (invalid_configuration)"
    )
  end

  defp error_response(desc) do
    %{"description" => desc, "content" => %{"application/json" => %{"schema" => schema_ref("Error")}}}
  end

  defp schema_ref(name), do: %{"$ref" => "#/components/schemas/#{name}"}

  defp id_param, do: %{"$ref" => "#/components/parameters/IdPathParam"}

  defp path_param(name, desc) do
    %{"name" => name, "in" => "path", "required" => true, "description" => desc, "schema" => uuid(false)}
  end

  defp delivery_filter_params do
    [
      {"alert_id", uuid(false)},
      {"channel_id", uuid(false)},
      {"route_id", uuid(false)},
      {"state", string_enum(Presentation.delivery_states())},
      {"suppression_reason", string_enum(Presentation.suppression_reasons())},
      {"execution_route", string_enum(Presentation.execution_routes())},
      {"payload_format", string_enum(Presentation.payload_formats())},
      {"provider_version", %{"type" => "integer", "minimum" => 1}},
      {"is_test", %{"type" => "boolean"}},
      {"window", string_enum(Enum.map(DeliveryFilters.window_options(), &elem(&1, 1)))},
      {"limit", %{"type" => "integer", "minimum" => 1}}
    ]
    |> Enum.map(fn {name, schema} -> %{"name" => name, "in" => "query", "required" => false, "schema" => schema} end)
  end

  defp string_enum(values), do: %{"type" => "string", "enum" => Enum.map(values, &to_string/1)}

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
      "rate_limit_per_minute" => %{"type" => "integer", "nullable" => true},
      "max_attempts" => %{"type" => "integer"},
      "health" => %{"type" => "string"}
    })
  end

  defp channel_write_schema do
    %{
      "type" => "object",
      "properties" => %{
        "name" => %{"type" => "string"},
        "description" => %{"type" => "string", "nullable" => true},
        "config" => obj(),
        "secrets" => obj(),
        "secret_refs" => obj(),
        "execution_route" => %{"type" => "string", "enum" => ["control_plane", "edge_agent"]},
        "agent_uid" => %{"type" => "string", "nullable" => true},
        "fallback_channel_id" => uuid(true),
        "fail_closed" => %{"type" => "boolean"},
        "rate_limit_per_minute" => %{"type" => "integer", "minimum" => 1, "nullable" => true},
        "max_attempts" => %{"type" => "integer", "minimum" => 1},
        "metadata" => obj()
      }
    }
  end

  defp silence_write_schema do
    object(%{
      "name" => %{"type" => "string", "nullable" => true},
      "comment" => %{"type" => "string"},
      "matchers" => obj(),
      "starts_at" => %{"type" => "string", "format" => "date-time"},
      "ends_at" => %{"type" => "string", "format" => "date-time"}
    })
  end

  defp route_write_schema do
    object(%{
      "name" => %{"type" => "string"},
      "description" => %{"type" => "string", "nullable" => true},
      "priority" => %{"type" => "integer", "minimum" => 0},
      "match_expression" => obj(),
      "escalation_policy_id" => uuid(false),
      "schedule_id" => uuid(true),
      "dedupe_key_template" => %{"type" => "string", "nullable" => true},
      "throttle_seconds" => %{"type" => "integer", "minimum" => 0, "nullable" => true},
      "group_wait_seconds" => %{"type" => "integer", "minimum" => 0},
      "group_interval_seconds" => %{"type" => "integer", "minimum" => 0, "nullable" => true},
      "continue" => %{"type" => "boolean"}
    })
  end

  defp policy_write_schema do
    object(%{
      "name" => %{"type" => "string"},
      "description" => %{"type" => "string", "nullable" => true},
      "repeat_count" => %{"type" => "integer", "minimum" => 0},
      "repeat_interval_seconds" => %{"type" => "integer", "nullable" => true},
      "resolve_notifies" => %{"type" => "boolean"},
      "enabled" => %{"type" => "boolean"}
    })
  end

  defp silence_schema do
    object(%{
      "id" => uuid(false),
      "name" => %{"type" => "string", "nullable" => true},
      "comment" => %{"type" => "string"},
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
      "definition" => %{
        "type" => "object",
        "nullable" => true,
        "description" =>
          "Stored declarative definition. Omitted from index and show unless the caller holds notifications.providers.manage."
      },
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
      "escalation_policy_id" => uuid(false),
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

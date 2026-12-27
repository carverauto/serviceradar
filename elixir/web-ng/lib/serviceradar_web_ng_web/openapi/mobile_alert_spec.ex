defmodule ServiceRadarWebNGWeb.OpenAPI.MobileAlertSpec do
  @moduledoc "OpenAPI 3.0 definitions of the mobile apps' alert actions. See `MobileSpec`."

  import ServiceRadarWebNGWeb.OpenAPI.MobileSchemas

  alias OpenApiSpex.Operation
  alias OpenApiSpex.PathItem
  alias OpenApiSpex.Schema
  alias ServiceRadarWebNG.AlertActions

  @spec paths(String.t()) :: map()
  def paths(tag) do
    %{
      "/api/mobile/v1/alerts/{id}/acknowledge" => %PathItem{
        post: operation(tag, "acknowledgeMobileAlert", "Acknowledge an alert")
      },
      "/api/mobile/v1/alerts/{id}/snooze" => %PathItem{
        post: %{
          operation(tag, "snoozeMobileAlert", "Send no notifications for an alert for some time")
          | requestBody: body("MobileAlertSnoozeRequest")
        }
      },
      "/api/mobile/v1/alerts/{id}/unsnooze" => %PathItem{
        post: operation(tag, "unsnoozeMobileAlert", "End the snooze of an alert")
      },
      "/api/mobile/v1/alerts/{id}/resolve" => %PathItem{
        post: operation(tag, "resolveMobileAlert", "Resolve an alert")
      },
      "/api/mobile/v1/alerts/bulk/acknowledge" => %PathItem{
        post: bulk_operation(tag, "bulkAcknowledgeMobileAlerts", "Acknowledge alerts in bulk", "MobileAlertBulkRequest")
      },
      "/api/mobile/v1/alerts/bulk/snooze" => %PathItem{
        post: bulk_operation(tag, "bulkSnoozeMobileAlerts", "Snooze alerts in bulk", "MobileAlertBulkSnoozeRequest")
      },
      "/api/mobile/v1/alerts/bulk/unsnooze" => %PathItem{
        post:
          bulk_operation(
            tag,
            "bulkUnsnoozeMobileAlerts",
            "End the snooze of alerts in bulk",
            "MobileAlertBulkUnsnoozeRequest"
          )
      }
    }
  end

  @spec schemas() :: %{String.t() => Schema.t()}
  def schemas do
    %{
      "MobileAlertSnoozeRequest" => object(%{duration: one_of(Enum.map(AlertActions.snooze_options(), & &1.value))}),
      "MobileAlertBulkRequest" => %{
        object(%{alert_ids: alert_ids(), note: string()})
        | required: [:alert_ids],
          additionalProperties: false
      },
      "MobileAlertBulkUnsnoozeRequest" => %{
        object(%{alert_ids: alert_ids()})
        | required: [:alert_ids],
          additionalProperties: false
      },
      "MobileAlertBulkSnoozeRequest" => %{
        object(%{
          alert_ids: alert_ids(),
          duration: one_of(Enum.map(AlertActions.snooze_options(), & &1.value) ++ [AlertActions.custom_snooze_value()]),
          custom_minutes: %Schema{
            description:
              "Required with, and accepted only with, duration custom: #{AlertActions.min_custom_snooze_minutes()}..#{AlertActions.max_custom_snooze_minutes()} minutes, as an integer or a decimal string",
            oneOf: [
              %Schema{
                type: :integer,
                minimum: AlertActions.min_custom_snooze_minutes(),
                maximum: AlertActions.max_custom_snooze_minutes()
              },
              %Schema{type: :string, pattern: "^[0-9]+$"}
            ]
          },
          note: string()
        })
        | required: [:alert_ids, :duration],
          additionalProperties: false
      },
      "MobileAlertBulkResult" =>
        object(%{
          succeeded: array(canonical_uuid()),
          failed: array(object(%{id: string(), reason: string()}))
        }),
      "MobileAlertChange" =>
        object(%{
          applied: %Schema{
            type: :boolean,
            description: "False when the state of the alert no longer allows the action. The alert is then as it is now."
          },
          alert: alert()
        })
    }
  end

  defp alert_ids do
    %Schema{
      type: :array,
      minItems: 1,
      maxItems: AlertActions.bulk_limit(),
      items: canonical_uuid(),
      description: "At most #{AlertActions.bulk_limit()} distinct alert IDs; duplicates are ignored."
    }
  end

  defp canonical_uuid do
    %Schema{type: :string, format: :uuid, minLength: 36, maxLength: 36}
  end

  defp operation(tag, id, summary) do
    %Operation{
      operationId: id,
      summary: summary,
      tags: [tag],
      parameters: [path_parameter(:id, "The alert's id")],
      responses:
        Map.merge(signed_in_errors(), %{
          200 => json_response("The alert after the action", "MobileAlertChange"),
          400 => json_response("A parameter is not valid", "MobileError"),
          403 =>
            json_response("The user may not change alerts, or the token's scope does not allow this route", "MobileError"),
          404 => json_response("It does not exist, or the user may not see it", "MobileError"),
          503 => json_response("The alert was not changed. Try again.", "MobileError")
        })
    }
  end

  defp alert do
    object(%{
      id: uuid(),
      title: string(),
      description: nullable(string()),
      severity: string("New values may appear"),
      status: string("New values may appear"),
      source_type: nullable(string()),
      device_uid: nullable(string()),
      agent_uid: nullable(string()),
      metric_name: nullable(string()),
      metric_value: nullable(number()),
      threshold_value: nullable(number()),
      comparison: nullable(string()),
      triggered_at: instant(),
      acknowledged_at: instant(),
      acknowledged_by: nullable(string()),
      resolved_at: instant(),
      resolved_by: nullable(string()),
      resolution_note: nullable(string()),
      escalated_at: instant(),
      escalation_reason: nullable(string()),
      snooze_until: instant()
    })
  end

  defp bulk_operation(tag, id, summary, body_schema) do
    %Operation{
      operationId: id,
      summary: summary,
      tags: [tag],
      requestBody: body(body_schema),
      responses:
        Map.merge(signed_in_errors(), %{
          200 => json_response("Bulk alert action result", "MobileAlertBulkResult"),
          400 => json_response("A parameter is not valid", "MobileError"),
          403 =>
            json_response("The user may not change alerts, or the token's scope does not allow this route", "MobileError")
        })
    }
  end

  defp instant, do: nullable(%Schema{type: :string, format: :"date-time"})
end

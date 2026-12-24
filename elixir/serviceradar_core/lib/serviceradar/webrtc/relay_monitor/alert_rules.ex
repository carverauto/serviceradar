defmodule ServiceRadar.WebRTC.RelayMonitor.AlertRules do
  @moduledoc """
  The built-in alert rules on the metrics of the TURN relays.

  `ServiceRadar.Observability.RuleSeeder` seeds them on installations that monitor a relay.
  Each rule fires on three samples over its limit within five minutes, so one burst, one
  lost answer or a short restart opens nothing. Operators change limits in the rule.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Observability.StatefulAlertRule
  alias ServiceRadar.Observability.StatefulAlertRuleState
  alias ServiceRadar.WebRTC.RelayMonitor.Samples

  require Ash.Query

  # Freezes and repeated keyframes are visible from about 1% loss. A relay within its
  # rating drops at most 0.1%.
  @max_drop_percent 1
  # An ICE restart opens a viewer's new ports before the old ones expire, so a range
  # that is nearly full already refuses viewers when many restart together.
  @max_ports_used_percent 80

  @doc "The rule templates, in the form `RuleSeeder` seeds."
  @spec templates() :: [map()]
  def templates do
    [
      template(%{
        name: "webrtc_relay_receive_drops",
        description:
          "Open one incident per TURN relay and socket class when its receive buffers overflow, and clear it when the drop share is below the limit again.",
        figure: "receive_drop_percent",
        condition: %{"comparison" => "gt", "threshold" => @max_drop_percent},
        group_by: ["relay_address", "socket_class"],
        log_name: "alert.webrtc.relay.receive_drops",
        message:
          "TURN relay {pod} ({relay_address}) dropped {drop_share} of the datagrams received on its {socket_class} sockets",
        title: "TURN relay drops media"
      }),
      template(%{
        name: "webrtc_relay_ports_in_use",
        description:
          "Open one incident per TURN relay when its relay port range is nearly used up, and clear it when ports are free again.",
        figure: "ports_used_percent",
        condition: %{"comparison" => "gt", "threshold" => @max_ports_used_percent},
        group_by: ["relay_address"],
        log_name: "alert.webrtc.relay.ports_in_use",
        message: "TURN relay {pod} ({relay_address}) has {relay_ports} relay ports in use",
        title: "TURN relay is running out of ports"
      }),
      template(%{
        name: "webrtc_relay_health_unknown",
        description:
          "Open one incident per TURN relay when core cannot read its status in three intervals, and clear it when the relay answers again or is no longer in service.",
        figure: "health_unknown",
        condition: %{"comparison" => "gte", "threshold" => 1},
        group_by: ["relay_address"],
        log_name: "alert.webrtc.relay.health_unknown",
        message: "The health of TURN relay {pod} ({relay_address}) is unknown: {unknown_reason}",
        title: "TURN relay health unknown"
      })
    ]
  end

  @doc """
  The addresses of the relays these rules have an open incident for.
  """
  @spec relays_with_open_incidents() :: {:ok, [String.t()]} | {:error, term()}
  def relays_with_open_incidents do
    opts = [actor: SystemActor.system(:webrtc_relay_monitor)]
    names = Enum.map(templates(), & &1.name)

    with {:ok, rules} <-
           StatefulAlertRule
           |> Ash.Query.for_read(:read, %{}, opts)
           |> Ash.Query.filter(name in ^names)
           |> Ash.read([page: false] ++ opts),
         {:ok, states} <-
           StatefulAlertRuleState
           |> Ash.Query.for_read(:read, %{}, opts)
           |> Ash.Query.filter(rule_id in ^Enum.map(rules, & &1.id) and not is_nil(alert_id))
           |> Ash.read([page: false] ++ opts) do
      {:ok,
       for(%{group_values: %{"relay_address" => address}} <- states, uniq: true, do: address)}
    end
  end

  defp template(rule) do
    %{
      name: rule.name,
      managed: true,
      template_version: 1,
      description: rule.description,
      priority: 40,
      enabled: true,
      signal: :metric,
      match: %{
        "metric_type" => Samples.metric_type(),
        "metric_name" => Samples.metric_name(rule.figure),
        "condition" => rule.condition
      },
      group_by: rule.group_by,
      threshold: 3,
      window_seconds: 300,
      bucket_seconds: 60,
      cooldown_seconds: 300,
      renotify_seconds: 21_600,
      event: %{"log_name" => rule.log_name, "message" => rule.message},
      alert: %{"title" => rule.title, "severity" => "warning"}
    }
  end
end

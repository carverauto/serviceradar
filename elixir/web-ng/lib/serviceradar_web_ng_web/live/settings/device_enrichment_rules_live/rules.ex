defmodule ServiceRadarWebNGWeb.Settings.DeviceEnrichmentRulesLive.Rules do
  @moduledoc false
  import Phoenix.Component
  import Phoenix.LiveView

  alias ServiceRadar.Events.AuditWriter
  alias ServiceRadar.Inventory.DeviceEnrichmentRules
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Settings.DeviceEnrichmentRulesLive.RuleFiles

  require Logger

  @default_rules_dir "/var/lib/serviceradar/rules/device-enrichment"

  def can_manage?(scope), do: RBAC.can?(scope, "settings.networks.manage")

  def normalize_simulation_update(update) do
    metadata =
      case Map.get(update, "metadata") || Map.get(update, :metadata) do
        map when is_map(map) -> map
        _ -> %{}
      end

    %{
      hostname: Map.get(update, "hostname") || Map.get(update, :hostname) || "",
      source: Map.get(update, "source") || Map.get(update, :source) || "mapper",
      metadata: metadata
    }
  end

  def apply_rules_now do
    case ServiceRadar.Cluster.ClusterStatus.find_coordinator() do
      nil ->
        {:error, :no_coordinator}

      coordinator_node ->
        case :rpc.call(
               coordinator_node,
               DeviceEnrichmentRules,
               :reload_cluster,
               [],
               10_000
             ) do
          {:ok, nodes} when is_list(nodes) ->
            {:ok, nodes}

          {:error, details} ->
            {:error, details}

          {:badrpc, reason} ->
            {:error, reason}

          other ->
            {:error, {:unexpected_response, other}}
        end
    end
  rescue
    e -> {:error, {:exception, e}}
  end

  def rules_dir do
    Application.get_env(:serviceradar_web_ng, :device_enrichment_rules_dir, @default_rules_dir)
  end

  def record_rules_audit(socket, operation, file_name, details) do
    actor = actor_from_scope(socket.assigns.current_scope)

    payload =
      details
      |> Map.put_new(:operation, to_string(operation))
      |> Map.put_new(:rule_file, file_name)

    :ok =
      AuditWriter.write_async(
        action: audit_action(operation),
        resource_type: "device_enrichment_rules",
        resource_id: to_string(file_name || "all"),
        resource_name: to_string(file_name || "all"),
        actor: actor,
        details: payload
      )

    :ok
  rescue
    error ->
      Logger.warning("Failed to write device enrichment audit event: #{inspect(error)}")
      :ok
  end

  defp audit_action(:create_file), do: :create
  defp audit_action(:activate_file), do: :update
  defp audit_action(:deactivate_file), do: :update
  defp audit_action(:delete_file), do: :delete
  defp audit_action(:save_rule), do: :update
  defp audit_action(:delete_rule), do: :update
  defp audit_action(:duplicate_rule), do: :update
  defp audit_action(:move_rule), do: :update
  defp audit_action(:apply_now), do: :update
  defp audit_action(:import_yaml), do: :update
  defp audit_action(:export_yaml), do: :read

  defp actor_from_scope(%{user: user}) when is_map(user) do
    %{
      id: Map.get(user, :id) || Map.get(user, "id"),
      email: Map.get(user, :email) || Map.get(user, "email")
    }
  end

  defp actor_from_scope(_), do: nil

  def rules_change_summary(before_rules, after_rules) do
    %{
      before_count: length(before_rules),
      after_count: length(after_rules),
      before_fingerprint: rules_fingerprint(before_rules),
      after_fingerprint: rules_fingerprint(after_rules)
    }
  end

  defp rules_fingerprint(rules) do
    rules
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  def parse_index(index) when is_binary(index) do
    case Integer.parse(index) do
      {parsed, ""} -> parsed
      _ -> -1
    end
  end

  def parse_index(index) when is_integer(index), do: index
  def parse_index(_), do: -1

  def remove_rule_at(rules, idx) when idx >= 0 do
    if idx < length(rules) do
      {:ok, List.delete_at(rules, idx)}
    else
      {:error, "Rule not found"}
    end
  end

  def remove_rule_at(_rules, _idx), do: {:error, "Rule not found"}

  def upsert_rule(rules, nil, rule), do: {:ok, rules ++ [rule]}

  def upsert_rule(rules, idx, rule) when is_integer(idx) and idx >= 0 do
    if idx < length(rules) do
      {:ok, List.replace_at(rules, idx, rule)}
    else
      {:error, "Rule not found"}
    end
  end

  def upsert_rule(_rules, _idx, _rule), do: {:error, "Rule not found"}

  def move_rule(socket, idx, direction) when idx >= 0 and direction in [-1, 1] do
    target = idx + direction
    rules = socket.assigns.rules

    cond do
      is_nil(socket.assigns.selected_file) ->
        {:noreply, put_flash(socket, :error, "Select a file first")}

      socket.assigns.selected_file_source != :override ->
        {:noreply, put_flash(socket, :error, "Built-in files are read-only")}

      socket.assigns.selected_file_state != :active ->
        {:noreply, put_flash(socket, :error, "File is inactive. Activate it before editing.")}

      idx >= length(rules) or target < 0 or target >= length(rules) ->
        {:noreply, socket}

      true ->
        swapped =
          rules
          |> List.replace_at(idx, Enum.at(rules, target))
          |> List.replace_at(target, Enum.at(rules, idx))

        with {:ok, validated_rules} <- validate_rules(swapped, socket.assigns.selected_file),
             :ok <-
               RuleFiles.write_rules_file(
                 socket.assigns.rules_dir,
                 socket.assigns.selected_file,
                 validated_rules,
                 socket.assigns.selected_file_mtime
               ) do
          record_rules_audit(socket, :move_rule, socket.assigns.selected_file, %{
            from_index: idx,
            to_index: target,
            rules: rules_change_summary(rules, validated_rules),
            status: "success"
          })

          {:noreply,
           socket
           |> assign(:rules, validated_rules)
           |> RuleFiles.load_selected_file(socket.assigns.selected_file)
           |> put_flash(:info, "Rule order updated")}
        else
          {:error, reason} ->
            {:noreply, put_flash(socket, :error, reason)}
        end
    end
  end

  def move_rule(socket, _idx, _direction), do: {:noreply, socket}

  def validate_rules(rules, file_name) do
    if rules == [] do
      {:ok, []}
    else
      case DeviceEnrichmentRules.validate_rule_document(%{"rules" => rules}, file: file_name) do
        {:ok, _normalized} -> {:ok, rules}
        {:error, errors} -> {:error, Enum.join(errors, "; ")}
      end
    end
  end

  def render_rules_yaml(rules) do
    if rules == [] do
      "rules: []\n"
    else
      "rules:\n" <> Enum.map_join(rules, "\n", &render_rule_yaml/1)
    end
  end

  defp render_rule_yaml(rule) do
    lines =
      List.flatten([
        "  - id: #{yaml_scalar(Map.get(rule, "id"))}",
        "    enabled: #{if(Map.get(rule, "enabled", true), do: "true", else: "false")}",
        "    priority: #{Map.get(rule, "priority", 0)}",
        "    confidence: #{Map.get(rule, "confidence", 50)}",
        "    reason: #{yaml_scalar(Map.get(rule, "reason", ""))}",
        render_match_yaml(Map.get(rule, "match", %{})),
        render_set_yaml(Map.get(rule, "set", %{}))
      ])

    Enum.join(lines, "\n")
  end

  defp render_match_yaml(match) when is_map(match) do
    all = Map.get(match, "all", %{}) || %{}
    any = Map.get(match, "any", %{}) || %{}

    [
      "    match:",
      "      all:",
      render_condition_map_yaml(all, 8),
      "      any:",
      render_condition_map_yaml(any, 8)
    ]
  end

  defp render_set_yaml(set) when is_map(set) do
    keys =
      set
      |> Map.keys()
      |> Enum.sort()

    lines =
      Enum.map(keys, fn key ->
        "      #{key}: #{render_value_yaml(Map.get(set, key), 6)}"
      end)

    ["    set:" | lines]
  end

  defp render_condition_map_yaml(map, indent) when is_map(map) do
    prefix = String.duplicate(" ", indent)

    if map_size(map) == 0 do
      "#{prefix}{}"
    else
      map
      |> Enum.sort_by(fn {k, _v} -> to_string(k) end)
      |> Enum.map_join("\n", fn {k, v} -> "#{prefix}#{k}: #{render_value_yaml(v, indent)}" end)
    end
  end

  defp render_value_yaml(value, _indent) when is_list(value) do
    values = Enum.map(value, &yaml_scalar/1)
    "[#{Enum.join(values, ", ")}]"
  end

  defp render_value_yaml(value, _indent), do: yaml_scalar(value)

  defp yaml_scalar(value) when is_boolean(value), do: if(value, do: "true", else: "false")
  defp yaml_scalar(value) when is_integer(value), do: Integer.to_string(value)
  defp yaml_scalar(value) when is_float(value), do: :erlang.float_to_binary(value)

  defp yaml_scalar(value) do
    escaped =
      value
      |> to_string()
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")

    "\"#{escaped}\""
  end
end

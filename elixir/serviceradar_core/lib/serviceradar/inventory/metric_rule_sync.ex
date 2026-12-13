defmodule ServiceRadar.Inventory.MetricRuleSync do
  @moduledoc """
  Sync metric-derived EventRules and StatefulAlertRules from interface settings.

  The rules of a metric that is no longer collected are only disabled, so a stored
  threshold that cannot make a rule never blocks turning collection off. So are the
  rules of a threshold or an alert that was removed. Every failure, including a
  rejected rule, is returned.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.InterfaceSettings
  alias ServiceRadar.Observability.EventRule
  alias ServiceRadar.Observability.StatefulAlertRule

  require Ash.Query
  require Logger

  @doc "Syncs the rules of every stored threshold and of the previously stored names."
  @spec sync(InterfaceSettings.t(), [String.t()]) :: :ok | {:error, term()}
  def sync(%InterfaceSettings{} = settings, previous_names) do
    actor = SystemActor.system(:metric_rule_sync)

    current =
      Map.new(normalize_thresholds(settings.metric_thresholds), fn {metric, config} ->
        {normalize_metric_name(metric), config}
      end)

    thresholds = Map.merge(Map.new(previous_names, &{&1, nil}), current)

    Enum.reduce_while(thresholds, :ok, fn {metric, config}, :ok ->
      case sync_metric(settings, metric, config, actor) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  rescue
    error ->
      Logger.warning("Metric rule sync failed: #{inspect(error)}")
      {:error, error}
  end

  defp sync_metric(settings, metric_name, config, actor) do
    if config && collected?(settings, metric_name) do
      with :ok <- sync_event_rule(settings, metric_name, config, actor),
           do: sync_alert_rule(settings, metric_name, config, actor)
    else
      with :ok <- disable_rule(EventRule, metric_event_rule_name(settings, metric_name), actor),
           do:
             disable_rule(StatefulAlertRule, metric_alert_rule_name(settings, metric_name), actor)
    end
  end

  defp sync_event_rule(settings, metric_name, config, actor) do
    name = metric_event_rule_name(settings, metric_name)
    enabled = metric_rule_enabled?(config)

    attrs = %{
      name: name,
      enabled: enabled,
      priority: 100,
      source_type: :metric,
      source: %{
        "device_id" => settings.device_id,
        "interface_uid" => settings.interface_uid,
        "metric" => metric_name
      },
      match: %{},
      event: event_map(config)
    }

    upsert_rule(EventRule, name, attrs, actor)
  end

  defp sync_alert_rule(settings, metric_name, config, actor) do
    alert_config = config_value(config, :alert)
    name = metric_alert_rule_name(settings, metric_name)

    if is_map(alert_config) do
      enabled = metric_rule_enabled?(config) and config_bool(alert_config, :enabled, false)
      window = config_value(alert_config, :window_seconds, 300)

      attrs = %{
        name: name,
        enabled: enabled,
        priority: 100,
        signal: :event,
        match: alert_match(settings, metric_name),
        group_by: alert_group_by(),
        threshold: config_value(alert_config, :threshold, 1),
        window_seconds: window,
        bucket_seconds: config_value(alert_config, :bucket_seconds, default_bucket(window)),
        cooldown_seconds: config_value(alert_config, :cooldown_seconds, 300),
        renotify_seconds: config_value(alert_config, :renotify_seconds, 21_600),
        event: alert_event_map(settings, metric_name, alert_config),
        alert: alert_map(settings, metric_name, alert_config)
      }

      upsert_rule(StatefulAlertRule, name, attrs, actor)
    else
      disable_rule(StatefulAlertRule, name, actor)
    end
  end

  defp default_bucket(window) when is_integer(window) and window > 0, do: Integer.gcd(window, 60)
  defp default_bucket(_window), do: 60

  defp upsert_rule(resource, name, attrs, actor) do
    case load_rule(resource, name, actor) do
      {:ok, nil} ->
        resource
        |> Ash.Changeset.for_create(:create, attrs, actor: actor)
        |> Ash.create()
        |> log_result(resource, name, :create)

      {:ok, rule} ->
        update_rule(rule, attrs, actor)

      error ->
        log_result(error, resource, name, :load)
    end
  end

  defp disable_rule(resource, name, actor) do
    case load_rule(resource, name, actor) do
      {:ok, nil} -> :ok
      {:ok, rule} -> update_rule(rule, %{enabled: false}, actor)
      error -> log_result(error, resource, name, :load)
    end
  end

  defp load_rule(resource, name, actor) do
    resource
    |> Ash.Query.for_read(:read, %{})
    |> Ash.Query.filter(name == ^name)
    |> Ash.read_one(actor: actor)
  end

  defp update_rule(%resource{} = rule, attrs, actor) do
    rule
    |> Ash.Changeset.for_update(:update, attrs, actor: actor)
    |> Ash.update()
    |> log_result(resource, rule.name, :update)
  end

  defp log_result({:ok, _}, _resource, _name, _action), do: :ok

  defp log_result({:error, reason}, resource, name, action) do
    Logger.warning("Failed to #{action} #{resource} #{name}: #{inspect(reason)}")

    {:error, reason}
  end

  defp metric_event_rule_name(settings, metric_name) do
    "metric:event:#{settings.device_id}:#{settings.interface_uid}:#{metric_name}"
  end

  defp metric_alert_rule_name(settings, metric_name) do
    "metric:alert:#{settings.device_id}:#{settings.interface_uid}:#{metric_name}"
  end

  defp collected?(settings, metric_name) do
    settings.metrics_enabled == true and
      metric_name in normalize_selected(settings.metrics_selected)
  end

  defp metric_rule_enabled?(config) do
    enabled = config_bool(config, :enabled, true)
    comparison = blank_to_nil(config_value(config, :comparison))
    value = config_value(config, :value)

    enabled and not is_nil(comparison) and not is_nil(value)
  end

  defp alert_match(settings, metric_name) do
    %{
      "resource_attribute_equals" => %{
        "serviceradar.device_id" => settings.device_id,
        "serviceradar.interface_uid" => settings.interface_uid,
        "serviceradar.metric" => metric_name
      }
    }
  end

  defp alert_group_by do
    ["serviceradar.device_id", "serviceradar.interface_uid", "serviceradar.metric"]
  end

  defp alert_map(settings, metric_name, alert_config) do
    base = %{}
    base = maybe_put(base, "severity", config_value(alert_config, :severity))

    base
    |> maybe_put("title", config_value(alert_config, :title) || default_alert_title(metric_name))
    |> maybe_put(
      "description",
      config_value(alert_config, :description) || default_alert_description(settings, metric_name)
    )
  end

  defp alert_event_map(_settings, metric_name, alert_config) do
    base = %{}
    message = config_value(alert_config, :event_message)
    maybe_put(base, "message", message || "Metric #{metric_name} triggered alert")
  end

  defp event_map(config) do
    event_config = config_value(config, :event)

    if is_map(event_config) do
      event_config
    else
      %{}
    end
  end

  defp default_alert_title(metric_name) do
    "Metric alert: #{metric_name}"
  end

  defp default_alert_description(settings, metric_name) do
    "Metric #{metric_name} exceeded threshold on #{settings.interface_uid}"
  end

  defp normalize_selected(metrics) when is_list(metrics) do
    Enum.map(metrics, &normalize_metric_name/1)
  end

  defp normalize_selected(_), do: []

  defp normalize_metric_name(metric) when is_atom(metric), do: Atom.to_string(metric)
  defp normalize_metric_name(metric) when is_binary(metric), do: metric
  defp normalize_metric_name(metric), do: to_string(metric)

  defp normalize_thresholds(metrics) when is_map(metrics),
    do: Map.filter(metrics, fn {_metric, config} -> is_map(config) end)

  defp normalize_thresholds(_), do: %{}

  defp config_value(config, key, default \\ nil) when is_map(config) do
    Enum.find(
      [Map.get(config, key), Map.get(config, Atom.to_string(key))],
      default,
      &(not is_nil(&1))
    )
  end

  defp config_bool(config, key, default) when is_map(config) do
    case config_value(config, key) do
      nil -> default
      value when is_boolean(value) -> value
      value when is_binary(value) -> String.downcase(value) in ["true", "1", "yes", "on"]
      _ -> true
    end
  end

  defp config_bool(_config, _key, default), do: default

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end

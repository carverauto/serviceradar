defmodule ServiceRadarWebNGWeb.AlertLive.Show.Diagnostics do
  @moduledoc false

  alias ServiceRadarWebNGWeb.AlertLive.Show.Presentation

  def first_sample(diagnostics, sample_key) do
    diagnostics
    |> diagnostic_value(["samples", sample_key])
    |> case do
      [sample | _] when is_map(sample) -> sample
      _ -> %{}
    end
  end

  def window_display(diagnostics) do
    case diagnostic_value(diagnostics, ["window_seconds"]) do
      nil -> nil
      seconds -> "#{seconds}s"
    end
  end

  def process_display(process) when is_map(process) do
    diagnostic_value(process, ["command"]) || diagnostic_value(process, ["name"])
  end

  def process_display(_), do: nil

  def container_display(container) when is_map(container) do
    diagnostic_value(container, ["name"]) || diagnostic_value(container, ["id"])
  end

  def container_display(_), do: nil

  def image_display(container) when is_map(container) do
    repository = diagnostic_value(container, ["image_repository"])
    tag = diagnostic_value(container, ["image_tag"])

    cond do
      is_binary(repository) and is_binary(tag) -> "#{repository}:#{tag}"
      is_binary(repository) -> repository
      true -> diagnostic_value(container, ["image"])
    end
  end

  def image_display(_), do: nil

  def kubernetes_display(kubernetes) when is_map(kubernetes) do
    namespace = diagnostic_value(kubernetes, ["namespace"])
    pod = diagnostic_value(kubernetes, ["pod"])

    cond do
      is_binary(namespace) and is_binary(pod) -> "#{namespace}/#{pod}"
      is_binary(pod) -> pod
      is_binary(namespace) -> namespace
      true -> nil
    end
  end

  def kubernetes_display(_), do: nil

  def attribution_display(kubernetes) when is_map(kubernetes) do
    status = diagnostic_value(kubernetes, ["attribution_status"])
    missing = diagnostic_value(kubernetes, ["missing"])

    case {status, missing} do
      {nil, _} -> nil
      {value, []} -> value
      {value, nil} -> value
      {value, missing_values} -> "#{value} (missing #{Presentation.display_value(missing_values)})"
    end
  end

  def attribution_display(_), do: nil

  def diagnostic_value(data, [key]) when is_map(data), do: Map.get(data, key) || Map.get(data, diagnostic_atom_key(key))

  def diagnostic_value(data, [key | rest]) when is_map(data) do
    case diagnostic_value(data, [key]) do
      %{} = nested -> diagnostic_value(nested, rest)
      _ -> nil
    end
  end

  def diagnostic_value(_, _), do: nil

  defp diagnostic_atom_key("incident_diagnostics"), do: :incident_diagnostics
  defp diagnostic_atom_key("group_values"), do: :group_values
  defp diagnostic_atom_key("samples"), do: :samples
  defp diagnostic_atom_key("processes"), do: :processes
  defp diagnostic_atom_key("containers"), do: :containers
  defp diagnostic_atom_key("kubernetes"), do: :kubernetes
  defp diagnostic_atom_key("rule_name"), do: :rule_name
  defp diagnostic_atom_key("group_key"), do: :group_key
  defp diagnostic_atom_key("window_count"), do: :window_count
  defp diagnostic_atom_key("threshold"), do: :threshold
  defp diagnostic_atom_key("window_seconds"), do: :window_seconds
  defp diagnostic_atom_key("first_seen_at"), do: :first_seen_at
  defp diagnostic_atom_key("last_seen_at"), do: :last_seen_at
  defp diagnostic_atom_key("representative_event_ids"), do: :representative_event_ids
  defp diagnostic_atom_key("command"), do: :command
  defp diagnostic_atom_key("name"), do: :name
  defp diagnostic_atom_key("id"), do: :id
  defp diagnostic_atom_key("image"), do: :image
  defp diagnostic_atom_key("image_repository"), do: :image_repository
  defp diagnostic_atom_key("image_tag"), do: :image_tag
  defp diagnostic_atom_key("namespace"), do: :namespace
  defp diagnostic_atom_key("pod"), do: :pod
  defp diagnostic_atom_key("attribution_status"), do: :attribution_status
  defp diagnostic_atom_key("missing"), do: :missing
  defp diagnostic_atom_key(_), do: :__unknown__
end

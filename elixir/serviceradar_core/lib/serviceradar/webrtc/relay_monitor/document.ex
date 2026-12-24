defmodule ServiceRadar.WebRTC.RelayMonitor.Document do
  @moduledoc """
  The status document of one relay, `GET /status` of `go/pkg/turnrelay`.

  A document is read completely or not at all. One that lacks a figure or holds something
  other than a count there is refused, so a relay never looks healthy because core could
  not read what it said. Only the CPU figures may be null.

  Counters count from the start of the relay process; `started_at` tells a restart.
  """

  @enforce_keys [:instance, :started_at, :gauges, :counters]
  defstruct @enforce_keys

  @typedoc "Metric name below `webrtc.relay.` and its tags."
  @type key :: {String.t(), %{optional(String.t()) => String.t()}}

  @type t :: %__MODULE__{
          instance: String.t(),
          started_at: DateTime.t(),
          gauges: %{key() => non_neg_integer()},
          counters: %{key() => non_neg_integer()}
        }

  # Sections of the document, and values of the socket_class tag.
  @udp_classes ~w(client_udp relay_udp)
  @udp_counters ~w(receive_drops packets_in bytes_in packets_out bytes_out send_errors denied_in denied_out)

  @flags [
    {{"ready", %{}}, ["ready"]},
    {{"draining", %{}}, ["draining"]},
    {{"media_addresses_stale", %{}}, ["media", "stale"]}
  ]

  @gauges [
            {{"allocations", %{}}, ["allocations"]},
            {{"ports_in_use", %{}}, ["relay_ports", "in_use"]},
            {{"port_capacity", %{}}, ["relay_ports", "capacity"]},
            {{"listeners", %{}}, ["client_udp", "sockets"]},
            {{"tcp_connections", %{}}, ["client_tcp", "connections"]},
            {{"tcp_connection_limit", %{}}, ["client_tcp", "max_connections"]},
            {{"media_addresses", %{}}, ["media", "addresses"]}
          ] ++
            for(
              class <- @udp_classes,
              direction <- ~w(receive send),
              kind <- ~w(requested granted),
              do:
                {{"#{direction}_buffer_#{kind}", %{"socket_class" => class}},
                 [class, "#{direction}_buffer", "#{kind}_bytes"]}
            )

  @counters for(
              class <- @udp_classes,
              name <- @udp_counters,
              do: {{name, %{"socket_class" => class}}, [class, name]}
            ) ++
              for(
                name <- ~w(bytes_in bytes_out),
                do: {{name, %{"socket_class" => "client_tcp"}}, ["client_tcp", name]}
              ) ++
              for(
                reason <- ~w(quota ports draining),
                do:
                  {{"allocations_refused", %{"reason" => reason}},
                   ["relay_ports", "refused_allocations", reason]}
              ) ++
              [
                {{"tcp_connections_refused", %{}}, ["client_tcp", "refused_connections"]},
                {{"auth_rejected", %{}}, ["auth_rejected"]},
                {{"permissions_refused", %{}}, ["permissions_refused"]},
                {{"media_lookup_failures", %{}}, ["media", "lookup_failures"]}
              ]

  @cpu_counters [
    {{"cpu_usage", %{}}, ["cpu", "usage_usec"]},
    {{"cpu_periods", %{}}, ["cpu", "periods"]},
    {{"cpu_throttled_periods", %{}}, ["cpu", "throttled_periods"]},
    {{"cpu_throttled", %{}}, ["cpu", "throttled_usec"]}
  ]

  @doc "Reads a status document."
  @spec parse(binary()) :: {:ok, t()} | {:error, String.t()}
  def parse(body) do
    with {:ok, %{"instance" => instance, "started_at" => started_at} = document} <-
           Jason.decode(body),
         true <- is_binary(instance) and instance != "" and is_binary(started_at),
         {:ok, started_at, _offset} <- DateTime.from_iso8601(started_at),
         {:ok, flags} <- read(document, @flags, &flag/1),
         {:ok, gauges} <- read(document, @gauges, &count/1),
         {:ok, counters} <- read(document, counters(document), &count/1),
         true <- gauges[{"port_capacity", %{}}] > 0 do
      {:ok,
       %__MODULE__{
         instance: instance,
         started_at: started_at,
         gauges: flags |> Map.merge(gauges) |> without_unknown_buffers(),
         counters: counters
       }}
    else
      _unreadable -> {:error, "unreadable document"}
    end
  end

  # The relay sends null without cgroup v2.
  defp counters(%{"cpu" => nil}), do: @counters
  defp counters(_document), do: @counters ++ @cpu_counters

  defp read(document, fields, convert) do
    Enum.reduce_while(fields, {:ok, %{}}, fn {key, path}, {:ok, figures} ->
      case document |> value(path) |> convert.() do
        {:ok, figure} -> {:cont, {:ok, Map.put(figures, key, figure)}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp value(value, []), do: value
  defp value(%{} = section, [name | path]), do: section |> Map.get(name) |> value(path)
  defp value(_not_a_section, _path), do: nil

  defp count(value) when is_integer(value) and value >= 0, do: {:ok, value}
  defp count(_value), do: :error

  defp flag(true), do: {:ok, 1}
  defp flag(false), do: {:ok, 0}
  defp flag(_value), do: :error

  # The relay reports 0 while it does not know the granted size.
  defp without_unknown_buffers(gauges) do
    Map.reject(gauges, fn {{name, _tags}, figure} ->
      figure == 0 and String.ends_with?(name, "_buffer_granted")
    end)
  end
end

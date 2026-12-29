defmodule ServiceRadar.EventWriter.Config.Options do
  @moduledoc false

  alias ServiceRadar.EventWriter.StreamOwnership

  @default_consumer_name "serviceradar-event-writer"
  @default_consumer_lag_poll_interval_ms 30_000
  @default_ownership_reconcile_interval_ms 300_000
  @default_max_ack_pending 256
  # 120s (in ns) gives a slow batch room before the server redelivers, avoiding
  # the redelivery storm a 30s ack_wait caused once a backlog formed.
  @default_ack_wait_ns 120_000_000_000

  @doc """
  Returns the default per-consumer `max_ack_pending` flow-control bound.
  """
  def default_max_ack_pending, do: @default_max_ack_pending

  @doc """
  Returns the default JetStream consumer lag poll interval in milliseconds.
  """
  def default_consumer_lag_poll_interval_ms, do: @default_consumer_lag_poll_interval_ms

  @doc """
  Returns the default consumer `ack_wait` in nanoseconds.
  """
  def default_ack_wait_ns, do: @default_ack_wait_ns

  @doc """
  Returns the effective consumer `ack_wait` in milliseconds.
  """
  def ack_wait_ms do
    config = Application.get_env(:serviceradar_core, ServiceRadar.EventWriter, [])
    div(load_ack_wait_ns(config), 1_000_000)
  end

  @doc """
  Default interval of the consumer reconciler's ownership reconcile tick (5 minutes).
  """
  def default_ownership_reconcile_interval_ms, do: @default_ownership_reconcile_interval_ms

  def load_ownership_reconcile_interval_ms(config) do
    load_interval_ms(
      "EVENT_WRITER_OWNERSHIP_RECONCILE_INTERVAL_MS",
      Keyword.get(
        config,
        :ownership_reconcile_interval_ms,
        @default_ownership_reconcile_interval_ms
      ),
      @default_ownership_reconcile_interval_ms
    )
  end

  def load_ownership_grace_period_ms(config) do
    default = StreamOwnership.default_grace_period_ms()

    load_interval_ms(
      "EVENT_WRITER_OWNERSHIP_GRACE_PERIOD_MS",
      Keyword.get(config, :ownership_grace_period_ms, default),
      default
    )
  end

  @doc false
  def build_nats_config(nats_config, opts \\ [])
      when is_list(nats_config) or is_map(nats_config) do
    url_env = Keyword.get(opts, :url_env, "EVENT_WRITER_NATS_URL")
    creds_file_env = Keyword.get(opts, :creds_file_env, "EVENT_WRITER_NATS_CREDS_FILE")

    # Check for NATS URL environment variable
    {host, port} = parse_nats_url(url_env)

    creds_file =
      normalize(System.get_env(creds_file_env)) ||
        nats_config |> config_get(:creds_file) |> resolve_value() |> normalize()

    jwt = nats_config |> config_get(:jwt) |> resolve_value() |> normalize()
    nkey_seed = nats_config |> config_get(:nkey_seed) |> resolve_value() |> normalize()
    {jwt, nkey_seed} = load_creds(creds_file, jwt, nkey_seed)

    %{
      host: host || config_get(nats_config, :host, "localhost"),
      port: port || config_get(nats_config, :port, 4222),
      user: resolve_value(config_get(nats_config, :user)),
      password: resolve_value(config_get(nats_config, :password)),
      tls: config_get(nats_config, :tls, false),
      creds_file: creds_file,
      jwt: jwt,
      nkey_seed: nkey_seed
    }
  end

  def load_nats_config(config) do
    config
    |> Keyword.get(:nats, [])
    |> build_nats_config()
  end

  defp parse_nats_url(env_name) do
    case System.get_env(env_name) do
      nil ->
        {nil, nil}

      url ->
        uri = URI.parse(url)
        {uri.host, uri.port}
    end
  end

  def load_consumer_name(config) do
    case System.get_env("EVENT_WRITER_CONSUMER_NAME") do
      nil -> Keyword.get(config, :consumer_name, @default_consumer_name)
      value -> value
    end
  end

  def load_max_ack_pending(config) do
    load_positive_int(
      "EVENT_WRITER_MAX_ACK_PENDING",
      Keyword.get(config, :max_ack_pending, @default_max_ack_pending),
      @default_max_ack_pending
    )
  end

  def load_consumer_lag_poll_interval_ms(config) do
    load_interval_ms(
      "EVENT_WRITER_CONSUMER_LAG_POLL_INTERVAL_MS",
      Keyword.get(
        config,
        :consumer_lag_poll_interval_ms,
        @default_consumer_lag_poll_interval_ms
      ),
      @default_consumer_lag_poll_interval_ms
    )
  end

  def load_ack_wait_ns(config) do
    # Accept seconds via env for ergonomics; store nanoseconds internally.
    case System.get_env("EVENT_WRITER_ACK_WAIT_SECONDS") do
      nil ->
        sanitize_positive_int(
          Keyword.get(config, :ack_wait_ns, @default_ack_wait_ns),
          @default_ack_wait_ns
        )

      value ->
        case parse_positive_int(value) do
          {:ok, seconds} -> seconds * 1_000_000_000
          :error -> @default_ack_wait_ns
        end
    end
  end

  defp load_interval_ms(env_name, configured, default) do
    case System.get_env(env_name) do
      nil ->
        sanitize_positive_int(configured, default)

      value ->
        case Integer.parse(value) do
          {milliseconds, _suffix} when milliseconds > 0 -> milliseconds
          _ -> default
        end
    end
  end

  def load_positive_int(env_name, configured, default) do
    case System.get_env(env_name) do
      nil ->
        sanitize_positive_int(configured, default)

      value ->
        case parse_positive_int(value) do
          {:ok, parsed} -> parsed
          :error -> default
        end
    end
  end

  def parse_positive_int_env!(env_name) when is_binary(env_name) do
    case System.get_env(env_name) do
      nil -> nil
      value -> parse_positive_int!(env_name, value)
    end
  end

  def parse_positive_int_env!(env_name, default)
      when is_binary(env_name) and is_integer(default) and default > 0 do
    case System.get_env(env_name) do
      nil -> default
      value -> parse_positive_int!(env_name, value)
    end
  end

  defp parse_positive_int!(env_name, value) do
    case parse_positive_int(value) do
      {:ok, parsed} ->
        parsed

      :error ->
        raise ArgumentError, "#{env_name} must be a positive integer, got: #{inspect(value)}"
    end
  end

  defp parse_positive_int(value) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} when parsed > 0 -> {:ok, parsed}
      _ -> :error
    end
  end

  defp sanitize_positive_int(value, _default) when is_integer(value) and value > 0, do: value
  defp sanitize_positive_int(_value, default), do: default

  defp config_get(config, key, default \\ nil)

  defp config_get(config, key, default) when is_list(config) do
    Keyword.get(config, key, default)
  end

  defp config_get(config, key, default) when is_map(config) do
    Map.get(config, key, Map.get(config, to_string(key), default))
  end

  defp load_creds(nil, jwt, nkey_seed), do: {jwt, nkey_seed}
  defp load_creds("", jwt, nkey_seed), do: {jwt, nkey_seed}

  defp load_creds(creds_file, _jwt, _nkey_seed) do
    case ServiceRadar.NATS.Creds.read(creds_file) do
      {:ok, creds} ->
        {creds.jwt, creds.nkey_seed}

      {:error, reason} ->
        raise ArgumentError,
              "JetStream NATS creds file #{creds_file} is unusable: #{inspect(reason)}"
    end
  end

  defp resolve_value({:system, env_var}), do: System.get_env(env_var)
  defp resolve_value(value), do: value

  defp normalize(nil), do: nil

  defp normalize(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize(value), do: value
end

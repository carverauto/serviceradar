defmodule ServiceRadar.EventWriter.Config.Options do
  @moduledoc false

  alias ServiceRadar.EventWriter.StreamOwnership

  @default_batch_size 100
  @default_batch_timeout 1_000
  @default_consumer_name "serviceradar-event-writer"

  # Flow-control defaults. The Broadway producer uses JetStream pull consumers
  # and requests at most this many NATS messages per pull request. These are
  # messages, not expanded metric rows; high-payload streams should stay small.
  @default_consumer_pull_batch_size 16
  @default_consumer_lag_poll_interval_ms 30_000

  @default_ownership_reconcile_interval_ms 300_000
  @default_startup_wait_bound_ms 60_000

  # `max_ack_pending` is still the server-side delivered-but-unacked ceiling for
  # each durable, but pull mode means it is a safety bound rather than a push
  # prefetch target.
  @default_max_ack_pending 256
  @default_processor_concurrency 10
  # 120s (in ns) gives a slow batch room before the server redelivers, avoiding
  # the redelivery storm a 30s ack_wait caused once a backlog formed.
  @default_ack_wait_ns 120_000_000_000
  @default_max_deliver 5

  @doc """
  Returns the default per-consumer `max_ack_pending` flow-control bound.
  """
  def default_max_ack_pending, do: @default_max_ack_pending

  @doc """
  Returns the default JetStream pull batch size in messages.
  """
  def default_consumer_pull_batch_size, do: @default_consumer_pull_batch_size

  @doc """
  Returns the default JetStream consumer lag poll interval in milliseconds.
  """
  def default_consumer_lag_poll_interval_ms, do: @default_consumer_lag_poll_interval_ms

  @doc """
  Returns the default Broadway processor concurrency.
  """
  def default_processor_concurrency, do: @default_processor_concurrency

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
  Returns the default `max_deliver`: how many times a message may fail for a
  reason of its own before EventWriter gives up on it. Failures of the store
  (`ServiceRadar.EventWriter.TransientFailure`) do not count, and the broker's
  consumers have no delivery limit.
  """
  def default_max_deliver, do: @default_max_deliver

  @doc """
  Default interval of the consumer reconciler's ownership reconcile tick (5 minutes).
  """
  def default_ownership_reconcile_interval_ms, do: @default_ownership_reconcile_interval_ms

  def load_ownership_reconcile_interval_ms(config) do
    load_positive_int(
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

    load_positive_int(
      "EVENT_WRITER_OWNERSHIP_GRACE_PERIOD_MS",
      Keyword.get(config, :ownership_grace_period_ms, default),
      default
    )
  end

  def load_startup_wait_bound_ms(config) when is_list(config) do
    case Keyword.get(config, :startup_wait_bound_ms) do
      bound when is_integer(bound) and bound >= 0 -> bound
      _ -> @default_startup_wait_bound_ms
    end
  end

  def load_startup_wait_bound_ms(_config), do: @default_startup_wait_bound_ms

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

  def load_batch_size(config) do
    case System.get_env("EVENT_WRITER_BATCH_SIZE") do
      nil -> Keyword.get(config, :batch_size, @default_batch_size)
      value -> String.to_integer(value)
    end
  end

  def load_batch_timeout(config) do
    case System.get_env("EVENT_WRITER_BATCH_TIMEOUT") do
      nil -> Keyword.get(config, :batch_timeout, @default_batch_timeout)
      value -> String.to_integer(value)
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

  def load_consumer_pull_batch_size(config) do
    load_positive_int(
      "EVENT_WRITER_CONSUMER_PULL_BATCH_SIZE",
      Keyword.get(config, :consumer_pull_batch_size, @default_consumer_pull_batch_size),
      @default_consumer_pull_batch_size
    )
  end

  def load_consumer_lag_poll_interval_ms(config) do
    load_positive_int(
      "EVENT_WRITER_CONSUMER_LAG_POLL_INTERVAL_MS",
      Keyword.get(
        config,
        :consumer_lag_poll_interval_ms,
        @default_consumer_lag_poll_interval_ms
      ),
      @default_consumer_lag_poll_interval_ms
    )
  end

  def load_processor_concurrency(config) do
    load_positive_int(
      "EVENT_WRITER_PROCESSOR_CONCURRENCY",
      Keyword.get(config, :processor_concurrency, @default_processor_concurrency),
      @default_processor_concurrency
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
        case Integer.parse(value) do
          {seconds, _} when seconds > 0 -> seconds * 1_000_000_000
          _ -> @default_ack_wait_ns
        end
    end
  end

  def load_max_deliver(config) do
    load_positive_int(
      "EVENT_WRITER_MAX_DELIVER",
      Keyword.get(config, :max_deliver, @default_max_deliver),
      @default_max_deliver
    )
  end

  def load_positive_int(env_name, configured, default) do
    case System.get_env(env_name) do
      nil ->
        sanitize_positive_int(configured, default)

      value ->
        case Integer.parse(value) do
          {parsed, _} when parsed > 0 -> parsed
          _ -> default
        end
    end
  end

  defp sanitize_positive_int(value, _default) when is_integer(value) and value > 0, do: value
  defp sanitize_positive_int(_value, default), do: default

  def sanitize_non_neg_int(value, _default) when is_integer(value) and value >= 0, do: value

  def sanitize_non_neg_int(_value, default) when is_integer(default) and default >= 0, do: default

  def sanitize_non_neg_int(_value, _default), do: 0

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
              "EventWriter NATS creds file #{creds_file} is unusable: #{inspect(reason)}"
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

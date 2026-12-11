defmodule ServiceRadar.Edge.AddonRecordsStream do
  @moduledoc """
  The core-owned `ADDON_RECORDS` JetStream stream. It carries the records native add-ons relay
  through `record-relay:v1`: `ServiceRadar.Edge.Projectors.AddonRecord` publishes each one,
  unmodified, on `addons.records.<addon_id>.v1`, and consumers that hold a grant for that
  subject read it from here.

  The stream keeps file storage, limits retention and discard-old, with a 7-day default
  `max_age` and a finite `max_bytes` that the Helm chart counts in its JetStream storage budget.

  The coordinator runs this process once per deployment. It creates the stream, or reconciles
  the size, age and replica count of an existing one, and then exits. A failure is retried with
  backoff; until the stream exists a projection finds no stream to acknowledge its publish,
  fails, and the edge record is redelivered, so nothing is lost while it is missing.
  """

  use GenServer, restart: :transient

  alias ServiceRadar.NATS.Connection
  alias ServiceRadar.NATS.JetstreamConsumer

  require Logger

  @stream_name "ADDON_RECORDS"
  @subject_root "addons.records"
  @subject_wildcard "addons.records.>"

  @default_max_age_seconds 7 * 24 * 60 * 60
  @default_max_bytes 1_073_741_824
  @default_replicas 3

  @receive_timeout_ms 5_000
  @retry_initial_ms 1_000
  @retry_max_ms 300_000

  @typedoc """
  * `:api_request` - `fun(subject, payload)` performing one JetStream API request and returning
    `{:ok, decoded_reply}` or `{:error, reason}`. Defaults to a request on the shared connection.
  * `:max_bytes`, `:max_age_seconds`, `:replicas` - the stream shape; defaults come from the
    application environment, then the module defaults.
  * `:domain` - the JetStream domain.
  """
  @type opts :: keyword()

  @doc "The stream that holds relayed add-on records."
  @spec stream_name() :: String.t()
  def stream_name, do: @stream_name

  @doc "The subject a record of `addon_id` is published on."
  @spec subject(String.t()) :: String.t()
  def subject(addon_id) when is_binary(addon_id), do: "#{@subject_root}.#{addon_id}.v1"

  @doc "The `max_bytes` used when none is configured (1 GiB)."
  @spec default_max_bytes() :: pos_integer()
  def default_max_bytes, do: @default_max_bytes

  @doc "The `num_replicas` used when none is configured (3)."
  @spec default_replicas() :: pos_integer()
  def default_replicas, do: @default_replicas

  @doc "The `max_age` used when none is configured (7 days), in seconds."
  @spec default_max_age_seconds() :: pos_integer()
  def default_max_age_seconds, do: @default_max_age_seconds

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts), do: {:ok, {opts, @retry_initial_ms}, {:continue, :ensure}}

  @impl true
  def handle_continue(:ensure, state), do: attempt(state)

  @impl true
  def handle_info(:ensure, state), do: attempt(state)

  defp attempt({opts, backoff}) do
    case ensure(opts) do
      :ok ->
        {:stop, :normal, nil}

      {:error, reason} ->
        Logger.warning(
          "Add-on record stream #{@stream_name} not ensured; retrying in #{backoff} ms: " <>
            inspect(reason)
        )

        Process.send_after(self(), :ensure, backoff)
        {:noreply, {opts, min(backoff * 2, @retry_max_ms)}}
    end
  end

  @doc """
  Creates `ADDON_RECORDS`, or reconciles an existing one to the configured shape. Replicas are
  never lowered. A stream of this name that does not capture `addons.records.>` is reported as
  `{:error, {:stream_config_conflict, _}}`.
  """
  @spec ensure(opts()) :: :ok | {:error, term()}
  def ensure(opts \\ []) do
    request = fn subject, payload -> api_request(opts, subject, payload) end
    domain = Keyword.get(opts, :domain)

    case JetstreamConsumer.stream_info(request, @stream_name, domain) do
      {:ok, config, stored} -> reconcile(request, config, stored, shape(opts), domain)
      :absent -> create(request, shape(opts), domain)
      {:error, _reason} = error -> error
    end
  end

  defp create(request, shape, domain) do
    payload =
      Map.merge(
        %{
          "name" => @stream_name,
          "subjects" => [@subject_wildcard],
          "retention" => "limits",
          "storage" => "file",
          "discard" => "old"
        },
        shape
      )

    case request.(
           "#{JetstreamConsumer.js_api(domain)}.STREAM.CREATE.#{@stream_name}",
           Jason.encode!(payload)
         ) do
      {:ok, %{"error" => error}} -> create_failed(request, shape, domain, error)
      {:ok, _created} -> :ok
      {:error, error} -> create_failed(request, shape, domain, error)
    end
  end

  # A single-node server refuses replicas; the stream is created with one instead.
  defp create_failed(request, %{"num_replicas" => replicas} = shape, domain, error)
       when replicas > 1 do
    if JetstreamConsumer.non_clustered_replicas_error?(error),
      do: create(request, Map.put(shape, "num_replicas", 1), domain),
      else: {:error, error}
  end

  defp create_failed(_request, _shape, _domain, error), do: {:error, error}

  defp reconcile(request, config, stored, shape, domain) do
    if @subject_wildcard in List.wrap(Map.get(config, "subjects")) do
      replicas = max(Map.get(config, "num_replicas", 1), shape["num_replicas"])
      configured = config |> Map.merge(shape) |> Map.put("num_replicas", replicas)

      payload =
        JetstreamConsumer.hold_discard_new_max_bytes(@stream_name, config, configured, stored)

      JetstreamConsumer.update_stream_if_changed(
        request,
        @stream_name,
        config,
        payload,
        stored,
        domain
      )
    else
      {:error,
       {:stream_config_conflict,
        "stream #{@stream_name} does not capture #{@subject_wildcard}: " <>
          inspect(Map.get(config, "subjects"))}}
    end
  end

  defp shape(opts) do
    config = Application.get_env(:serviceradar_core, __MODULE__, [])

    setting = fn key, default ->
      Keyword.get_lazy(opts, key, fn -> Keyword.get(config, key, default) end)
    end

    %{
      "max_bytes" => setting.(:max_bytes, @default_max_bytes),
      "max_age" => setting.(:max_age_seconds, @default_max_age_seconds) * 1_000_000_000,
      "num_replicas" => setting.(:replicas, @default_replicas)
    }
  end

  defp api_request(opts, subject, payload) do
    case Keyword.get(opts, :api_request) do
      fun when is_function(fun, 2) ->
        fun.(subject, payload)

      nil ->
        with {:ok, conn} <- Connection.get(),
             {:ok, %{body: body}} <-
               Gnat.request(conn, subject, payload, receive_timeout: @receive_timeout_ms) do
          case Jason.decode(body) do
            {:ok, decoded} -> {:ok, decoded}
            {:error, reason} -> {:error, {:undecodable_response, reason}}
          end
        end
    end
  end
end

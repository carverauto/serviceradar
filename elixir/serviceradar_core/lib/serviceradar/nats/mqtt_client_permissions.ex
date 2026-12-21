defmodule ServiceRadar.NATS.MqttClientPermissions do
  @moduledoc """
  Strict publish-only NATS permission builder for authenticated camera and edge
  MQTT clients.

  Every camera MQTT client is confined to its vendor and site ingress prefix
  (`mqtt.events.<vendor>.<site>.>`) and denied all subscriptions
  (`subscribe.deny: [">"]`), preventing a compromised device from reading internal NATS traffic or injecting into
  pre-normalized `events.>`, `logs.>`, `metrics.>`, or `$SYS.>` subjects.

  Both vendor and site tokens must be strict single-token ASCII identifiers
  (`[A-Za-z0-9_-]+`). Empty strings, whitespace, dots, slashes, and NATS or
  MQTT wildcards (`*`, `>`, `+`, `#`) are rejected fail-closed.
  """

  @default_max_payload 65_536

  @publish_deny [
    "$SYS.>",
    "$JS.>",
    "_INBOX.>",
    "events.>",
    "logs.>",
    "metrics.>",
    "flows.>",
    "config.>",
    "notifications.>"
  ]

  @type callout_permissions :: %{
          publish: [String.t()],
          publish_deny: [String.t()],
          subscribe: [],
          subscribe_deny: [String.t()],
          payload: pos_integer(),
          subs: 0
        }

  @doc """
  Returns the configured maximum MQTT payload size in bytes (default: 65536).
  """
  @spec default_max_payload() :: pos_integer()
  def default_max_payload do
    case Application.get_env(:serviceradar, :nats_mqtt_max_payload, @default_max_payload) do
      bytes when is_integer(bytes) and bytes > 0 -> bytes
      _ -> @default_max_payload
    end
  end

  @doc """
  Returns `true` iff `token` is a safe single NATS/MQTT subject token:
  non-empty ASCII letters, digits, hyphens, or underscores. Rejects dots,
  slashes, whitespace, and NATS/MQTT wildcards (`*`, `>`, `+`, `#`).
  """
  @spec safe_subject_token?(term()) :: boolean()
  def safe_subject_token?(token) when is_binary(token) and byte_size(token) > 0 do
    token
    |> :binary.bin_to_list()
    |> Enum.all?(&safe_char?/1)
  end

  def safe_subject_token?(_), do: false

  @doc """
  Builds the scoped publish subject prefix for a camera vendor and site:
  `"mqtt.events.<vendor>.<site>.>"`.
  """
  @spec publish_prefix(term(), term()) ::
          {:ok, String.t()} | {:error, :invalid_vendor | :invalid_site}
  def publish_prefix(vendor, site) do
    with {:ok, vendor} <- validate_token(vendor, :invalid_vendor),
         {:ok, site} <- validate_token(site, :invalid_site) do
      {:ok, "mqtt.events.#{vendor}.#{site}.>"}
    end
  end

  @doc """
  Builds the NATS auth-callout permission map consumed by
  `ServiceRadar.NATS.CertificateAuthorizationToken.encode_response/5` and
  `ServiceRadar.Edge.ManagedComponentNatsPermissions`.
  """
  @spec callout_permissions(term(), term(), keyword()) ::
          {:ok, callout_permissions()}
          | {:error, :invalid_vendor | :invalid_site | :invalid_max_payload}
  def callout_permissions(vendor, site, opts \\ []) do
    with {:ok, prefix} <- publish_prefix(vendor, site),
         {:ok, max_payload} <- resolve_max_payload(Keyword.get(opts, :max_payload)) do
      {:ok,
       %{
         publish: [prefix],
         publish_deny: @publish_deny,
         subscribe: [],
         subscribe_deny: [">"],
         payload: max_payload,
         subs: 0
       }}
    end
  end

  defp validate_token(value, error_reason) do
    if safe_subject_token?(value) do
      {:ok, value}
    else
      {:error, error_reason}
    end
  end

  defp resolve_max_payload(nil), do: {:ok, default_max_payload()}

  defp resolve_max_payload(bytes) when is_integer(bytes) and bytes > 0, do: {:ok, bytes}
  defp resolve_max_payload(_), do: {:error, :invalid_max_payload}

  defp safe_char?(c) when c in ?a..?z, do: true
  defp safe_char?(c) when c in ?A..?Z, do: true
  defp safe_char?(c) when c in ?0..?9, do: true
  defp safe_char?(?-), do: true
  defp safe_char?(?_), do: true
  defp safe_char?(_), do: false
end

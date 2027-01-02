defmodule ServiceRadar.NetworkConfig.ReturnDispatcher do
  @moduledoc """
  Publishes addressed `record-return:v1` commands (`<= 64 KiB`) to
  `addons.returns.ncm.v1` in `ADDON_RETURNS` with `Sr-Agent-Id`,
  `Sr-Addon-Instance`, `Nats-Msg-Id`, and `Nats-Expected-Stream` headers and
  awaits the JetStream PubAck.

  Plaintext credentials and secret runtime variables are rejected at this
  boundary; callers seal secrets with `seal_secrets/3` (AES-256-GCM bound to
  `return_id`) using the add-on instance's `Configure`-delivered envelope key.
  """

  alias ServiceRadar.NATS.JetStreamPublish

  @subject "addons.returns.ncm.v1"
  @stream "ADDON_RETURNS"
  @max_payload_bytes 65_536
  @forbidden_plaintext_keys [
    :username,
    "username",
    :password,
    "password",
    :private_key_pem,
    "private_key_pem",
    :enable_password,
    "enable_password",
    :client_cert_pem,
    "client_cert_pem",
    :client_key_pem,
    "client_key_pem",
    :ca_cert_pem,
    "ca_cert_pem",
    :secret_variables,
    "secret_variables",
    :gnmi_operations,
    "gnmi_operations"
  ]

  @spec subject() :: String.t()
  def subject, do: @subject

  @spec stream() :: String.t()
  def stream, do: @stream

  @spec max_payload_bytes() :: pos_integer()
  def max_payload_bytes, do: @max_payload_bytes

  @spec validate_payload_size(map()) :: :ok | {:error, :payload_too_large}
  def validate_payload_size(command) when is_map(command) do
    if byte_size(Jason.encode!(command)) > @max_payload_bytes,
      do: {:error, :payload_too_large},
      else: :ok
  end

  @doc """
  Seal collector credentials and `secret: true` runtime variables into an
  AES-256-GCM envelope bound to `return_id` (`AAD = "ncm-return:" <> return_id`)
  so plaintext secrets never enter the file-backed `ADDON_RETURNS` stream.
  """
  @spec seal_secrets(String.t(), String.t(), map()) :: {:ok, map()} | {:error, atom()}
  def seal_secrets(key_b64, return_id, bundle)
      when is_binary(key_b64) and is_binary(return_id) and is_map(bundle) do
    with {:ok, key} <- Base.decode64(key_b64),
         true <- byte_size(key) == 32,
         true <- byte_size(String.trim(return_id)) > 0 do
      nonce = :crypto.strong_rand_bytes(12)
      aad = "ncm-return:" <> return_id
      plaintext = Jason.encode!(bundle)

      {ciphertext, tag} =
        :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, plaintext, aad, 16, true)

      {:ok,
       %{
         "alg" => "A256GCM",
         "nonce_b64" => Base.encode64(nonce),
         "ciphertext_b64" => Base.encode64(ciphertext),
         "tag_b64" => Base.encode64(tag)
       }}
    else
      _ -> {:error, :invalid_envelope_key}
    end
  end

  def seal_secrets(_, _, _), do: {:error, :invalid_envelope_key}

  @spec dispatch(String.t(), String.t(), map(), keyword()) ::
          :ok
          | {:error,
             :payload_too_large
             | :missing_address
             | :missing_return_id
             | :plaintext_secrets_forbidden
             | term()}
  def dispatch(agent_id, addon_instance, command, opts \\ [])
      when is_binary(agent_id) and is_binary(addon_instance) and is_map(command) do
    trimmed_agent = String.trim(agent_id)
    trimmed_instance = String.trim(addon_instance)
    return_id = Map.get(command, :return_id) || Map.get(command, "return_id")

    cond do
      trimmed_agent == "" or trimmed_instance == "" ->
        {:error, :missing_address}

      not is_binary(return_id) or String.trim(return_id) == "" ->
        {:error, :missing_return_id}

      has_plaintext_secrets?(command) ->
        {:error, :plaintext_secrets_forbidden}

      true ->
        payload = Jason.encode!(command)

        if byte_size(payload) > @max_payload_bytes do
          {:error, :payload_too_large}
        else
          headers = [
            {"Nats-Msg-Id", String.trim(return_id)},
            {"Sr-Agent-Id", trimmed_agent},
            {"Sr-Addon-Instance", trimmed_instance},
            {"Nats-Expected-Stream", @stream}
          ]

          publish_command(payload, String.trim(return_id), headers, opts)
        end
    end
  end

  defp publish_command(payload, return_id, headers, opts) do
    case Keyword.get(opts, :publisher) do
      fun when is_function(fun, 3) ->
        fun.(@subject, payload, headers)

      nil ->
        publish_headers = Enum.reject(headers, fn {k, _} -> k == "Nats-Msg-Id" end)

        publish_opts =
          [msg_id: return_id, headers: publish_headers] ++
            Keyword.take(opts, [:request, :timeout])

        case JetStreamPublish.publish_acked(@subject, payload, publish_opts) do
          {:ok, %{stream: @stream}} -> :ok
          {:ok, %{stream: other}} -> {:error, {:unexpected_stream, other}}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp has_plaintext_secrets?(command) do
    Enum.any?(@forbidden_plaintext_keys, fn key ->
      case Map.fetch(command, key) do
        {:ok, val} when is_binary(val) and val != "" -> true
        {:ok, val} when is_map(val) and map_size(val) > 0 -> true
        {:ok, val} when is_list(val) and val != [] -> true
        _ -> false
      end
    end)
  end
end

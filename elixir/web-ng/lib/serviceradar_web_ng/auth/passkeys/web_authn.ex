defmodule ServiceRadarWebNG.Auth.Passkeys.WebAuthn do
  @moduledoc """
  Adapter between PublicKeyCredential JSON and erl_webauthn.
  Only the library parses authenticator data, checks the RP and signed
  client data, verifies signatures and decides counter and backup state.
  """

  alias ServiceRadar.Identity.Passkey

  def relying_party(url) when is_list(url) do
    with "https" <- url[:scheme],
         host when is_binary(host) <- url[:host],
         host = String.downcase(host, :ascii),
         true <- String.contains?(host, "."),
         port when is_integer(port) and port in 1..65_535 <- Keyword.get(url, :port, 443),
         origin = if(port == 443, do: "https://#{host}", else: "https://#{host}:#{port}"),
         rp = %{rp_id: host, rp_name: "ServiceRadar", origins: [origin]},
         :ok <- :webauthn.validate_rp(rp) do
      {:ok, rp}
    else
      _ -> {:error, :invalid_origin}
    end
  end

  def relying_party(_url), do: {:error, :invalid_origin}

  def registration_options(rp, user, exclude) do
    # A random account UUID gives each RP an opaque, stable handle even
    # when two browsers enroll concurrently or the user's email changes.
    handle = :crypto.hash(:sha256, ["ServiceRadar WebAuthn", 0, rp.rp_id, 0, user.id])

    options = %{
      user_handle: handle,
      name: to_string(user.email),
      display_name: user.display_name || to_string(user.email),
      exclude_credentials: exclude,
      resident_key: :required,
      user_verification: :required
    }

    rp |> :webauthn.registration_options(options) |> pack()
  end

  def authentication_options(rp) do
    rp |> :webauthn.authentication_options(%{user_verification: :required}) |> pack()
  end

  # Only the server-generated expected map is persisted. It never crosses
  # the browser boundary and must survive a change of web node unchanged.
  defp pack({:ok, public, expected}), do: {:ok, public, :erlang.term_to_binary(expected)}
  defp pack({:error, _}), do: {:error, :unavailable}

  defp unpack(record, %{rp_id: rp_id, origins: origins}) do
    # On a fresh replica the options module may never have run. Load its
    # vocabulary first so :safe recognizes its atoms without creating any.
    Code.ensure_loaded!(:webauthn_options)

    case Plug.Crypto.non_executable_binary_to_term(record.expected, [:safe]) do
      %{rp_id: ^rp_id, origins: ^origins} = expected -> {:ok, expected}
      _other -> {:error, :denied}
    end
  rescue
    ArgumentError -> {:error, :denied}
  end

  def registration(rp, challenge, credential) do
    with {:ok, expected} <- unpack(challenge, rp),
         {:ok, fields, data} <- common(credential),
         {:ok, attestation} <- decode(data["attestationObject"]),
         response = Map.put(fields, :attestation_object, attestation),
         {:ok, %{uv_initialized: true} = key} <- :webauthn.verify_registration(response, expected) do
      {:ok, Map.take(key, Passkey.verification_fields())}
    else
      _ -> {:error, :denied}
    end
  end

  def assertion(credential) do
    with {:ok, fields, data} <- common(credential),
         {:ok, handle} <- decode(data["userHandle"], 64),
         {:ok, auth} <- decode(data["authenticatorData"]),
         {:ok, signature} <- decode(data["signature"]) do
      {:ok, Map.merge(fields, %{user_handle: handle, authenticator_data: auth, signature: signature})}
    end
  end

  def verify(rp, challenge, key, assertion) do
    stored = key |> Map.take(Passkey.verification_fields()) |> Map.put(:type, "public-key")

    with {:ok, expected} <- unpack(challenge, rp),
         {:ok, %{uv_trusted: true} = result} <- :webauthn.verify_authentication(assertion, stored, expected) do
      {:ok, Map.take(result, [:sign_count, :backup_state])}
    else
      _ -> {:error, :denied}
    end
  end

  defp common(%{"type" => "public-key", "rawId" => id, "id" => id, "response" => data} = input) when is_map(data) do
    with {:ok, raw} <- decode(id, 1023),
         {:ok, json} <- decode(data["clientDataJSON"]) do
      fields = %{
        type: "public-key",
        raw_id: raw,
        client_data_json: json,
        client_extensions: Map.get(input, "clientExtensionResults", %{})
      }

      {:ok, fields, data}
    end
  end

  defp common(_other), do: {:error, :denied}

  defp decode(value, max \\ 65_536)

  defp decode(value, max) when is_binary(value) and byte_size(value) <= div(max * 4 + 2, 3) do
    case Base.url_decode64(value, padding: false) do
      {:ok, bytes} when byte_size(bytes) > 0 and byte_size(bytes) <= max -> {:ok, bytes}
      _ -> {:error, :denied}
    end
  end

  defp decode(_value, _max), do: {:error, :denied}
end

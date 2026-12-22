defmodule ServiceRadar.NATS.CertificateAuthorizationToken do
  @moduledoc """
  NATS authorization request verification and response signing.

  The request must arrive on the protected authorization account subscription.
  A verified server signature proves the request bytes; it does not grant a
  certificate access. The caller must consult the durable certificate authority
  before signing an allow response. Only NATS-verified TLS chains are accepted.
  """

  alias NKEYS.Keypair

  @header %{"typ" => "JWT", "alg" => "ed25519-nkey"}
  @audience "nats-authorization-request"
  @max_request_bytes 65_536

  @doc "Generate a persistent NATS account or user signing key."
  def new_key(type) when type in [:account, :user] do
    prefix = if type == :account, do: 0, else: 20
    # nkeys 0.3.1 new_* returns an empty seed and encode_seed uses the wrong
    # seed prefix. Encode the NATS seed wire format before using its signer.
    bytes = <<18::5, prefix::5, 0::6, :crypto.strong_rand_bytes(32)::binary>>
    seed = Base.encode32(<<bytes::binary, NKEYS.CRC.compute(bytes)::little-16>>, padding: false)
    {:ok, key} = Keypair.from_seed(seed)
    %{seed: seed, public_key: Keypair.public_key(key)}
  end

  @doc "Validate a broker request addressed to this authorization issuer."
  def decode_request(token, issuer_nkey, now \\ System.system_time(:second))

  def decode_request(token, issuer_nkey, now)
      when is_binary(token) and byte_size(token) <= @max_request_bytes and is_integer(now) do
    with [header, body, signature] <- String.split(token, "."),
         {:ok, header_json} <- decode_json(header),
         true <- header_json == @header,
         {:ok, claims} <- decode_json(body),
         %{
           "iss" => "N" <> _ = server_id,
           "sub" => ^issuer_nkey,
           "aud" => @audience,
           "iat" => issued_at,
           "exp" => expires_at,
           "nats" =>
             %{
               "type" => "authorization_request",
               "version" => 2,
               "server_id" => %{"id" => server_id},
               "client_info" => %{"id" => connection_id} = client_info,
               "user_nkey" => "U" <> _ = user_nkey
             } = nats_claims
         } <- claims,
         true <- is_integer(issued_at) and is_integer(expires_at),
         true <- issued_at <= now + 1 and expires_at > now and expires_at <= now + 60,
         true <- is_integer(connection_id) and connection_id > 0,
         {:ok, _user_key} <- public_key(user_nkey, 160),
         {:ok, server_key} <- public_key(server_id, 104),
         {:ok, signature} <- Base.url_decode64(signature, padding: false),
         true <-
           :crypto.verify(:eddsa, :none, header <> "." <> body, signature, [server_key, :ed25519]),
         {:ok, auth_fields} <- extract_request_identity(nats_claims, client_info) do
      {:ok,
       Map.merge(
         %{
           user_nkey: user_nkey,
           server_id: server_id,
           connection_id: connection_id,
           mqtt_client_id: optional_non_empty(client_info["mqtt_id"]),
           tls_version: optional_non_empty(get_in(nats_claims, ["client_tls", "version"]))
         },
         auth_fields
       )}
    else
      _ -> {:error, :invalid_authorization_request}
    end
  rescue
    _ -> {:error, :invalid_authorization_request}
  end

  def decode_request(_, _, _), do: {:error, :invalid_authorization_request}

  defp extract_request_identity(
         %{"client_tls" => %{"verified_chains" => [[leaf_pem | _] | _]}},
         _client_info
       )
       when is_binary(leaf_pem) do
    case :public_key.pem_decode(leaf_pem) do
      [{:Certificate, der, :not_encrypted}] ->
        {:ok,
         %{
           auth_method: :mtls,
           fingerprint: Base.encode16(:crypto.hash(:sha256, der), case: :lower),
           certificate_der: der
         }}

      _ ->
        {:error, :invalid_certificate}
    end
  end

  defp extract_request_identity(%{"connect_opts" => %{"user" => username, "pass" => password}}, %{
         "mqtt_id" => mqtt_id
       })
       when is_binary(mqtt_id) and mqtt_id != "" and is_binary(username) and username != "" and
              is_binary(password) and
              password != "" do
    {:ok,
     %{
       auth_method: :mqtt_credentials,
       fingerprint: nil,
       certificate_der: nil,
       username: username,
       password: password
     }}
  end

  defp extract_request_identity(_nats_claims, _client_info), do: {:error, :missing_identity}

  defp optional_non_empty(value) when is_binary(value) and value != "", do: value
  defp optional_non_empty(_), do: nil

  @doc "Verify a user JWT's issuer signature and return the user NKEY it authorizes."
  @spec verify_user_jwt(String.t()) :: {:ok, String.t()} | {:error, :invalid_user_jwt}
  def verify_user_jwt(token) when is_binary(token) do
    with [header, body, signature] <- String.split(token, "."),
         {:ok, @header} <- decode_json(header),
         {:ok,
          %{
            "iss" => "A" <> _ = issuer,
            "sub" => "U" <> _ = user_nkey,
            "nats" => %{"type" => "user"}
          }} <- decode_json(body),
         {:ok, issuer_key} <- public_key(issuer, 0),
         {:ok, signature} <- Base.url_decode64(signature, padding: false),
         true <-
           :crypto.verify(:eddsa, :none, header <> "." <> body, signature, [issuer_key, :ed25519]) do
      {:ok, user_nkey}
    else
      _ -> {:error, :invalid_user_jwt}
    end
  end

  @doc "Bound a hub session by its certificate and a jittered broker-enforced grant."
  def grant_expiry(%DateTime{} = not_after) do
    ttl = Application.get_env(:serviceradar, :nats_certificate_grant_ttl_seconds, 43_200)
    jitter = div(ttl, 5)
    seconds = ttl - jitter + :rand.uniform(2 * jitter + 1) - 1
    min(System.system_time(:second) + seconds, DateTime.to_unix(not_after))
  end

  @doc "Sign an allow or deny response for a previously verified request."
  def encode_response(
        request,
        decision,
        %Keypair{} = signer,
        account,
        now \\ System.system_time(:second)
      ) do
    result =
      case decision do
        {:allow, %{expires_at: expires_at} = permissions} ->
          {publish, subscribe} = user_permissions(permissions)
          subject_id = grant_subject_id(request)

          user =
            encode(
              %{
                "sub" => request.user_nkey,
                "aud" => account,
                "name" => grant_name(subject_id, permissions),
                "exp" => expires_at,
                "nats" => %{
                  "type" => "user",
                  "version" => 2,
                  "pub" => publish,
                  "sub" => subscribe,
                  "subs" => Map.get(permissions, :subs, -1),
                  "data" => -1,
                  "payload" => Map.get(permissions, :payload, -1)
                }
              },
              signer,
              now
            )

          %{"jwt" => user}

        {:deny, reason} when is_binary(reason) ->
          %{"error" => reason}
      end

    encode(
      %{
        "sub" => request.user_nkey,
        "aud" => request.server_id,
        "exp" => now + 30,
        "nats" => Map.merge(result, %{"type" => "authorization_response", "version" => 2})
      },
      signer,
      now
    )
  end

  @doc """
  The user name an allow response signs: the certificate fingerprint, a dot,
  and the SHA-256 of the publish and subscribe permissions the user JWT carries.

  NATS 2.14 makes a callout user's JWT `name` the connection's
  `authorized_user` in an authenticated CONNZ listing, so the hub scan can find
  a session whose grant is not the current one, including one an earlier
  release granted under the bare fingerprint.
  """
  def grant_name(fingerprint, permissions) do
    {publish, subscribe} = user_permissions(permissions)

    digest =
      [grant_permission(publish), grant_permission(subscribe)]
      |> Jason.encode!()
      |> go_html_escape()
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    fingerprint <> "." <> digest
  end

  defp user_permissions(%{publish: publish, subscribe: subscribe} = permissions) do
    {subject_permissions(publish, Map.get(permissions, :publish_deny, [])),
     subject_permissions(subscribe, Map.get(permissions, :subscribe_deny, []))}
  end

  # An empty JWT allow list means unrestricted access to NATS, while the
  # managed policy uses an empty list to grant no subjects.
  defp subject_permissions([], deny), do: %{"deny" => Enum.uniq([">" | deny])}
  defp subject_permissions(allow, deny), do: %{"allow" => allow, "deny" => deny}

  defp grant_subject_id(%{fingerprint: fp}) when is_binary(fp) and fp != "", do: fp

  defp grant_subject_id(%{username: username}) when is_binary(username) and username != "" do
    "mqtt:" <> Base.encode16(:crypto.hash(:sha256, username), case: :lower)
  end

  defp grant_subject_id(%{user_nkey: user_nkey}) when is_binary(user_nkey), do: user_nkey

  defp grant_permission(permission) do
    ["allow", "deny"]
    |> Enum.flat_map(fn key ->
      case Map.get(permission, key, []) do
        [] -> []
        subjects -> [{key, subjects}]
      end
    end)
    |> Jason.OrderedObject.new()
  end

  defp go_html_escape(json) do
    json
    |> String.replace("&", "\\u0026")
    |> String.replace("<", "\\u003c")
    |> String.replace(">", "\\u003e")
    |> String.replace("\u2028", "\\u2028")
    |> String.replace("\u2029", "\\u2029")
  end

  defp encode(claims, signer, now) do
    claims = Map.merge(claims, %{"iss" => Keypair.public_key(signer), "iat" => now})

    id =
      claims
      |> Jason.encode!()
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode32(padding: false)

    header = @header |> Jason.encode!() |> Base.url_encode64(padding: false)
    body = claims |> Map.put("jti", id) |> Jason.encode!() |> Base.url_encode64(padding: false)
    unsigned = header <> "." <> body
    unsigned <> "." <> Base.url_encode64(Keypair.sign(signer, unsigned), padding: false)
  end

  defp decode_json(encoded) do
    with {:ok, json} <- Base.url_decode64(encoded, padding: false), do: Jason.decode(json)
  end

  # nkeys 0.3.1 from_public/1 computes CRC over the key alone. NATS includes
  # the prefix byte; verify the complete encoded payload before using the key.
  defp public_key(encoded, prefix) do
    with {:ok, <<^prefix, key::binary-size(32), checksum::little-16>>} <-
           Base.decode32(encoded, padding: false),
         true <- NKEYS.CRC.compute(<<prefix, key::binary>>) == checksum do
      {:ok, key}
    else
      _ -> {:error, :invalid_nkey}
    end
  end
end

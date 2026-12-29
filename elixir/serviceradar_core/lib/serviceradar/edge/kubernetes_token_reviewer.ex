defmodule ServiceRadar.Edge.KubernetesTokenReviewer do
  @moduledoc """
  Verifies Kubernetes Projected ServiceAccount Tokens via the Kubernetes
  `authentication.k8s.io/v1` `TokenReview` API against an explicit
  namespace/ServiceAccount-to-collector-type attestation policy.
  """

  @default_audience "serviceradar-collector-enrollment"
  @default_sa_token_path "/var/run/secrets/kubernetes.io/serviceaccount/token"
  @default_sa_ca_path "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"

  @collector_type_map %{
    "log_collector" => :log_collector,
    "log-collector" => :log_collector,
    "flowgger" => :flowgger,
    "otel" => :otel,
    "flow_collector" => :flow_collector,
    "flow-collector" => :flow_collector,
    "netflow" => :netflow,
    "sflow" => :sflow,
    "trapd" => :trapd,
    "bmp" => :bmp,
    "bmp-collector" => :bmp,
    "gnmi" => :gnmi,
    "gnmi-collector" => :gnmi,
    "k8s_inventory" => :k8s_inventory,
    "k8s-inventory" => :k8s_inventory,
    "trivy_sidecar" => :trivy_sidecar,
    "trivy-sidecar" => :trivy_sidecar,
    "falcosidekick" => :falcosidekick
  }

  @type identity :: %{
          namespace: String.t(),
          service_account: String.t(),
          collector_type: atom(),
          workload_identity: String.t()
        }

  @type review_error ::
          :invalid_token
          | :unsupported_collector_type
          | :policy_unavailable
          | :token_review_unavailable
          | :unauthenticated
          | :unauthorized_service_account

  @doc "Default expected audience for projected collector enrollment tokens."
  @spec default_audience() :: String.t()
  def default_audience, do: @default_audience

  @doc "Normalizes a collector type atom or string using the static collector catalog."
  @spec parse_collector_type(atom() | String.t()) ::
          {:ok, atom()} | {:error, :unsupported_collector_type}
  def parse_collector_type(type) when is_atom(type) and not is_nil(type) do
    parse_collector_type(Atom.to_string(type))
  end

  def parse_collector_type(type) when is_binary(type) do
    case Map.fetch(@collector_type_map, String.trim(type)) do
      {:ok, atom} -> {:ok, atom}
      :error -> {:error, :unsupported_collector_type}
    end
  end

  def parse_collector_type(_), do: {:error, :unsupported_collector_type}

  @doc """
  Verifies a projected ServiceAccount token and checks authorization for the
  requested `collector_type` against the configured attestation policy.

  ## Options

    * `:policy_file` - Path to a YAML/JSON attestation policy file. Defaults to
      `Application.get_env(:serviceradar, :collector_attestation_policy_file)`.
    * `:policy` - Pre-parsed policy map (optional override).
    * `:audience` - Override expected token audience.
    * `:token_review_client` - Injectable client function `(token, audience, opts) ->
      {:ok, response_map} | {:error, reason}` used for testing or custom transports.
  """
  @spec verify(String.t(), atom() | String.t(), keyword()) ::
          {:ok, identity()} | {:error, review_error()}
  def verify(token, collector_type, opts \\ []) do
    with :ok <- validate_token(token),
         {:ok, type_atom} <- parse_collector_type(collector_type),
         {:ok, policy} <- load_policy(opts),
         expected_audience = opts[:audience] || policy.audience || @default_audience,
         {:ok, review} <- call_token_review(token, expected_audience, opts),
         {:ok, namespace, service_account} <- extract_authenticated_sa(review, expected_audience),
         :ok <-
           authorize_binding(policy, namespace, service_account, type_atom, expected_audience) do
      {:ok,
       %{
         namespace: namespace,
         service_account: service_account,
         collector_type: type_atom,
         workload_identity: "k8s:#{namespace}:#{service_account}:#{type_atom}"
       }}
    end
  end

  defp validate_token(token) when is_binary(token) do
    if String.trim(token) == "", do: {:error, :invalid_token}, else: :ok
  end

  defp validate_token(_), do: {:error, :invalid_token}

  defp load_policy(opts) do
    cond do
      is_map(opts[:policy]) ->
        normalize_policy(opts[:policy])

      path =
          opts[:policy_file] ||
            Application.get_env(:serviceradar, :collector_attestation_policy_file) ->
        read_policy_file(path)

      true ->
        {:error, :policy_unavailable}
    end
  end

  defp read_policy_file(path) when is_binary(path) and path != "" do
    with {:ok, raw} <- File.read(path),
         {:ok, decoded} <- decode_policy(path, raw) do
      normalize_policy(decoded)
    else
      _ -> {:error, :policy_unavailable}
    end
  end

  defp read_policy_file(_), do: {:error, :policy_unavailable}

  defp decode_policy(path, raw) do
    if String.ends_with?(String.downcase(path), ".json") do
      Jason.decode(raw)
    else
      case YamlElixir.read_from_string(raw) do
        {:ok, data} -> {:ok, data}
        {:error, _} -> Jason.decode(raw)
      end
    end
  end

  defp normalize_policy(raw) when is_map(raw) do
    audience =
      case Map.get(raw, "audience") || Map.get(raw, :audience) do
        value when is_binary(value) ->
          trimmed = String.trim(value)
          if trimmed == "", do: @default_audience, else: trimmed

        _ ->
          @default_audience
      end

    raw_bindings = Map.get(raw, "bindings") || Map.get(raw, :bindings)

    if is_list(raw_bindings) do
      with {:ok, bindings} <- parse_bindings(raw_bindings) do
        {:ok, %{audience: audience, bindings: bindings}}
      end
    else
      {:error, :policy_unavailable}
    end
  end

  defp normalize_policy(_), do: {:error, :policy_unavailable}

  defp parse_bindings(entries) do
    entries
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
      case parse_binding(entry) do
        {:ok, binding} -> {:cont, {:ok, [binding | acc]}}
        :error -> {:halt, {:error, :policy_unavailable}}
      end
    end)
    |> case do
      {:ok, bindings} -> {:ok, Enum.reverse(bindings)}
      error -> error
    end
  end

  defp parse_binding(entry) when is_map(entry) do
    namespace = fetch_string(entry, "namespace")
    service_account = fetch_string(entry, "service_account")
    collector_type = Map.get(entry, "collector_type") || Map.get(entry, :collector_type)
    audience = fetch_string(entry, "audience")

    with true <- is_binary(namespace) and namespace != "",
         true <- is_binary(service_account) and service_account != "",
         {:ok, type_atom} <- parse_collector_type(collector_type) do
      {:ok,
       %{
         namespace: namespace,
         service_account: service_account,
         collector_type: type_atom,
         audience: audience
       }}
    else
      _ -> :error
    end
  end

  defp parse_binding(_), do: :error

  defp fetch_string(map, key) do
    atom_key =
      case key do
        "namespace" -> :namespace
        "service_account" -> :service_account
        "audience" -> :audience
      end

    case Map.get(map, key) || Map.get(map, atom_key) do
      value when is_binary(value) ->
        trimmed = String.trim(value)
        if trimmed == "", do: nil, else: trimmed

      _ ->
        nil
    end
  end

  defp call_token_review(token, audience, opts) do
    client = opts[:token_review_client] || (&default_token_review/3)

    case client.(token, audience, opts) do
      {:ok, response} when is_map(response) -> {:ok, response}
      {:error, :unauthenticated} -> {:error, :unauthenticated}
      {:error, _} -> {:error, :token_review_unavailable}
      _ -> {:error, :token_review_unavailable}
    end
  end

  defp default_token_review(token, audience, opts) do
    host = Keyword.get(opts, :kubernetes_host) || System.get_env("KUBERNETES_SERVICE_HOST")
    port = Keyword.get(opts, :kubernetes_port) || System.get_env("KUBERNETES_SERVICE_PORT", "443")
    token_path = Keyword.get(opts, :sa_token_path, @default_sa_token_path)
    ca_path = Keyword.get(opts, :sa_ca_path, @default_sa_ca_path)

    with true <- is_binary(host) and host != "",
         {:ok, reviewer_token} <- File.read(token_path),
         true <- File.exists?(ca_path) do
      url = "https://#{host}:#{port}/apis/authentication.k8s.io/v1/tokenreviews"

      body = %{
        "apiVersion" => "authentication.k8s.io/v1",
        "kind" => "TokenReview",
        "spec" => %{
          "token" => token,
          "audiences" => [audience]
        }
      }

      headers = [
        {"authorization", "Bearer " <> String.trim(reviewer_token)},
        {"content-type", "application/json"},
        {"accept", "application/json"}
      ]

      connect_options = [
        transport_opts: [
          verify: :verify_peer,
          cacertfile: ca_path
        ]
      ]

      case Req.post(url,
             json: body,
             headers: headers,
             connect_options: connect_options,
             retry: false
           ) do
        {:ok, %Req.Response{status: status, body: resp_body}}
        when status in 200..299 and is_map(resp_body) ->
          {:ok, resp_body}

        {:ok, %Req.Response{status: status}} when status in [401, 403] ->
          {:error, :unauthenticated}

        _ ->
          {:error, :token_review_unavailable}
      end
    else
      _ -> {:error, :token_review_unavailable}
    end
  end

  defp extract_authenticated_sa(review, expected_audience) do
    status = Map.get(review, "status") || Map.get(review, :status) || %{}
    authenticated? = Map.get(status, "authenticated") || Map.get(status, :authenticated)
    user = Map.get(status, "user") || Map.get(status, :user) || %{}
    username = Map.get(user, "username") || Map.get(user, :username)
    audiences = Map.get(status, "audiences") || Map.get(status, :audiences)

    cond do
      authenticated? != true ->
        {:error, :unauthenticated}

      is_list(audiences) and expected_audience not in audiences ->
        {:error, :unauthenticated}

      true ->
        parse_service_account_username(username)
    end
  end

  defp parse_service_account_username(username) when is_binary(username) do
    case String.split(username, ":") do
      ["system", "serviceaccount", namespace, service_account]
      when namespace != "" and service_account != "" ->
        {:ok, namespace, service_account}

      _ ->
        {:error, :unauthenticated}
    end
  end

  defp parse_service_account_username(_), do: {:error, :unauthenticated}

  defp authorize_binding(policy, namespace, service_account, collector_type, expected_audience) do
    matched? =
      Enum.any?(policy.bindings, fn binding ->
        binding.namespace == namespace and
          binding.service_account == service_account and
          binding.collector_type == collector_type and
          (is_nil(binding.audience) or binding.audience == expected_audience)
      end)

    if matched?, do: :ok, else: {:error, :unauthorized_service_account}
  end
end

defmodule ServiceRadar.Catalog.SecretFreeValidator do
  @moduledoc """
  Pre-flight secret-free scanner for Solution Packs, browser exports, and GitOps
  pushes (`2.4`, Decision 2).

  Guarantees that no pack directory tree, `.srpack` archive, HTTP export payload,
  or GitOps blob contains:
  - Forbidden secret-bearing JSON keys (`password`, `secret`, `secret_payload`,
    `encrypted_secret_payload`, `private_key`, `api_key`, `access_token`,
    `session_token`, `auth_passphrase`, `priv_passphrase`, `community_string`,
    `credential_secret_id`, `credential_rule_id`, etc.)
  - Literal HTTP authentication headers (`Authorization: Bearer ...`, `Basic ...`)
  - Known API token / PAT / key literals (`ghp_`, `github_pat_`, `glpat-`,
    `xoxb-`, `AKIA...`, JWT `eyJ...`, PEM `-----BEGIN ... PRIVATE KEY-----`)
  """

  @type violation :: %{
          file: String.t(),
          path: String.t(),
          code: String.t(),
          message: String.t()
        }

  @forbidden_keys MapSet.new(~w(
    password
    encrypted_password
    secret
    client_secret
    secret_key
    secret_payload
    encrypted_secret_payload
    private_key
    ssh_private_key
    api_key
    api_token
    access_token
    refresh_token
    bearer_token
    auth_token
    session_token
    access_key
    access_key_id
    secret_access_key
    auth_passphrase
    priv_passphrase
    community_string
    credential_secret_id
    credential_rule_id
    credentials_encrypted
    pat
    github_token
    gitlab_token
    gitea_token
  ))

  @forbidden_header_names MapSet.new(~w(
    authorization
    proxy-authorization
    x-api-key
    api-key
    x-auth-token
    x-gitlab-token
  ))

  @placeholder_only_regex ~r/\A\s*(?:\{\{\s*[a-zA-Z0-9._-]+\s*\}\}|\$\{\s*[a-zA-Z0-9._-]+\s*\})\s*\z/

  @token_patterns [
    {"pem_private_key", ~r/-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----/,
     "contains PEM private key material"},
    {"github_pat", ~r/\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{16,}\b/,
     "contains a GitHub personal access token literal"},
    {"github_fine_grained_pat", ~r/\bgithub_pat_[A-Za-z0-9_]{16,}\b/,
     "contains a GitHub fine-grained PAT literal"},
    {"gitlab_pat", ~r/\bglpat-[A-Za-z0-9_-]{12,}\b/,
     "contains a GitLab personal access token literal"},
    {"slack_token", ~r/\bxox[baprs]-[A-Za-z0-9-]{10,}\b/, "contains a Slack token literal"},
    {"aws_access_key", ~r/\bAKIA[0-9A-Z]{16}\b/, "contains an AWS access key ID literal"},
    {"jwt_literal", ~r/\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b/,
     "contains a JWT token literal"},
    {"auth_header_literal",
     ~r/(?i)\bauthorization\s*:\s*(?:bearer|basic|token|apikey|digest|aws4-hmac-sha256)\s+(?!\{\{|\$\{)\S+/,
     "contains a literal Authorization header value"}
  ]

  @header_auth_scheme_regex ~r/(?i)\A\s*(?:bearer|basic|token|apikey|digest|aws4-hmac-sha256)\s+(?!\{\{|\$\{)\S+/

  @doc """
  Scans an entire pack file tree (`%{relative_path => binary_or_decoded_map}`) and
  returns `:ok` or `{:error, [violation()]}` identifying every offending file and
  JSON path.

  Options:
  - `:skip_raw_scan_paths` -- list or `MapSet` of safe `dashboard_packages/`
    renderer paths (`.js`, `.mjs`, `.wasm`) excluded from raw-string heuristic
    scanning. JSON files (including `dashboard_packages/<slug>/manifest.json`)
    are never skipped. When omitted, digest-verified `renderer_file` paths
    declared in root `manifest.json`'s `resources.dashboard_packages` are
    automatically excluded from raw-string scanning.
  """
  @spec validate_pack_tree(map(), keyword()) :: :ok | {:error, [violation()]}
  def validate_pack_tree(file_map, opts \\ []) when is_map(file_map) and is_list(opts) do
    skip_paths = build_skip_raw_scan_paths(file_map, opts)

    violations =
      file_map
      |> Enum.sort_by(fn {path, _} -> to_string(path) end)
      |> Enum.flat_map(fn {raw_path, content} ->
        path = to_string(raw_path)

        if MapSet.member?(skip_paths, path) and is_binary(content) do
          []
        else
          scan_pack_entry(path, content)
        end
      end)

    case violations do
      [] -> :ok
      list -> {:error, list}
    end
  end

  defp build_skip_raw_scan_paths(file_map, opts) do
    explicit =
      opts
      |> Keyword.get(:skip_raw_scan_paths, [])
      |> Enum.map(&to_string/1)
      |> Enum.filter(&safe_dashboard_renderer_path?/1)
      |> MapSet.new()

    derived = derive_verified_renderer_paths(file_map)
    MapSet.union(explicit, derived)
  end

  defp derive_verified_renderer_paths(file_map) do
    manifest =
      case Map.get(file_map, "manifest.json") do
        %{} = map ->
          map

        bytes when is_binary(bytes) ->
          case Jason.decode(bytes) do
            {:ok, %{} = map} -> map
            _ -> nil
          end

        _ ->
          nil
      end

    entries =
      case manifest do
        %{"resources" => %{"dashboard_packages" => list}} when is_list(list) -> list
        _ -> []
      end

    Enum.reduce(entries, MapSet.new(), fn entry, acc ->
      with %{"manifest_file" => manifest_file, "renderer_file" => renderer_file} <- entry,
           true <- safe_dashboard_manifest_path?(manifest_file),
           true <- safe_dashboard_renderer_path?(renderer_file),
           renderer_bytes when is_binary(renderer_bytes) <- Map.get(file_map, renderer_file),
           true <- renderer_digest_matches_manifest?(file_map, manifest_file, renderer_bytes) do
        MapSet.put(acc, renderer_file)
      else
        _ -> acc
      end
    end)
  end

  defp renderer_digest_matches_manifest?(file_map, manifest_file, renderer_bytes) do
    expected =
      case Map.get(file_map, manifest_file) do
        %{"renderer" => %{"sha256" => sha}} when is_binary(sha) ->
          sha

        bytes when is_binary(bytes) ->
          case Jason.decode(bytes) do
            {:ok, %{"renderer" => %{"sha256" => sha}}} when is_binary(sha) -> sha
            _ -> nil
          end

        _ ->
          nil
      end

    if is_binary(expected) do
      actual = :sha256 |> :crypto.hash(renderer_bytes) |> Base.encode16(case: :lower)
      String.downcase(expected) == actual
    else
      false
    end
  end

  defp safe_dashboard_manifest_path?(path) when is_binary(path) do
    safe_dashboard_package_path?(path) and String.ends_with?(String.downcase(path), ".json")
  end

  defp safe_dashboard_manifest_path?(_), do: false

  defp safe_dashboard_renderer_path?(path) when is_binary(path) do
    safe_dashboard_package_path?(path) and
      String.ends_with?(String.downcase(path), [".js", ".mjs", ".wasm"])
  end

  defp safe_dashboard_renderer_path?(_), do: false

  defp safe_dashboard_package_path?(path) do
    segments = String.split(path, "/")

    String.starts_with?(path, "dashboard_packages/") and
      not String.contains?(path, ["\\", <<0>>]) and
      not String.ends_with?(path, "/") and
      length(segments) >= 2 and
      Enum.all?(segments, &(&1 != "" and &1 not in [".", ".."]))
  end

  @doc """
  Scans a decoded JSON term for forbidden secret keys and token literals.
  """
  @spec validate_value(term(), String.t()) :: :ok | {:error, [violation()]}
  def validate_value(value, file \\ "document.json") do
    case scan_json(value, file, "$", false) do
      [] -> :ok
      list -> {:error, Enum.reverse(list)}
    end
  end

  @doc """
  Scans raw text (e.g., `README.md` or `assets/*.svg`) for embedded token/key literals.
  """
  @spec validate_text(String.t(), String.t()) :: :ok | {:error, [violation()]}
  def validate_text(text, file \\ "README.md") when is_binary(text) do
    case scan_string_literals(text, file, "$") do
      [] -> :ok
      list -> {:error, Enum.reverse(list)}
    end
  end

  defp scan_pack_entry(path, content) when is_map(content) do
    content
    |> scan_json(path, "$", false)
    |> Enum.reverse()
  end

  defp scan_pack_entry(path, content) when is_binary(content) do
    if String.ends_with?(path, ".json") do
      case Jason.decode(content) do
        {:ok, decoded} ->
          decoded
          |> scan_json(path, "$", false)
          |> Enum.reverse()

        {:error, err} ->
          [
            %{
              file: path,
              path: "$",
              code: "invalid_json",
              message: "failed to parse JSON (#{Exception.message(err)})"
            }
          ]
      end
    else
      content
      |> scan_string_literals(path, "$")
      |> Enum.reverse()
    end
  end

  defp scan_pack_entry(path, _other) do
    [
      %{
        file: path,
        path: "$",
        code: "invalid_entry_type",
        message: "pack file content must be a UTF-8 binary or decoded JSON map"
      }
    ]
  end

  defp scan_json(map, file, json_path, in_headers?) when is_map(map) and not is_struct(map) do
    map
    |> Enum.sort_by(fn {k, _} -> to_string(k) end)
    |> Enum.reduce([], fn {raw_key, val}, acc ->
      key = to_string(raw_key)
      normalized_key = normalize_key(key)
      child_path = "#{json_path}.#{key}"
      child_in_headers? = in_headers? or normalized_key == "headers"

      acc =
        cond do
          MapSet.member?(@forbidden_keys, normalized_key) ->
            [
              %{
                file: file,
                path: child_path,
                code: "forbidden_secret_key",
                message:
                  "forbidden secret or instance credential key #{inspect(key)}; use abstract credential_slots instead"
              }
              | acc
            ]

          in_headers? and MapSet.member?(@forbidden_header_names, String.downcase(key)) and
              not placeholder_only?(val) ->
            [
              %{
                file: file,
                path: child_path,
                code: "forbidden_auth_header",
                message:
                  "literal authentication header #{inspect(key)} is forbidden; bind a credential_slot instead"
              }
              | acc
            ]

          in_headers? and is_binary(val) and Regex.match?(@header_auth_scheme_regex, val) ->
            [
              %{
                file: file,
                path: child_path,
                code: "forbidden_auth_header_value",
                message: "literal credential scheme in HTTP header value is forbidden"
              }
              | acc
            ]

          true ->
            acc
        end

      scan_json(val, file, child_path, child_in_headers?) ++ acc
    end)
  end

  defp scan_json(list, file, json_path, in_headers?) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.reduce([], fn {item, idx}, acc ->
      scan_json(item, file, "#{json_path}[#{idx}]", in_headers?) ++ acc
    end)
  end

  defp scan_json(str, file, json_path, _in_headers?) when is_binary(str) do
    if placeholder_only?(str) do
      []
    else
      scan_string_literals(str, file, json_path)
    end
  end

  defp scan_json(_scalar, _file, _json_path, _in_headers?), do: []

  defp scan_string_literals(str, file, json_path) do
    Enum.reduce(@token_patterns, [], fn {code, regex, desc}, acc ->
      if Regex.match?(regex, str) do
        [
          %{
            file: file,
            path: json_path,
            code: code,
            message: "secret-free violation: #{desc}"
          }
          | acc
        ]
      else
        acc
      end
    end)
  end

  defp normalize_key(key) do
    key
    |> String.trim()
    |> String.replace("-", "_")
    |> String.downcase()
  end

  defp placeholder_only?(val) when is_binary(val), do: Regex.match?(@placeholder_only_regex, val)
  defp placeholder_only?(%{"$pack_param" => param}) when is_binary(param), do: true
  defp placeholder_only?(_other), do: false
end

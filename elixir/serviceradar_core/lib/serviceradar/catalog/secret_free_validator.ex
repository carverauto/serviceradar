defmodule ServiceRadar.Catalog.SecretFreeValidator do
  @moduledoc """
  Pre-flight secret-free scanner for Solution Packs, browser exports, and GitOps
  pushes (`2.4`, Decision 2).

  Checks pack content for the following patterns, subject to the verified
  renderer exception documented below:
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
    passwd
    encrypted_password
    secret
    client_secret
    secret_key
    secret_payload
    encrypted_secret_payload
    secret_access_key
    token
    api_token
    access_token
    refresh_token
    bearer_token
    auth_token
    session_token
    api_key
    x_api_key
    private_key
    ssh_private_key
    access_key
    access_key_id
    auth_passphrase
    priv_passphrase
    passphrase
    community_string
    credential_secret_id
    credential_rule_id
    credentials_encrypted
    pat
    github_token
    gitlab_token
    gitea_token
  ))

  @forbidden_instance_binding_keys MapSet.new(~w(
    credential_secret_id
    credential_rule_id
    dashboard_id
    dashboard_package_id
    owner_id
    actor_id
    created_by_id
    updated_by_id
    plugin_package_id
    catalog_repository_id
    installed_solution_pack_id
  ))

  @forbidden_header_names MapSet.new(~w(
    authorization
    proxy-authorization
    x-api-key
    api-key
    x-auth-token
    x-gitlab-token
  ))

  @allowed_manifest_dashboard_id_path_regex ~r/\A\$\.(?:dashboard_package_dependencies|resources\.dashboard_packages)\[\d+\]\.dashboard_id\z/
  @uuid_regex ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i
  @dashboard_pkg_slug_regex ~r/\A[a-z0-9][a-z0-9-]{0,126}\z/
  @hex64_regex ~r/\A[0-9a-f]{64}\z/
  @allowed_renderer_filenames ~w(renderer.js renderer.mjs renderer.wasm)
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
    {"aws_access_key", ~r/\b(?:AKIA|ASIA)[0-9A-Z]{16}\b/,
     "contains an AWS access key ID literal"},
    {"jwt_literal", ~r/\beyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b/,
     "contains a JWT token literal"},
    {"auth_header_literal",
     ~r/(?i)\bauthorization\s*:\s*(?:bearer|basic|token|apikey|digest|aws4-hmac-sha256)\s+(?!\{\{|\$\{)\S+/,
     "contains a literal Authorization header value"},
    {"standalone_auth_scheme",
     ~r/(?i)\A\s*(?:bearer|basic|aws4-hmac-sha256)\s+(?!\{\{|\$\{)[A-Za-z0-9._~+\/=-]{8,}/,
     "contains a literal authentication scheme credential"}
  ]

  @header_auth_scheme_regex ~r/(?i)\A\s*(?:bearer|basic|token|apikey|digest|aws4-hmac-sha256)\s+(?!\{\{|\$\{)\S+/

  @doc """
  Scans an entire pack file tree (`%{relative_path => binary_or_decoded_map}`) and
  returns `:ok` or `{:error, [violation()]}` identifying every offending file and
  JSON path.

  Raw-string heuristic scanning is skipped only for `renderer_file` entries
  declared in root `manifest.json`'s `resources.dashboard_packages` whose bytes
  match both `manifest.files[renderer_file]` and `renderer.sha256` in their
  sibling `dashboard_packages/<slug>/manifest.json`. JSON files are never
  skipped.
  """
  @spec validate_pack_tree(map(), keyword()) :: :ok | {:error, [violation()]}
  def validate_pack_tree(file_map, _opts \\ []) when is_map(file_map) do
    skip_paths = derive_verified_renderer_paths(file_map)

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

    {root_files, entries} =
      case manifest do
        %{"files" => %{} = files, "resources" => %{"dashboard_packages" => list}}
        when is_list(list) ->
          {files, list}

        _ ->
          {%{}, []}
      end

    Enum.reduce(entries, MapSet.new(), fn entry, acc ->
      with %{"manifest_file" => manifest_file, "renderer_file" => renderer_file} <- entry,
           {:ok, slug} <- dashboard_manifest_slug(manifest_file),
           true <- sibling_dashboard_renderer_path?(renderer_file, slug),
           renderer_bytes when is_binary(renderer_bytes) <- Map.get(file_map, renderer_file),
           true <- root_file_digest_matches?(root_files, renderer_file, renderer_bytes),
           true <- manifest_entry_digest_matches?(root_files, file_map, manifest_file),
           true <-
             renderer_digest_matches_manifest?(
               file_map,
               manifest_file,
               renderer_file,
               renderer_bytes
             ) do
        MapSet.put(acc, renderer_file)
      else
        _ -> acc
      end
    end)
  end

  defp root_file_digest_matches?(root_files, path, bytes) when is_binary(bytes) do
    case Map.get(root_files, path) do
      expected when is_binary(expected) ->
        normalized = String.downcase(expected)
        Regex.match?(@hex64_regex, normalized) and sha256_hex(bytes) == normalized

      _ ->
        false
    end
  end

  defp manifest_entry_digest_matches?(root_files, file_map, manifest_file) do
    case Map.get(file_map, manifest_file) do
      bytes when is_binary(bytes) -> root_file_digest_matches?(root_files, manifest_file, bytes)
      %{} -> true
      _ -> false
    end
  end

  defp renderer_digest_matches_manifest?(file_map, manifest_file, renderer_file, renderer_bytes) do
    renderer_info =
      case Map.get(file_map, manifest_file) do
        %{"renderer" => %{} = renderer} ->
          renderer

        bytes when is_binary(bytes) ->
          case Jason.decode(bytes) do
            {:ok, %{"renderer" => %{} = renderer}} -> renderer
            _ -> nil
          end

        _ ->
          nil
      end

    with %{"sha256" => expected, "artifact" => artifact}
         when is_binary(expected) and is_binary(artifact) <- renderer_info,
         true <- artifact == Path.basename(renderer_file),
         normalized = String.downcase(expected),
         true <- Regex.match?(@hex64_regex, normalized) do
      sha256_hex(renderer_bytes) == normalized
    else
      _ -> false
    end
  end

  defp sha256_hex(bytes) when is_binary(bytes) do
    :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)
  end

  defp dashboard_manifest_slug(path) when is_binary(path) do
    if safe_relative_segments?(path) do
      case String.split(path, "/") do
        ["dashboard_packages", slug, "manifest.json"] ->
          if Regex.match?(@dashboard_pkg_slug_regex, slug), do: {:ok, slug}, else: :error

        _ ->
          :error
      end
    else
      :error
    end
  end

  defp dashboard_manifest_slug(_), do: :error

  defp sibling_dashboard_renderer_path?(path, expected_slug)
       when is_binary(path) and is_binary(expected_slug) do
    if safe_relative_segments?(path) do
      case String.split(path, "/") do
        ["dashboard_packages", ^expected_slug, filename] ->
          filename in @allowed_renderer_filenames

        _ ->
          false
      end
    else
      false
    end
  end

  defp sibling_dashboard_renderer_path?(_, _), do: false

  defp safe_relative_segments?(path) do
    not String.contains?(path, ["\\", <<0>>]) and
      not String.starts_with?(path, "/") and
      not String.ends_with?(path, "/") and
      path
      |> String.split("/")
      |> Enum.all?(&(&1 != "" and &1 not in [".", ".."]))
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
    if String.ends_with?(String.downcase(path), ".json") do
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

      allowed_manifest_dashboard_id? =
        file == "manifest.json" and
          normalized_key == "dashboard_id" and
          Regex.match?(@allowed_manifest_dashboard_id_path_regex, child_path)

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

          MapSet.member?(@forbidden_instance_binding_keys, normalized_key) and
              not allowed_manifest_dashboard_id? ->
            [
              %{
                file: file,
                path: child_path,
                code: "forbidden_instance_uuid_key",
                message:
                  "forbidden deployment-local identifier key #{inspect(key)} in Solution Pack"
              }
              | acc
            ]

          is_binary(val) and Regex.match?(@uuid_regex, String.trim(val)) and
              (normalized_key == "id" or String.ends_with?(normalized_key, "_id")) ->
            [
              %{
                file: file,
                path: child_path,
                code: "forbidden_instance_uuid",
                message:
                  "live UUID value #{inspect(val)} on #{inspect(key)} is not permitted in portable Solution Packs"
              }
              | acc
            ]

          in_headers? and MapSet.member?(@forbidden_header_names, String.downcase(key)) ->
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
end

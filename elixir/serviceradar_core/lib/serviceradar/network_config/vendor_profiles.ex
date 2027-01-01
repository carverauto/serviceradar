defmodule ServiceRadar.NetworkConfig.VendorProfiles do
  @moduledoc """
  Loads the shared `go/cmd/serviceradar-ncm-chasm/vendors.json` catalog and
  exposes vendor normalization, startup-config eligibility, and inline-restore
  validation shared by `ChasmCompiler`, `Profile`, `Ingest`, and `Orchestrator`.
  """

  alias ServiceRadar.NetworkConfig.ReturnDispatcher

  @vendors_json_path Path.expand(
                       "../../../../../go/cmd/serviceradar-ncm-chasm/vendors.json",
                       __DIR__
                     )
  @external_resource @vendors_json_path

  @vendor_catalog @vendors_json_path |> File.read!() |> Jason.decode!()
  @cli_error_regex Map.fetch!(@vendor_catalog, "cli_error_regex")

  @vendor_profiles (for {vendor, spec} <- Map.fetch!(@vendor_catalog, "vendors"), into: %{} do
                      exit_cmds = Map.get(spec, "exit_config", [])

                      {vendor,
                       %{
                         disable_page:
                           case Map.get(spec, "disable_page") do
                             "" -> nil
                             v -> v
                           end,
                         enter_config:
                           case Map.get(spec, "enter_config") do
                             "" -> nil
                             v -> v
                           end,
                         exit_config:
                           case exit_cmds do
                             [] -> nil
                             list -> Enum.join(list, "\n")
                           end,
                         prompt_regex: Map.fetch!(spec, "prompt_regex"),
                         config_prompt_regex: Map.fetch!(spec, "config_prompt_regex"),
                         supports_startup: Map.get(spec, "supports_startup", false) == true,
                         restore_mode: Map.get(spec, "restore_mode", "unsupported")
                       }}
                    end)

  @supported_vendors @vendor_profiles |> Map.keys() |> Enum.sort()
  for_result = for {v, p} <- @vendor_profiles, p.supports_startup, do: v
  @startup_config_vendors Enum.sort(for_result)
  for_result =
    for {v, p} <- @vendor_profiles,
        p.restore_mode == "inline_override",
        do: v

  @inline_restore_vendors Enum.sort(for_result)
  for_result =
    for {v, p} <- @vendor_profiles,
        p.restore_mode == "staged_file_replace",
        do: v

  @staged_replace_vendors Enum.sort(for_result)

  @spec cli_error_regex() :: String.t()
  def cli_error_regex, do: @cli_error_regex

  @spec supported_vendors() :: [String.t()]
  def supported_vendors, do: @supported_vendors

  @spec normalize_vendor(term()) :: String.t() | term()
  def normalize_vendor(vendor) when is_binary(vendor),
    do: vendor |> String.trim() |> String.downcase()

  def normalize_vendor(other), do: other

  @spec normalize_vendor_list(term()) :: list() | term()
  def normalize_vendor_list(list) when is_list(list) do
    list
    |> Enum.map(&normalize_vendor/1)
    |> Enum.uniq()
  end

  def normalize_vendor_list(other), do: other

  @spec supported_vendor?(term()) :: boolean()
  def supported_vendor?(vendor) when is_binary(vendor) do
    Map.has_key?(@vendor_profiles, normalize_vendor(vendor))
  end

  def supported_vendor?(_), do: false

  @spec startup_config_vendors() :: [String.t()]
  def startup_config_vendors, do: @startup_config_vendors

  @spec supports_startup_config?(term()) :: boolean()
  def supports_startup_config?(vendor) when is_binary(vendor) do
    normalize_vendor(vendor) in @startup_config_vendors
  end

  def supports_startup_config?(_), do: false

  @spec fetch_profile(term()) :: {:ok, map()} | {:error, [String.t()]}
  def fetch_profile(vendor_syntax) when is_binary(vendor_syntax) do
    key = normalize_vendor(vendor_syntax)

    case Map.fetch(@vendor_profiles, key) do
      {:ok, profile} -> {:ok, profile}
      :error -> {:error, ["unsupported vendor syntax '#{vendor_syntax}'"]}
    end
  end

  def fetch_profile(other) do
    {:error, ["unsupported vendor syntax '#{inspect(other)}'"]}
  end

  @max_restore_body_bytes 4 * 1024 * 1024

  @spec validate_restore_vendor(term()) :: :ok | {:error, term()}
  def validate_restore_vendor(vendor) when is_binary(vendor) do
    norm = normalize_vendor(vendor)

    cond do
      not Map.has_key?(@vendor_profiles, norm) ->
        {:error, {:unsupported_vendor_syntax, vendor}}

      norm in @staged_replace_vendors ->
        {:error, {:restore_requires_staged_replace, norm}}

      norm not in @inline_restore_vendors ->
        {:error, {:unsupported_restore_vendor, norm}}

      true ->
        :ok
    end
  end

  def validate_restore_vendor(vendor), do: {:error, {:unsupported_restore_vendor, vendor}}

  @spec validate_restore(term(), term()) :: :ok | {:error, term()}
  def validate_restore(vendor, body) when is_binary(vendor) and is_binary(body) do
    with :ok <- validate_restore_vendor(vendor) do
      norm = normalize_vendor(vendor)

      cond do
        junos_set_format?(body) ->
          {:error, {:unsupported_restore_format, norm, "set"}}

        byte_size(body) > @max_restore_body_bytes ->
          {:error, {:restore_body_too_large, byte_size(body)}}

        body |> :zlib.gzip() |> Base.encode64() |> byte_size() >=
            ReturnDispatcher.max_payload_bytes() ->
          {:error, {:restore_payload_too_large, byte_size(body)}}

        true ->
          :ok
      end
    end
  end

  def validate_restore(vendor, _body), do: {:error, {:unsupported_restore_vendor, vendor}}

  @spec validate_config_kind(term(), term()) :: :ok | {:error, term()}
  def validate_config_kind(vendor, kind) when kind in [:running, "running"] do
    if supported_vendor?(vendor), do: :ok, else: {:error, {:unsupported_vendor_syntax, vendor}}
  end

  def validate_config_kind(vendor, kind) when kind in [:startup, "startup"] do
    cond do
      not supported_vendor?(vendor) ->
        {:error, {:unsupported_vendor_syntax, vendor}}

      not supports_startup_config?(vendor) ->
        {:error, {:unsupported_config_kind_for_vendor, vendor, "startup"}}

      true ->
        :ok
    end
  end

  def validate_config_kind(_vendor, kind), do: {:error, {:invalid_config_kind, kind}}

  defp junos_set_format?(body) do
    body
    |> String.split(~r/\r?\n/)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
    |> case do
      [] ->
        false

      lines ->
        Enum.all?(
          lines,
          &String.starts_with?(&1, ["set ", "delete ", "deactivate ", "activate "])
        )
    end
  end
end

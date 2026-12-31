defmodule ServiceRadarWebNGWeb.Settings.DeviceEnrichmentRulesLive.RuleFiles do
  @moduledoc false
  import Phoenix.Component
  import Phoenix.LiveView

  alias ServiceRadar.Inventory.DeviceEnrichmentRules
  alias ServiceRadarWebNGWeb.Settings.DeviceEnrichmentRulesLive.Rules

  Module.register_attribute(__MODULE__, :sobelow_skip, accumulate: true)

  def list_rule_files(dir) do
    override_files =
      dir
      |> Path.join("*.yaml")
      |> Path.wildcard()
      |> MapSet.new(&Path.basename/1)

    inactive_override_files =
      dir
      |> Path.join("*.yaml.disabled")
      |> Path.wildcard()
      |> Enum.map(&Path.basename/1)
      |> MapSet.new(&String.trim_trailing(&1, ".disabled"))

    builtin_files =
      builtin_rules_dir()
      |> Path.join("*.yaml")
      |> Path.wildcard()
      |> MapSet.new(&Path.basename/1)

    all_names =
      override_files
      |> MapSet.union(inactive_override_files)
      |> MapSet.union(builtin_files)
      |> MapSet.to_list()
      |> Enum.sort()

    Enum.map(all_names, fn name ->
      {source, state} =
        cond do
          MapSet.member?(override_files, name) -> {:override, :active}
          MapSet.member?(inactive_override_files, name) -> {:override, :inactive}
          true -> {:builtin, :active}
        end

      %{name: name, source: source, state: state}
    end)
  end

  def load_selected_file(socket, file) do
    with {:ok, normalized_file} <- normalize_file_name(file),
         {:ok, content, source, state} <-
           read_rule_file(socket.assigns.rules_dir, normalized_file),
         {:ok, rules} <- parse_file_rules(content, normalized_file) do
      socket
      |> assign(:selected_file, normalized_file)
      |> assign(:selected_file_source, source)
      |> assign(:selected_file_state, state)
      |> assign(
        :selected_file_mtime,
        if(source == :override and state == :active,
          do: file_mtime(socket.assigns.rules_dir, normalized_file)
        )
      )
      |> assign(:rules, rules)
    else
      {:error, reason} ->
        socket
        |> put_flash(:error, reason)
        |> assign(:selected_file, nil)
        |> assign(:selected_file_source, nil)
        |> assign(:selected_file_state, nil)
        |> assign(:selected_file_mtime, nil)
        |> assign(:rules, [])
    end
  end

  @sobelow_skip ["Traversal.FileModule"]
  def read_rule_file(rules_dir, file_name) do
    override_path = Path.join(rules_dir, file_name)
    inactive_override_path = override_path <> ".disabled"
    builtin_path = Path.join(builtin_rules_dir(), file_name)

    cond do
      File.exists?(override_path) ->
        case File.read(override_path) do
          {:ok, content} -> {:ok, content, :override, :active}
          {:error, reason} -> {:error, "Could not read #{file_name}: #{inspect(reason)}"}
        end

      File.exists?(inactive_override_path) ->
        case File.read(inactive_override_path) do
          {:ok, content} -> {:ok, content, :override, :inactive}
          {:error, reason} -> {:error, "Could not read #{file_name}: #{inspect(reason)}"}
        end

      File.exists?(builtin_path) ->
        case File.read(builtin_path) do
          {:ok, content} -> {:ok, content, :builtin, :active}
          {:error, reason} -> {:error, "Could not read #{file_name}: #{inspect(reason)}"}
        end

      true ->
        {:error, "Rule file not found: #{file_name}"}
    end
  end

  defp builtin_rules_dir do
    case :code.priv_dir(:serviceradar_core) do
      priv_dir when is_list(priv_dir) ->
        Path.join([List.to_string(priv_dir), "device_enrichment", "rules"])

      _ ->
        ""
    end
  end

  def ensure_selected_editable(socket) do
    cond do
      is_nil(socket.assigns.selected_file) ->
        {:error, "Select a rule file first"}

      socket.assigns.selected_file_source != :override ->
        {:error, "Built-in files are read-only. Create an override file to edit."}

      socket.assigns.selected_file_state != :active ->
        {:error, "File is inactive. Activate it before editing."}

      true ->
        :ok
    end
  end

  def deactivate_override_file(rules_dir, file_name) do
    active_path = Path.join(rules_dir, file_name)
    inactive_path = active_path <> ".disabled"

    cond do
      not File.exists?(active_path) ->
        {:error, "Only active override files can be deactivated"}

      File.exists?(inactive_path) ->
        {:error, "Inactive file already exists for #{file_name}"}

      true ->
        File.rename(active_path, inactive_path)
    end
  end

  def activate_override_file(rules_dir, file_name) do
    active_path = Path.join(rules_dir, file_name)
    inactive_path = active_path <> ".disabled"

    cond do
      File.exists?(active_path) ->
        {:error, "#{file_name} is already active"}

      not File.exists?(inactive_path) ->
        {:error, "Inactive override file not found for #{file_name}"}

      true ->
        File.rename(inactive_path, active_path)
    end
  end

  @sobelow_skip ["Traversal.FileModule"]
  def delete_override_file(rules_dir, file_name) do
    active_path = Path.join(rules_dir, file_name)
    inactive_path = active_path <> ".disabled"

    cond do
      File.exists?(active_path) ->
        File.rm(active_path)

      File.exists?(inactive_path) ->
        File.rm(inactive_path)

      true ->
        {:error, "Override file not found for #{file_name}"}
    end
  end

  def parse_file_rules(content, file_name) do
    case DeviceEnrichmentRules.decode_yaml(content) do
      {:ok, %{"rules" => rules}} when is_list(rules) ->
        {:ok, Enum.map(rules, &stringify_map_keys/1)}

      {:ok, %{rules: rules}} when is_list(rules) ->
        {:ok, Enum.map(rules, &stringify_map_keys/1)}

      {:ok, _} ->
        {:error, "#{file_name} is missing a top-level rules list"}

      {:error, reason} ->
        {:error, "Could not parse #{file_name}: #{inspect(reason)}"}
    end
  end

  defp stringify_map_keys(map) when is_map(map) do
    Map.new(map, fn {key, value} ->
      normalized_key =
        case key do
          k when is_atom(k) -> Atom.to_string(k)
          k -> to_string(k)
        end

      {normalized_key, stringify_map_keys(value)}
    end)
  end

  defp stringify_map_keys(list) when is_list(list), do: Enum.map(list, &stringify_map_keys/1)
  defp stringify_map_keys(value), do: value

  def normalize_file_name(file_name) when is_binary(file_name) do
    trimmed = String.trim(file_name)

    cond do
      trimmed == "" ->
        {:error, "File name is required"}

      trimmed != Path.basename(trimmed) ->
        {:error, "File name must not include directories"}

      not String.ends_with?(String.downcase(trimmed), ".yaml") ->
        {:error, "File name must end with .yaml"}

      true ->
        {:ok, trimmed}
    end
  end

  def normalize_file_name(_), do: {:error, "Invalid file name"}

  @sobelow_skip ["Traversal.FileModule"]
  def write_rules_file(dir, file_name, rules, expected_mtime \\ :any) do
    with :ok <- File.mkdir_p(dir),
         {:ok, normalized_name} <- normalize_file_name(file_name),
         :ok <- assert_unmodified(dir, normalized_name, expected_mtime),
         yaml = Rules.render_rules_yaml(rules),
         :ok <- File.write(Path.join(dir, normalized_name), yaml) do
      :ok
    else
      {:error, :stale_file} ->
        {:error, "Rule file changed on disk. Click Reload and re-apply your changes."}

      {:error, reason} ->
        {:error, "Failed to write file: #{inspect(reason)}"}
    end
  end

  defp assert_unmodified(_dir, _file_name, :any), do: :ok
  defp assert_unmodified(_dir, _file_name, nil), do: :ok

  defp assert_unmodified(dir, file_name, expected_mtime) do
    if file_mtime(dir, file_name) == expected_mtime do
      :ok
    else
      {:error, :stale_file}
    end
  end

  defp file_mtime(dir, file_name) do
    path = Path.join(dir, file_name)

    case File.stat(path) do
      {:ok, stat} -> stat.mtime
      _ -> nil
    end
  end
end

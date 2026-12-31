defmodule ServiceRadarWebNGWeb.Settings.DeviceEnrichmentRulesLive.Events do
  @moduledoc false
  import Phoenix.Component
  import Phoenix.LiveView

  alias ServiceRadar.Inventory.DeviceEnrichmentRules
  alias ServiceRadarWebNGWeb.Settings.DeviceEnrichmentRulesLive.Fields
  alias ServiceRadarWebNGWeb.Settings.DeviceEnrichmentRulesLive.RuleFiles
  alias ServiceRadarWebNGWeb.Settings.DeviceEnrichmentRulesLive.Rules

  def handle_event("open_new_file", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_new_file_modal, true)
     |> assign(:new_file_form, to_form(%{"file_name" => ""}, as: :new_file))}
  end

  def handle_event("cancel_new_file", _params, socket) do
    {:noreply, assign(socket, :show_new_file_modal, false)}
  end

  def handle_event("create_file", %{"new_file" => %{"file_name" => file_name}}, socket) do
    with {:ok, normalized_name} <- RuleFiles.normalize_file_name(file_name),
         false <- File.exists?(Path.join(socket.assigns.rules_dir, normalized_name)),
         :ok <- RuleFiles.write_rules_file(socket.assigns.rules_dir, normalized_name, []) do
      Rules.record_rules_audit(socket, :create_file, normalized_name, %{
        rules: Rules.rules_change_summary([], []),
        status: "success"
      })

      {:noreply,
       socket
       |> assign(:rule_files, RuleFiles.list_rule_files(socket.assigns.rules_dir))
       |> assign(:show_new_file_modal, false)
       |> put_flash(:info, "Created #{normalized_name}")
       |> RuleFiles.load_selected_file(normalized_name)}
    else
      true ->
        {:noreply, put_flash(socket, :error, "File already exists")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, reason)}
    end
  end

  def handle_event("select_file", %{"file" => file}, socket) do
    {:noreply, RuleFiles.load_selected_file(socket, file)}
  end

  def handle_event("deactivate_file", %{"file" => file}, socket) do
    with {:ok, normalized_file} <- RuleFiles.normalize_file_name(file),
         :ok <- RuleFiles.deactivate_override_file(socket.assigns.rules_dir, normalized_file) do
      Rules.record_rules_audit(socket, :deactivate_file, normalized_file, %{status: "success"})

      socket =
        socket
        |> assign(:rule_files, RuleFiles.list_rule_files(socket.assigns.rules_dir))
        |> put_flash(:info, "Deactivated #{normalized_file}")

      {:noreply,
       if socket.assigns.selected_file == normalized_file do
         RuleFiles.load_selected_file(socket, normalized_file)
       else
         socket
       end}
    else
      {:error, reason} ->
        {:noreply, put_flash(socket, :error, reason)}
    end
  end

  def handle_event("activate_file", %{"file" => file}, socket) do
    with {:ok, normalized_file} <- RuleFiles.normalize_file_name(file),
         :ok <- RuleFiles.activate_override_file(socket.assigns.rules_dir, normalized_file) do
      Rules.record_rules_audit(socket, :activate_file, normalized_file, %{status: "success"})

      socket =
        socket
        |> assign(:rule_files, RuleFiles.list_rule_files(socket.assigns.rules_dir))
        |> put_flash(:info, "Activated #{normalized_file}")

      {:noreply,
       if socket.assigns.selected_file == normalized_file do
         RuleFiles.load_selected_file(socket, normalized_file)
       else
         socket
       end}
    else
      {:error, reason} ->
        {:noreply, put_flash(socket, :error, reason)}
    end
  end

  def handle_event("delete_file", %{"file" => file}, socket) do
    with {:ok, normalized_file} <- RuleFiles.normalize_file_name(file),
         :ok <- RuleFiles.delete_override_file(socket.assigns.rules_dir, normalized_file) do
      Rules.record_rules_audit(socket, :delete_file, normalized_file, %{status: "success"})

      socket =
        socket
        |> assign(:rule_files, RuleFiles.list_rule_files(socket.assigns.rules_dir))
        |> put_flash(:info, "Deleted #{normalized_file}")

      {:noreply,
       if socket.assigns.selected_file == normalized_file do
         socket
         |> assign(:selected_file, nil)
         |> assign(:selected_file_source, nil)
         |> assign(:selected_file_state, nil)
         |> assign(:selected_file_mtime, nil)
         |> assign(:rules, [])
       else
         socket
       end}
    else
      {:error, reason} ->
        {:noreply, put_flash(socket, :error, reason)}
    end
  end

  def handle_event("reload_file", _params, socket) do
    case socket.assigns.selected_file do
      nil -> {:noreply, socket}
      file -> {:noreply, RuleFiles.load_selected_file(socket, file)}
    end
  end

  def handle_event("open_import_yaml", _params, socket) do
    if is_nil(socket.assigns.selected_file) do
      {:noreply, put_flash(socket, :error, "Select a rule file first")}
    else
      case RuleFiles.ensure_selected_editable(socket) do
        :ok ->
          {:noreply,
           socket
           |> assign(:show_import_modal, true)
           |> assign(:import_form, to_form(%{"yaml" => ""}, as: :import))}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, reason)}
      end
    end
  end

  def handle_event("cancel_import_yaml", _params, socket) do
    {:noreply, assign(socket, :show_import_modal, false)}
  end

  def handle_event("import_yaml", %{"import" => %{"yaml" => yaml}}, socket) do
    file_name = socket.assigns.selected_file
    before_rules = socket.assigns.rules

    with :ok <- RuleFiles.ensure_selected_editable(socket),
         true <- is_binary(file_name),
         {:ok, _} <- DeviceEnrichmentRules.parse_and_validate_yaml(yaml, file: file_name),
         {:ok, imported_rules} <- RuleFiles.parse_file_rules(yaml, file_name),
         :ok <-
           RuleFiles.write_rules_file(
             socket.assigns.rules_dir,
             file_name,
             imported_rules,
             socket.assigns.selected_file_mtime
           ) do
      Rules.record_rules_audit(socket, :import_yaml, file_name, %{
        rules: Rules.rules_change_summary(before_rules, imported_rules),
        status: "success"
      })

      {:noreply,
       socket
       |> assign(:show_import_modal, false)
       |> assign(:rules, imported_rules)
       |> RuleFiles.load_selected_file(file_name)
       |> put_flash(:info, "Imported YAML into #{file_name}")}
    else
      false ->
        {:noreply, put_flash(socket, :error, "Select a rule file first")}

      {:error, errors} when is_list(errors) ->
        {:noreply, put_flash(socket, :error, Enum.join(errors, "; "))}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, reason)}
    end
  end

  def handle_event("open_export_yaml", _params, socket) do
    case socket.assigns.selected_file do
      nil ->
        {:noreply, put_flash(socket, :error, "Select a rule file first")}

      file_name ->
        case RuleFiles.read_rule_file(socket.assigns.rules_dir, file_name) do
          {:ok, content, _source, _state} ->
            {:noreply,
             socket
             |> assign(:show_export_modal, true)
             |> assign(:export_yaml, content)}

          {:error, reason} ->
            {:noreply, put_flash(socket, :error, "Failed to read #{file_name}: #{inspect(reason)}")}
        end
    end
  end

  def handle_event("close_export_yaml", _params, socket) do
    {:noreply, assign(socket, :show_export_modal, false)}
  end

  def handle_event("download_export_yaml", _params, socket) do
    file_name = socket.assigns.selected_file || "device-enrichment-rules.yaml"
    yaml = socket.assigns.export_yaml || ""

    if String.trim(yaml) == "" do
      {:noreply, put_flash(socket, :error, "Nothing to download yet")}
    else
      Rules.record_rules_audit(socket, :export_yaml, file_name, %{
        status: "success",
        bytes: byte_size(yaml)
      })

      {:noreply,
       socket
       |> push_event("download_yaml", %{filename: file_name, content: yaml})
       |> put_flash(:info, "Downloading #{file_name}")}
    end
  end

  def handle_event("new_rule", _params, socket) do
    if is_nil(socket.assigns.selected_file) do
      {:noreply, put_flash(socket, :error, "Create or select a rule file first")}
    else
      case RuleFiles.ensure_selected_editable(socket) do
        :ok ->
          {:noreply,
           socket
           |> assign(:show_rule_editor, true)
           |> assign(:show_discard_rule_modal, false)
           |> assign(:editing_index, nil)
           |> assign(:rule_form_dirty, false)
           |> assign(:rule_form, to_form(Fields.default_rule_form(), as: :rule))}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, reason)}
      end
    end
  end

  def handle_event("edit_rule", %{"index" => index}, socket) do
    idx = Rules.parse_index(index)

    case Enum.at(socket.assigns.rules, idx) do
      nil ->
        {:noreply, put_flash(socket, :error, "Rule not found")}

      rule ->
        {:noreply,
         socket
         |> assign(:show_rule_editor, true)
         |> assign(:show_discard_rule_modal, false)
         |> assign(:editing_index, idx)
         |> assign(:rule_form_dirty, false)
         |> assign(:rule_form, to_form(Fields.rule_to_form(rule), as: :rule))}
    end
  end

  def handle_event("rule_form_changed", %{"rule" => params}, socket) do
    {:noreply,
     socket
     |> assign(:rule_form, to_form(params, as: :rule))
     |> assign(:rule_form_dirty, true)}
  end

  def handle_event("cancel_rule", _params, socket) do
    Fields.close_rule_editor(socket)
  end

  def handle_event("attempt_close_rule_editor", _params, socket) do
    Fields.close_rule_editor(socket)
  end

  def handle_event("rule_editor_escape", _params, socket) do
    if socket.assigns.show_discard_rule_modal do
      {:noreply, assign(socket, :show_discard_rule_modal, false)}
    else
      Fields.close_rule_editor(socket)
    end
  end

  def handle_event("keep_editing_rule", _params, socket) do
    {:noreply, assign(socket, :show_discard_rule_modal, false)}
  end

  def handle_event("discard_rule_changes", _params, socket) do
    {:noreply, Fields.reset_rule_editor(socket)}
  end

  def handle_event("save_rule", %{"rule" => params}, socket) do
    before_rules = socket.assigns.rules

    with :ok <- RuleFiles.ensure_selected_editable(socket),
         {:ok, rule} <- Fields.form_to_rule(params),
         {:ok, updated_rules} <-
           Rules.upsert_rule(socket.assigns.rules, socket.assigns.editing_index, rule),
         {:ok, validated_rules} <- Rules.validate_rules(updated_rules, socket.assigns.selected_file),
         :ok <-
           RuleFiles.write_rules_file(
             socket.assigns.rules_dir,
             socket.assigns.selected_file,
             validated_rules,
             socket.assigns.selected_file_mtime
           ) do
      Rules.record_rules_audit(socket, :save_rule, socket.assigns.selected_file, %{
        rule_id: Map.get(rule, "id"),
        editing_index: socket.assigns.editing_index,
        rules: Rules.rules_change_summary(before_rules, validated_rules),
        status: "success"
      })

      {:noreply,
       socket
       |> assign(:rules, validated_rules)
       |> RuleFiles.load_selected_file(socket.assigns.selected_file)
       |> Fields.reset_rule_editor()
       |> put_flash(:info, "Rule saved. Restart or reload core to apply changes.")}
    else
      {:error, reason} ->
        {:noreply, put_flash(socket, :error, reason)}
    end
  end

  def handle_event("delete_rule", %{"index" => index}, socket) do
    idx = Rules.parse_index(index)
    before_rules = socket.assigns.rules

    case Rules.remove_rule_at(socket.assigns.rules, idx) do
      {:ok, updated_rules} ->
        with {:ok, validated_rules} <- Rules.validate_rules(updated_rules, socket.assigns.selected_file),
             :ok <-
               RuleFiles.write_rules_file(
                 socket.assigns.rules_dir,
                 socket.assigns.selected_file,
                 validated_rules,
                 socket.assigns.selected_file_mtime
               ) do
          Rules.record_rules_audit(socket, :delete_rule, socket.assigns.selected_file, %{
            deleted_index: idx,
            rules: Rules.rules_change_summary(before_rules, validated_rules),
            status: "success"
          })

          {:noreply,
           socket
           |> assign(:rules, validated_rules)
           |> RuleFiles.load_selected_file(socket.assigns.selected_file)
           |> put_flash(:info, "Rule deleted. Restart or reload core to apply changes.")}
        else
          {:error, reason} ->
            {:noreply, put_flash(socket, :error, reason)}
        end

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, reason)}
    end
  end

  def handle_event("duplicate_rule", %{"index" => index}, socket) do
    idx = Rules.parse_index(index)
    before_rules = socket.assigns.rules

    case Enum.at(socket.assigns.rules, idx) do
      nil ->
        {:noreply, put_flash(socket, :error, "Rule not found")}

      rule ->
        duplicated = Fields.duplicate_rule(rule, socket.assigns.rules)

        with {:ok, validated_rules} <-
               Rules.validate_rules(socket.assigns.rules ++ [duplicated], socket.assigns.selected_file),
             :ok <-
               RuleFiles.write_rules_file(
                 socket.assigns.rules_dir,
                 socket.assigns.selected_file,
                 validated_rules,
                 socket.assigns.selected_file_mtime
               ) do
          Rules.record_rules_audit(socket, :duplicate_rule, socket.assigns.selected_file, %{
            source_index: idx,
            duplicated_rule_id: Map.get(duplicated, "id"),
            rules: Rules.rules_change_summary(before_rules, validated_rules),
            status: "success"
          })

          {:noreply,
           socket
           |> assign(:rules, validated_rules)
           |> RuleFiles.load_selected_file(socket.assigns.selected_file)
           |> put_flash(:info, "Rule duplicated")}
        else
          {:error, reason} ->
            {:noreply, put_flash(socket, :error, reason)}
        end
    end
  end

  def handle_event("move_rule_up", %{"index" => index}, socket) do
    Rules.move_rule(socket, Rules.parse_index(index), -1)
  end

  def handle_event("move_rule_down", %{"index" => index}, socket) do
    Rules.move_rule(socket, Rules.parse_index(index), 1)
  end

  def handle_event("simulate", %{"simulation" => %{"payload" => payload}}, socket) do
    with {:ok, decoded} <- Jason.decode(payload),
         true <- is_map(decoded),
         update = Rules.normalize_simulation_update(decoded),
         :ok <- DeviceEnrichmentRules.reload() do
      classification = DeviceEnrichmentRules.classify(update)

      {:noreply,
       socket
       |> assign(:simulation_form, to_form(%{"payload" => payload}, as: :simulation))
       |> assign(:simulation_result, %{update: update, classification: classification})}
    else
      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Invalid JSON payload: #{inspect(reason)}")}

      false ->
        {:noreply, put_flash(socket, :error, "Simulation payload must be a JSON object")}
    end
  end

  def handle_event("apply_now", _params, socket) do
    case Rules.apply_rules_now() do
      {:ok, nodes} ->
        Rules.record_rules_audit(socket, :apply_now, socket.assigns.selected_file || "all", %{
          status: "success",
          nodes: Enum.map(nodes, &to_string/1)
        })

        {:noreply,
         put_flash(
           socket,
           :info,
           "Applied rules on #{length(nodes)} core node(s): #{Enum.map_join(nodes, ", ", &to_string/1)}"
         )}

      {:error, :no_coordinator} ->
        Rules.record_rules_audit(socket, :apply_now, socket.assigns.selected_file || "all", %{
          status: "error",
          error: "no_coordinator"
        })

        {:noreply,
         put_flash(
           socket,
           :error,
           "No core coordinator found. Ensure core-elx is connected, then retry."
         )}

      {:error, reason} ->
        Rules.record_rules_audit(socket, :apply_now, socket.assigns.selected_file || "all", %{
          status: "error",
          error: inspect(reason)
        })

        {:noreply, put_flash(socket, :error, "Apply failed: #{inspect(reason)}")}
    end
  end
end

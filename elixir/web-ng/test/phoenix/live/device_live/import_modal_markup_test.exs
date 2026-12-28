defmodule ServiceRadarWebNGWeb.DeviceLive.ImportModalMarkupTest do
  @moduledoc """
  Rendered-output tests for the ImportModal component.

  These are pure function component tests: no database, no LiveView process,
  no endpoint. render_component/2 calls the HEEx function directly and returns
  HTML. Each test asserts what the operator would see in the browser.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.DeviceLive.IndexView.DeviceModal
  alias ServiceRadarWebNGWeb.DeviceLive.IndexView.Header
  alias ServiceRadarWebNGWeb.DeviceLive.IndexView.ImportModal

  @moduletag :db_free

  defp minimal_uploads do
    %{
      csv_file: %Phoenix.LiveView.UploadConfig{
        ref: "phx-csv_file",
        name: :csv_file,
        accept: ".csv",
        entries: [],
        errors: [],
        auto_upload?: false,
        max_entries: 1
      }
    }
  end

  defp base_assigns(overrides \\ []) do
    defaults = [
      uploads: minimal_uploads(),
      csv_preview: nil,
      csv_errors: [],
      csv_warnings: [],
      importing: false,
      import_result: nil,
      import_partition: "default",
      import_partition_error: nil,
      partition_options: [{"Default", "default"}]
    ]

    Keyword.merge(defaults, overrides)
  end

  defp a_preview_row do
    %{hostname: "server01.example.com", ip: nil, partition: nil, type: nil, tags: []}
  end

  defp finished_result(overrides \\ %{}) do
    Map.merge(
      %{created: 12, updated: 3, failed: 0, errors: [], skipped: [], skipped_count: 0, summary: nil},
      overrides
    )
  end

  defp outcome_badge(result) do
    badge =
      (&ImportModal.import_csv_modal/1)
      |> render_component(base_assigns(import_result: result))
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#import-outcome-badge")

    [class] = LazyHTML.attribute(badge, "class")
    variant = class |> String.split() |> Enum.find(&(&1 in ~w(sr-ui-badge-success sr-ui-badge-warning)))
    {String.trim(LazyHTML.text(badge)), variant}
  end

  describe "import in progress" do
    test "Import button shows Importing label and is disabled while the task runs" do
      html =
        render_component(
          &ImportModal.import_csv_modal/1,
          base_assigns(
            csv_preview: [a_preview_row()],
            importing: true
          )
        )

      assert html =~ "Importing"
      assert html =~ "disabled"
    end
  end

  describe "result summary" do
    test "a dry run that rejected rows while reading the file does not report a pass" do
      result = finished_result(%{dry_run: true, created: 0, updated: 0, failed: 0, skipped_count: 2})

      html = render_component(&ImportModal.import_csv_modal/1, base_assigns(import_result: result))

      assert html =~ "Dry run found errors"
      refute html =~ "Dry run passed"
    end

    test "the outcome badge is green only for a clean result" do
      group_error = ["Row 2: no such group: Nowhere"]

      assert outcome_badge(finished_result(%{dry_run: true, created: 0, updated: 0})) ==
               {"Dry run passed", "sr-ui-badge-success"}

      assert outcome_badge(finished_result(%{dry_run: true, created: 0, updated: 0, group_errors: group_error})) ==
               {"Dry run found errors", "sr-ui-badge-warning"}

      assert outcome_badge(finished_result(%{group_errors: group_error})) ==
               {"Completed with errors", "sr-ui-badge-warning"}

      assert outcome_badge(finished_result(%{warnings: ["Row 2: 2 other live devices share hostname 'dup.example.com'"]})) ==
               {"Completed with warnings", "sr-ui-badge-warning"}

      assert outcome_badge(finished_result()) == {"Success", "sr-ui-badge-success"}
    end

    test "renders hostname collision warnings in the result summary" do
      warning =
        "Row 2: 2 other live devices in partition 'default' already share hostname 'dup.example.com'; no de-duplication task was opened"

      html =
        render_component(
          &ImportModal.import_csv_modal/1,
          base_assigns(import_result: finished_result(%{warnings: [warning]}))
        )

      doc = LazyHTML.from_fragment(html)
      warning_text = doc |> LazyHTML.query("#import-warnings") |> LazyHTML.text()
      badge_text = doc |> LazyHTML.query("#import-outcome-badge") |> LazyHTML.text() |> String.trim()
      assert warning_text =~ warning
      assert badge_text == "Completed with warnings"
    end

    test "result tiles render the created, updated, failed, and skipped counts" do
      result =
        finished_result(%{created: 12, updated: 3, failed: 2, skipped: ["Row 5 skipped: missing ip"], skipped_count: 1})

      html =
        render_component(
          &ImportModal.import_csv_modal/1,
          base_assigns(import_result: result)
        )

      assert html =~ "Import finished"
      assert html =~ ">12<"
      assert html =~ ">3<"
      assert html =~ ">2<"
      assert html =~ ">1<"
    end

    test "pre-import affordances are absent when import_result is present" do
      result = finished_result()

      html =
        render_component(
          &ImportModal.import_csv_modal/1,
          base_assigns(
            import_result: result,
            csv_errors: ["Some earlier error that must not re-appear"],
            csv_warnings: ["Row 4 skipped: bad ip"]
          )
        )

      refute html =~ "Use Network Discovery"
      refute html =~ "Import Error"
      refute html =~ "Skipped Rows"
    end

    test "exactly one action is available in the result state: Done" do
      result = finished_result()

      html =
        render_component(
          &ImportModal.import_csv_modal/1,
          base_assigns(import_result: result)
        )

      assert html =~ "dismiss_import_result"
      refute html =~ ">Cancel<"
    end
  end

  describe "pre-import error alert" do
    test "csv_errors alert renders when import_result is nil and csv_errors is non-empty" do
      html =
        render_component(
          &ImportModal.import_csv_modal/1,
          base_assigns(csv_errors: ["No CSV data to import. Preview first."])
        )

      assert html =~ "Import Error"
      assert html =~ "No CSV data to import. Preview first."
    end
  end

  describe "camera template, chunked progress, and SRQL credential rule preview" do
    test "renders downloadable camera CSV template with camera columns" do
      html =
        render_component(
          &ImportModal.import_csv_modal/1,
          base_assigns(import_preset: :cameras)
        )

      assert html =~ "Bulk Import Cameras"
      assert html =~ "download-camera-csv-template"
      assert html =~ ~s(download="cameras-template.csv")
      assert html =~ "ip,hostname,name,mac,vendor_name,model,type,zone,partition,tags"
    end

    test "renders live chunked progress bar during background import" do
      progress = %{
        status: :running,
        total: 8_000,
        processed: 2_000,
        created: 1_900,
        updated: 95,
        failed: 5,
        chunk_index: 8,
        total_chunks: 32,
        percent: 25
      }

      html =
        render_component(
          &ImportModal.import_csv_modal/1,
          base_assigns(
            csv_preview: [a_preview_row()],
            importing: true,
            import_progress: progress
          )
        )

      assert html =~ "import-progress-panel"
      assert html =~ ~s(role="progressbar")
      assert html =~ "2000 / 8000 (25%)"
      assert html =~ "Chunk 8 / 32"
    end

    test "renders matched SRQL credential rules in preview and summary" do
      cred_preview = %{
        authorized: true,
        total_devices: 10,
        matched_device_count: 10,
        unmatched_device_count: 0,
        matched_rules: [
          %{
            id: "rule-1",
            name: "Site Alpha Axis",
            provider: "axis",
            purpose: "camera_inventory",
            target_query: "in:devices tags.vendor:axis tags.site:site-alpha",
            scope_type: "agent",
            scope_value: "edge-agent-1",
            priority: 10,
            matched_count: 10
          }
        ],
        suggested_target_query: "in:devices tags.vendor:axis tags.site:site-alpha",
        suggested_provider: "axis",
        new_rule_path: "/settings/networks/credentials/new?provider=axis&target_query=in%3Adevices"
      }

      html =
        render_component(
          &ImportModal.import_csv_modal/1,
          base_assigns(
            csv_preview: [a_preview_row()],
            import_credential_preview: cred_preview
          )
        )

      assert html =~ "import-credential-rule-preview"
      assert html =~ "1 matching rule(s)"
      assert html =~ "Site Alpha Axis"
      assert html =~ "10 matched"
    end

    test "renders 0-rule warning and 1-click pre-filled link when no credential rules match" do
      cred_preview = %{
        authorized: true,
        total_devices: 4,
        matched_device_count: 0,
        unmatched_device_count: 4,
        matched_rules: [],
        suggested_target_query: "in:devices tags.vendor:axis tags.site:site-beta",
        suggested_provider: "axis",
        new_rule_path:
          "/settings/networks/credentials/new?provider=axis&target_query=in%3Adevices+tags.vendor%3Aaxis+tags.site%3Asite-beta"
      }

      html =
        render_component(
          &ImportModal.import_csv_modal/1,
          base_assigns(
            import_result: finished_result(%{created: 4, updated: 0, reconcile_enqueued: true}),
            import_credential_preview: cred_preview
          )
        )

      assert html =~ "import-unmatched-credential-rules"
      assert html =~ "0 matching credential rules"
      assert html =~ "in:devices tags.vendor:axis tags.site:site-beta"
      assert html =~ "create-matching-credential-rule-link"
      assert html =~ "/settings/networks/credentials/new?provider=axis"
      assert html =~ "Credential rule reconcile enqueued"
    end
  end

  describe "consolidated Add Device header and modal mode switcher" do
    test "header omits Import CSV and Bulk Import Cameras and routes Add Device by RBAC" do
      both_doc = render_header(["devices.create", "devices.import"])
      assert both_doc |> LazyHTML.query("#open-camera-import-modal") |> Enum.empty?()
      refute LazyHTML.text(both_doc) =~ "Bulk Import Cameras"
      refute LazyHTML.text(both_doc) =~ "Import CSV"

      add_btn = LazyHTML.query(both_doc, "#open-add-device-modal")
      assert LazyHTML.attribute(add_btn, "phx-click") == ["open_add_device_modal"]

      import_only_doc = render_header(["devices.import"])
      import_btn = LazyHTML.query(import_only_doc, "#open-add-device-modal")
      assert LazyHTML.attribute(import_btn, "phx-click") == ["open_import_modal"]
    end

    test "unified mode switcher renders inside Add Device and Import CSV modals and hides during import" do
      add_doc =
        (&DeviceModal.add_device_modal/1)
        |> render_component(
          form: Phoenix.Component.to_form(%{}, as: :device),
          can_create_device: true,
          can_import_devices: true
        )
        |> LazyHTML.from_fragment()

      assert add_doc |> LazyHTML.query("#device-modal-mode-single") |> LazyHTML.attribute("aria-pressed") == ["true"]
      assert add_doc |> LazyHTML.query("#device-modal-mode-csv") |> LazyHTML.attribute("aria-pressed") == ["false"]
      assert add_doc |> LazyHTML.query("#device-modal-mode-cameras") |> LazyHTML.attribute("aria-pressed") == ["false"]

      cam_doc =
        (&ImportModal.import_csv_modal/1)
        |> render_component(base_assigns(import_preset: :cameras, can_create_device: false, can_import_devices: true))
        |> LazyHTML.from_fragment()

      assert cam_doc |> LazyHTML.query("#device-modal-mode-single") |> Enum.empty?()
      assert cam_doc |> LazyHTML.query("#device-modal-mode-cameras") |> LazyHTML.attribute("aria-pressed") == ["true"]

      importing_doc =
        (&ImportModal.import_csv_modal/1)
        |> render_component(base_assigns(csv_preview: [a_preview_row()], importing: true))
        |> LazyHTML.from_fragment()

      assert importing_doc |> LazyHTML.query("#device-modal-mode-tabs") |> Enum.empty?()

      result_doc =
        (&ImportModal.import_csv_modal/1)
        |> render_component(base_assigns(import_result: finished_result()))
        |> LazyHTML.from_fragment()

      assert result_doc |> LazyHTML.query("#device-modal-mode-tabs") |> Enum.empty?()
    end
  end

  defp render_header(permissions) do
    (&Header.render/1)
    |> render_component(
      page_title: "Devices",
      live_action: :index,
      current_scope: %Scope{user: %{id: "user-1"}, permissions: MapSet.new(permissions)},
      device_stats: %{},
      managed_device_limit_exceeded: false,
      managed_device_count: 0,
      managed_device_limit: nil
    )
    |> LazyHTML.from_fragment()
  end
end

defmodule ServiceRadarWebNGWeb.DeviceLive.ProcessListenersTabTest do
  # Pure function-component rendering — no database required.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents

  @moduletag :db_free

  test "renders flat local_processes.* metadata without a nested local_processes key" do
    device_row = %{
      "agent_device" => true,
      "agent_labels" => ["agent-synthetic-1"],
      "metadata" => %{
        "local_processes.schema" => "summary_v1",
        "local_processes.fingerprint" => "fp-flat-1",
        "local_processes.observed_at" => "2026-08-23T15:46:40Z",
        "local_processes.entry_count" => "2",
        "local_processes.entries" =>
          Jason.encode!([
            %{
              "comm" => "synthetic-http",
              "local_ip" => "192.0.2.10",
              "local_port" => 8080,
              "pid" => 101,
              "tgid" => 101,
              "uid" => 0,
              "gid" => 0
            },
            %{
              "comm" => "synthetic-dns",
              "local_ip" => "2001:db8::1",
              "local_port" => 53,
              "transport_protocol" => "udp",
              "pid" => 102,
              "tgid" => 200,
              "uid" => 53,
              "gid" => 53,
              "container_id" => "ctr-synthetic-abcdef",
              "redacted_cmdline" => ["synthetic-dns", "--listen=[2001:db8::1]:53"]
            }
          ])
      }
    }

    html =
      render_component(&VisibilityComponents.process_listeners_tab_content/1,
        device_row: device_row
      )

    assert html =~ "Process Listeners"
    assert html =~ "fp-flat-1"
    assert html =~ "2 sockets"
    assert html =~ "192.0.2.10:8080"
    assert html =~ "synthetic-http"
    assert html =~ "0/0"
    assert html =~ "[2001:db8::1]:53"
    assert html =~ "UDP"
    assert html =~ "synthetic-dns"
    assert html =~ "102"
    assert html =~ "200"
    assert html =~ "53/53"
    assert html =~ "ctr-syntheti"
    assert html =~ "--listen=[2001:db8::1]:53"
    refute html =~ "No local process listener snapshot has been reported"

    assert VisibilityComponents.process_listeners_tab_visible?(Map.put(device_row, "agent_device", false))
  end

  test "reads flat local_processes.entries even when local_processes decodes to a non-map scalar" do
    device_row = %{
      "agent_device" => true,
      "metadata" => %{
        "local_processes" => Jason.encode!("summary_v1"),
        "local_processes.entries" =>
          Jason.encode!([
            %{
              "comm" => "synthetic-ssh",
              "local_ip" => "0.0.0.0",
              "local_port" => 22,
              "transport_protocol" => "tcp",
              "pid" => 77,
              "tgid" => 77,
              "uid" => 0,
              "gid" => 0
            }
          ])
      }
    }

    html =
      render_component(&VisibilityComponents.process_listeners_tab_content/1,
        device_row: device_row
      )

    assert html =~ "1 sockets"
    assert html =~ "0.0.0.0:22"
    assert html =~ "synthetic-ssh"
  end

  test "renders summary-only empty state without phantom rows when entries are missing or malformed" do
    summary_only = %{
      "agent_device" => true,
      "metadata" => %{
        "local_processes.fingerprint" => "fp-summary-only",
        "local_processes.entry_count" => "3",
        "local_processes.entries" => "{not-json"
      }
    }

    summary_html =
      render_component(&VisibilityComponents.process_listeners_tab_content/1,
        device_row: summary_only
      )

    assert summary_html =~ "fp-summary-only"
    assert summary_html =~ "A process listener summary (3 sockets) was reported"
    refute summary_html =~ "—:—"

    no_snapshot = %{
      "agent_device" => true,
      "metadata" => %{}
    }

    empty_html =
      render_component(&VisibilityComponents.process_listeners_tab_content/1,
        device_row: no_snapshot
      )

    assert empty_html =~ "No local process listener snapshot has been reported for this agent host yet."
    refute empty_html =~ "—:—"
  end
end

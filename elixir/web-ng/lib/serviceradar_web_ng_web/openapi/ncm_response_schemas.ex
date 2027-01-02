defmodule ServiceRadarWebNGWeb.OpenAPI.NcmResponseSchemas do
  @moduledoc """
  Typed OpenAPI 3.0 response schemas for NCM revisions, captures, and profiles,
  merged into `ServiceRadarWebNGWeb.OpenAPI.NcmSpec.schemas/0`.
  """

  def schemas do
    %{
      "NcmRevision" => revision_schema(false),
      "NcmRevisionDetail" => revision_schema(true),
      "NcmRevisionListResponse" => data_list("NcmRevision"),
      "NcmRevisionDetailResponse" => data_object("NcmRevisionDetail"),
      "NcmCapture" => capture_schema(),
      "NcmCaptureListResponse" => data_list("NcmCapture"),
      "NcmProfile" => profile_schema(),
      "NcmProfileListResponse" => data_list("NcmProfile"),
      "NcmProfileResponse" => data_object("NcmProfile")
    }
  end

  defp revision_schema(include_body?) do
    base = %{
      "id" => %{"type" => "string", "format" => "uuid"},
      "device_uid" => %{"type" => "string"},
      "source" => %{"type" => "string"},
      "config_kind" => %{"type" => "string", "enum" => ["running", "startup", "scoped_gnmi"]},
      "vendor_syntax" => %{"type" => "string"},
      "config_format" => %{
        "type" => "string",
        "enum" => ["cli_text", "yang_json_ietf", "yang_json", "yang_xml"]
      },
      "transport_used" => %{
        "type" => "string",
        "nullable" => true,
        "enum" => ["ssh", "telnet", "gnmi", "external_ncm"]
      },
      "secrets_masked" => %{"type" => "boolean"},
      "external_revision_id" => %{"type" => "string", "nullable" => true},
      "yang_models" => %{"type" => "array", "items" => %{"$ref" => "#/components/schemas/AnyObject"}},
      "scope_paths" => %{"type" => "array", "items" => %{"$ref" => "#/components/schemas/AnyObject"}},
      "parser_version" => %{"type" => "string"},
      "content_hash" => %{"type" => "string"},
      "stanza_count" => %{"type" => "integer"},
      "retrieved_at" => %{"type" => "string", "format" => "date-time"},
      "last_verified_at" => %{"type" => "string", "format" => "date-time", "nullable" => true}
    }

    props = if include_body?, do: Map.put(base, "body", %{"type" => "string"}), else: base
    %{"type" => "object", "properties" => props}
  end

  defp capture_schema do
    %{
      "type" => "object",
      "properties" => %{
        "id" => %{"type" => "string", "format" => "uuid"},
        "device_uid" => %{"type" => "string"},
        "config_kind" => %{"type" => "string", "enum" => ["running", "startup", "scoped_gnmi"]},
        "source" => %{"type" => "string"},
        "transport_used" => %{
          "type" => "string",
          "nullable" => true,
          "enum" => ["ssh", "telnet", "gnmi", "external_ncm"]
        },
        "config_format" => %{
          "type" => "string",
          "enum" => ["cli_text", "yang_json_ietf", "yang_json", "yang_xml"]
        },
        "secrets_masked" => %{"type" => "boolean"},
        "external_revision_id" => %{"type" => "string", "nullable" => true},
        "revision_id" => %{"type" => "string", "format" => "uuid"},
        "previous_revision_id" => %{"type" => "string", "format" => "uuid", "nullable" => true},
        "captured_at" => %{"type" => "string", "format" => "date-time"},
        "changed" => %{"type" => "boolean"},
        "lines_added" => %{"type" => "integer"},
        "lines_removed" => %{"type" => "integer"},
        "return_id" => %{"type" => "string", "nullable" => true}
      }
    }
  end

  defp profile_schema do
    %{
      "type" => "object",
      "properties" => %{
        "id" => %{"type" => "string", "format" => "uuid"},
        "name" => %{"type" => "string"},
        "description" => %{"type" => "string", "nullable" => true},
        "enabled" => %{"type" => "boolean"},
        "target_query" => %{"type" => "string"},
        "vendor_syntax" => %{"type" => "string"},
        "config_kinds" => %{"type" => "array", "items" => %{"type" => "string"}},
        "schedule_cron" => %{"type" => "string"},
        "transport" => %{"type" => "string", "enum" => ["ssh", "telnet", "gnmi", "auto"]},
        "port" => %{"type" => "integer"},
        "gnmi_encoding" => %{"type" => "string"},
        "gnmi_origin" => %{"type" => "string"},
        "gnmi_paths" => %{"type" => "array", "items" => %{"type" => "string"}},
        "gnmi_tls_mode" => %{"type" => "string"},
        "gnmi_port" => %{"type" => "integer", "nullable" => true},
        "gnmi_server_name" => %{"type" => "string", "nullable" => true},
        "gnmi_write_enabled" => %{"type" => "boolean"},
        "supersede_external_ncm" => %{"type" => "boolean"},
        "timeout_seconds" => %{"type" => "integer"},
        "last_run_at" => %{"type" => "string", "format" => "date-time", "nullable" => true}
      }
    }
  end

  defp data_object(schema_name) do
    %{
      "type" => "object",
      "properties" => %{"data" => %{"$ref" => "#/components/schemas/#{schema_name}"}}
    }
  end

  defp data_list(schema_name) do
    %{
      "type" => "object",
      "properties" => %{
        "data" => %{"type" => "array", "items" => %{"$ref" => "#/components/schemas/#{schema_name}"}}
      }
    }
  end
end

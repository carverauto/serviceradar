defmodule ServiceRadarWebNGWeb.OpenAPI.NcmSpec do
  @moduledoc """
  OpenAPI 3.0 path and schema definitions for `/api/v1/ncm/...`, merged into
  `ServiceRadarWebNGWeb.OpenAPI.AdminSpec` (`/api/admin/openapi` and
  `/api/docs/v1/admin/openapi.json`).
  """

  alias ServiceRadarWebNGWeb.OpenAPI.NcmResponseSchemas

  def paths do
    %{
      "/api/v1/ncm/profiles" => %{
        "get" => op("List NCM backup profiles", "ncm.configs.view", response: "NcmProfileListResponse"),
        "post" =>
          op("Create NCM backup profile", "ncm.scripts.execute",
            body: "NcmProfileRequest",
            response: "NcmProfileResponse",
            status: "201"
          )
      },
      "/api/v1/ncm/profiles/{id}" => %{
        "patch" =>
          op("Update NCM backup profile", "ncm.scripts.execute",
            params: [id_param()],
            body: "NcmProfileRequest",
            response: "NcmProfileResponse"
          )
      },
      "/api/v1/ncm/revisions" => %{
        "get" =>
          op("List verbatim config revisions", "ncm.configs.view",
            response: "NcmRevisionListResponse",
            params: [
              query_param("device_uid", "Filter by canonical device UID"),
              query_param("config_format", "Filter by config format (cli_text, yang_json_ietf, yang_json, yang_xml)"),
              query_param("transport_used", "Filter by transport (ssh, telnet, gnmi, external_ncm, unknown)"),
              query_param("secrets_masked", "Filter by masked-secrets flag", "boolean"),
              query_param("external_revision_id", "Filter by external NCM revision identifier"),
              query_param("sort_by", "Sort field", "string",
                enum: ["retrieved_at", "transport_used", "secrets_masked", "external_revision_id"]
              ),
              query_param("sort_dir", "Sort direction", "string", enum: ["asc", "desc"]),
              query_param("limit", "Maximum rows to return (default 100, max 500)", "integer")
            ]
          )
      },
      "/api/v1/ncm/revisions/{id}" => %{
        "get" =>
          op("Get verbatim config revision with body", "ncm.configs.view",
            params: [id_param()],
            response: "NcmRevisionDetailResponse"
          )
      },
      "/api/v1/ncm/captures" => %{
        "get" =>
          op("List chronological config captures", "ncm.configs.view",
            response: "NcmCaptureListResponse",
            params: [
              query_param("device_uid", "Filter by canonical device UID"),
              query_param("config_format", "Filter by config format (cli_text, yang_json_ietf, yang_json, yang_xml)"),
              query_param("transport_used", "Filter by transport (ssh, telnet, gnmi, external_ncm, unknown)"),
              query_param("secrets_masked", "Filter by masked-secrets flag", "boolean"),
              query_param("external_revision_id", "Filter by external NCM revision identifier"),
              query_param("changed", "Set true to return only changed captures", "boolean"),
              query_param("limit", "Maximum rows to return (default 100, max 500)", "integer")
            ]
          )
      },
      "/api/v1/ncm/stanzas" => %{
        "get" =>
          op("List decomposed stanzas for a revision", "ncm.configs.view",
            params: [
              query_param("revision_id", "Config revision UUID", "string", required: true, format: "uuid")
            ]
          )
      },
      "/api/v1/ncm/diff" => %{
        "get" =>
          op("Compute line-anchored config or stanza diff", "ncm.configs.view",
            params: [
              query_param("from", "Source revision UUID", "string", required: true, format: "uuid"),
              query_param("to", "Target revision UUID", "string", required: true, format: "uuid"),
              query_param("context", "Context lines around changes (default 3)", "integer"),
              query_param("stanza_kind", "Optional stanza kind filter"),
              query_param("parent_stanza_key", "Optional parent stanza key filter"),
              query_param("stanza_key", "Optional stanza key filter")
            ]
          )
      },
      "/api/v1/ncm/search" => %{
        "get" =>
          op("Search scrubbed config indexes via BM25/tsvector", "ncm.configs.view",
            params: [
              query_param("q", "Search query string"),
              query_param("target", "Search target (stanzas or revisions)"),
              query_param("stanza_kind", "Optional stanza kind filter"),
              query_param("device_uid", "Optional canonical device UID filter"),
              query_param("limit", "Maximum hits to return (default 50, max 500)", "integer")
            ]
          ),
        "post" => op("Search scrubbed config indexes via BM25/tsvector", "ncm.configs.view", body: "NcmSearchRequest")
      },
      "/api/v1/ncm/capture" => %{
        "post" =>
          op("Trigger on-demand SSH config capture", "ncm.diagnostics.run", body: "NcmCaptureRequest", status: "202")
      },
      "/api/v1/ncm/scripts" => %{
        "get" => op("List parameterized NCM command scripts", "ncm.configs.view"),
        "post" =>
          op(
            "Create parameterized NCM command script",
            "ncm.scripts.execute (plus ncm.configs.restore when rollback_on_failure is true)",
            body: "NcmScriptRequest",
            status: "201"
          )
      },
      "/api/v1/ncm/diagnostics" => %{
        "get" => op("List read-only NCM diagnostics", "ncm.configs.view"),
        "post" =>
          op("Create read-only NCM diagnostic", "ncm.diagnostics.run", body: "NcmDiagnosticRequest", status: "201")
      },
      "/api/v1/ncm/executions" => %{
        "get" => op("List durable NCM executions", "ncm.configs.view"),
        "post" =>
          op(
            "Launch durable NCM backup, diagnostic, or script execution",
            "ncm.diagnostics.run / ncm.scripts.execute (plus ncm.configs.restore when rollback_on_failure is true)",
            body: "NcmExecutionRequest",
            status: "202"
          )
      },
      "/api/v1/ncm/executions/{id}" => %{
        "get" => op("Get durable NCM execution and per-target checkpoints", "ncm.configs.view", params: [id_param()])
      },
      "/api/v1/ncm/executions/{id}/approve" => %{
        "post" => op("Approve execution awaiting approval", "ncm.configs.restore", params: [id_param()])
      },
      "/api/v1/ncm/executions/{id}/pause" => %{
        "post" =>
          op(
            "Pause running NCM execution",
            "ncm.diagnostics.run / ncm.scripts.execute / ncm.configs.restore (matching execution kind; scripts with rollback_on_failure also require ncm.configs.restore)",
            params: [id_param()]
          )
      },
      "/api/v1/ncm/executions/{id}/resume" => %{
        "post" =>
          op(
            "Resume paused NCM execution",
            "ncm.diagnostics.run / ncm.scripts.execute / ncm.configs.restore (matching execution kind; scripts with rollback_on_failure also require ncm.configs.restore)",
            params: [id_param()]
          )
      },
      "/api/v1/ncm/executions/{id}/cancel" => %{
        "post" =>
          op(
            "Cancel NCM execution",
            "ncm.diagnostics.run / ncm.scripts.execute / ncm.configs.restore (matching execution kind; scripts with rollback_on_failure also require ncm.configs.restore)",
            params: [id_param()]
          )
      },
      "/api/v1/ncm/restore" => %{
        "post" =>
          op("Launch literal verbatim revision restore", "ncm.configs.restore",
            body: "NcmRestoreRequest",
            status: "202",
            error_responses: %{
              "422" => %{
                "description" => "Validation error, including cannot_restore_masked_revision"
              }
            }
          )
      },
      "/api/v1/ncm/compliance/packs" => %{
        "get" => op("List compliance policy packs", "ncm.configs.view"),
        "post" =>
          op("Create compliance policy pack", "ncm.configs.restore", body: "NcmCompliancePackRequest", status: "201")
      },
      "/api/v1/ncm/compliance/results" => %{
        "get" =>
          op("List compliance evaluation verdicts", "ncm.configs.view",
            params: [query_param("device_uid", "Optional canonical device UID filter")]
          )
      },
      "/api/v1/ncm/devices/{device_uid}/effective-credential" => %{
        "get" =>
          op("Inspect effective NCM credential rule and fallback chain (redacted)", "ncm.configs.view",
            params: [
              device_uid_param(),
              query_param("operation", "Operation context (backup, diagnostic, script, rollback)"),
              query_param("port", "Target SSH port (default 22)", "integer")
            ]
          )
      },
      "/api/v1/ncm/devices/{device_uid}/test-access" => %{
        "post" =>
          op("Queue read-only NCM access test for a device", "ncm.diagnostics.run",
            params: [device_uid_param()],
            body: "NcmTestAccessRequest",
            status: "202"
          )
      },
      "/api/v1/ncm/devices/{device_uid}/credential-override" => %{
        "post" =>
          op("Create a device-specific NCM credential override", "settings.credentials.manage",
            params: [device_uid_param()],
            body: "NcmCredentialOverrideRequest",
            status: "201"
          )
      }
    }
  end

  def schemas do
    Map.merge(NcmResponseSchemas.schemas(), %{
      "NcmProfileRequest" => %{
        "type" => "object",
        "properties" => %{
          "name" => %{"type" => "string"},
          "target_query" => %{"type" => "string"},
          "vendor_syntax" => %{"type" => "string"},
          "config_kinds" => %{"type" => "array", "items" => %{"type" => "string"}},
          "schedule_cron" => %{"type" => "string"},
          "transport" => %{"type" => "string", "enum" => ["ssh", "telnet", "gnmi", "auto"]},
          "port" => %{"type" => "integer"},
          "supersede_external_ncm" => %{
            "type" => "boolean",
            "description" =>
              "When true (default), native captures supersede incoming external Wasm NCM imports for matching devices"
          },
          "credential_rule_id" => %{"type" => "string", "format" => "uuid"}
        }
      },
      "NcmSearchRequest" => %{
        "type" => "object",
        "properties" => %{
          "q" => %{"type" => "string"},
          "target" => %{"type" => "string", "enum" => ["stanzas", "revisions"]},
          "stanza_kind" => %{"type" => "string"},
          "device_uid" => %{"type" => "string"},
          "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 500}
        }
      },
      "NcmCaptureRequest" => %{
        "type" => "object",
        "required" => ["device_uid"],
        "properties" => %{
          "device_uid" => %{"type" => "string"},
          "config_kind" => %{"type" => "string", "enum" => ["running", "startup"]}
        }
      },
      "NcmScriptRequest" => %{
        "type" => "object",
        "required" => ["name", "cli_template"],
        "properties" => %{
          "name" => %{"type" => "string"},
          "cli_template" => %{"type" => "string"},
          "variables" => %{"type" => "array", "items" => %{"$ref" => "#/components/schemas/AnyObject"}},
          "vendor_syntaxes" => %{"type" => "array", "items" => %{"type" => "string"}}
        }
      },
      "NcmDiagnosticRequest" => %{
        "type" => "object",
        "required" => ["name", "cli_template"],
        "properties" => %{
          "name" => %{"type" => "string"},
          "cli_template" => %{"type" => "string"},
          "variables" => %{"type" => "array", "items" => %{"$ref" => "#/components/schemas/AnyObject"}},
          "vendor_syntaxes" => %{"type" => "array", "items" => %{"type" => "string"}}
        }
      },
      "NcmExecutionRequest" => %{
        "type" => "object",
        "required" => ["kind"],
        "oneOf" => [
          %{"required" => ["target_query"]},
          %{"required" => ["devices"]}
        ],
        "properties" => %{
          "kind" => %{"type" => "string", "enum" => ["script", "diagnostic", "backup"]},
          "script_id" => %{"type" => "string", "format" => "uuid"},
          "diagnostic_id" => %{"type" => "string", "format" => "uuid"},
          "target_query" => %{"type" => "string"},
          "vendor_syntax" => %{"type" => "string"},
          "config_kind" => %{
            "type" => "string",
            "enum" => ["running", "startup"],
            "description" => "Accepted only for backup executions"
          },
          "devices" => %{"type" => "array", "items" => %{"$ref" => "#/components/schemas/AnyObject"}},
          "variables" => %{"$ref" => "#/components/schemas/AnyObject"},
          "canary_count" => %{"type" => "integer"},
          "max_concurrency" => %{"type" => "integer"},
          "approval_required" => %{
            "type" => "boolean",
            "description" => "Accepted for script and backup executions only"
          },
          "rollback_on_failure" => %{
            "type" => "boolean",
            "description" => "Accepted for script executions only; requires ncm.configs.restore when true"
          }
        }
      },
      "NcmRestoreRequest" => %{
        "type" => "object",
        "required" => ["revision_id", "device_uid"],
        "properties" => %{
          "revision_id" => %{"type" => "string", "format" => "uuid"},
          "device_uid" => %{"type" => "string"}
        }
      },
      "NcmCompliancePackRequest" => %{
        "type" => "object",
        "required" => ["name", "rules"],
        "properties" => %{
          "name" => %{"type" => "string"},
          "description" => %{"type" => "string"},
          "vendor_syntaxes" => %{"type" => "array", "items" => %{"type" => "string"}},
          "rules" => %{"type" => "array", "items" => %{"$ref" => "#/components/schemas/AnyObject"}}
        }
      },
      "NcmTestAccessRequest" => %{
        "type" => "object",
        "properties" => %{
          "port" => %{"type" => "integer", "minimum" => 1, "maximum" => 65_535}
        }
      },
      "NcmCredentialOverrideRequest" => %{
        "type" => "object",
        "properties" => %{
          "name" => %{"type" => "string"},
          "purpose" => %{"type" => "string", "enum" => ["ncm_backup", "ncm_config"]},
          "auth_method" => %{"type" => "string", "enum" => ["username_password", "ssh_private_key"]},
          "username" => %{"type" => "string"},
          "password" => %{"type" => "string", "format" => "password"},
          "private_key" => %{"type" => "string", "format" => "password"},
          "enable_password" => %{"type" => "string", "format" => "password"},
          "port" => %{"type" => "integer", "minimum" => 1, "maximum" => 65_535},
          "priority" => %{"type" => "integer", "minimum" => 0, "maximum" => 10_000},
          "ssh_host_key_policy" => %{
            "type" => "string",
            "enum" => ["known_hosts", "trust_on_first_use", "skip_verify"]
          }
        }
      }
    })
  end

  defp device_uid_param do
    %{
      "name" => "device_uid",
      "in" => "path",
      "required" => true,
      "schema" => %{"type" => "string"}
    }
  end

  defp id_param do
    %{"$ref" => "#/components/parameters/IdPathParam"}
  end

  defp query_param(name, description, type \\ "string", opts \\ []) do
    schema = %{"type" => type}

    schema =
      case Keyword.get(opts, :format) do
        nil -> schema
        fmt -> Map.put(schema, "format", fmt)
      end

    schema =
      case Keyword.get(opts, :enum) do
        nil -> schema
        values -> Map.put(schema, "enum", values)
      end

    %{
      "name" => name,
      "in" => "query",
      "required" => Keyword.get(opts, :required, false),
      "description" => description,
      "schema" => schema
    }
  end

  defp op(summary, permission, opts \\ []) do
    status = Keyword.get(opts, :status, "200")
    params = Keyword.get(opts, :params, [])
    body = Keyword.get(opts, :body)
    response_schema = Keyword.get(opts, :response, "AnyObject")
    extra_responses = Keyword.get(opts, :error_responses, %{})

    responses =
      Map.merge(
        %{
          status => %{
            "description" => "Success",
            "content" => %{"application/json" => %{"schema" => %{"$ref" => "#/components/schemas/#{response_schema}"}}}
          },
          "403" => %{"description" => "Forbidden"}
        },
        extra_responses
      )

    base = %{
      "summary" => summary,
      "description" => "Requires #{permission}.",
      "tags" => ["NCM"],
      "responses" => responses
    }

    base = if params == [], do: base, else: Map.put(base, "parameters", params)

    if body do
      Map.put(base, "requestBody", %{
        "required" => true,
        "content" => %{"application/json" => %{"schema" => %{"$ref" => "#/components/schemas/#{body}"}}}
      })
    else
      base
    end
  end
end

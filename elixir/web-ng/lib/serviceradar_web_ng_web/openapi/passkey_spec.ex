defmodule ServiceRadarWebNGWeb.OpenAPI.PasskeySpec do
  @moduledoc false

  @owner "Requires the signed-in owner. OAuth tokens and API keys are excluded."
  @admin "Requires an interactive user with settings.auth.manage."
  @browser "Requires the same browser session and CSRF protection. Sign-in rate limits apply."

  def paths do
    %{
      "/api/v1/user/passkeys" => %{
        "get" => operation("List my passkeys", @owner, "PasskeyList", read: true)
      },
      "/api/v1/user/passkeys/{id}" => %{
        "patch" => operation("Rename my passkey", @owner, "PasskeyResult", body: "PasskeyName", id: true),
        "delete" => operation("Remove my passkey", @owner, nil, id: true)
      },
      "/api/v1/user/passkeys/registration/options" => %{
        "post" =>
          operation("Start passkey enrollment", @owner <> " Confirm the current local password.", "PasskeyOptions",
            body: "PasskeyEnrollment"
          )
      },
      "/api/v1/user/passkeys/registration/finish" => %{
        "post" =>
          operation(
            "Complete passkey enrollment",
            @owner <> " Use the browser session that started enrollment.",
            "PasskeyResult",
            body: "PasskeyResponse",
            status: "201"
          )
      },
      "/api/v1/auth/passkey-policy" => %{
        "get" => operation("Read passkey policy", @admin, "PasskeyPolicy", read: true),
        "put" => operation("Set passkey policy", @admin, "PasskeyPolicy", body: "PasskeyToggle")
      },
      "/api/v1/users/{id}/passkeys" => %{
        "delete" => operation("Remove all passkeys for an account", @admin, nil, id: true)
      },
      "/auth/passkeys/options" => %{
        "post" => operation("Start discoverable passkey sign-in", @browser, "PasskeyOptions")
      },
      "/auth/passkeys/finish" => %{
        "post" => operation("Complete browser passkey sign-in", @browser, "PasskeyLogin", body: "PasskeyResponse")
      }
    }
  end

  def schemas do
    label = %{"type" => "string", "minLength" => 1, "maxLength" => 80}
    enabled = %{"type" => "boolean"}
    origin = %{"type" => "string", "format" => "uri", "nullable" => true}
    timestamp = %{"type" => "string", "format" => "date-time"}

    %{
      "Passkey" =>
        object(%{
          "id" => %{"type" => "string", "format" => "uuid"},
          "label" => label,
          "inserted_at" => timestamp,
          "last_used_at" => Map.put(timestamp, "nullable", true)
        }),
      "PasskeyList" =>
        object(%{
          "passkeys" => %{"type" => "array", "items" => ref("Passkey")},
          "eligible" => %{"type" => "boolean"},
          "origin" => origin
        }),
      "PasskeyResult" => object(%{"passkey" => ref("Passkey")}),
      "PasskeyName" => object(%{"label" => label}),
      "PasskeyPolicy" => object(%{"enabled" => enabled, "origin" => origin}),
      "PasskeyToggle" => object(%{"enabled" => enabled}),
      "PasskeyEnrollment" =>
        object(%{
          "password" => %{"type" => "string", "format" => "password", "writeOnly" => true},
          "label" => label
        }),
      "PasskeyOptions" =>
        object(%{
          "publicKey" => %{"type" => "object", "description" => "WebAuthn creation or request options in JSON form."}
        }),
      "PasskeyResponse" =>
        object(%{
          "credential" => %{
            "type" => "object",
            "writeOnly" => true,
            "description" => "The browser PublicKeyCredential.toJSON() result."
          }
        }),
      "PasskeyLogin" => object(%{"redirect_to" => %{"type" => "string"}})
    }
  end

  defp operation(summary, description, result, opts \\ []) do
    {code, success} =
      if result do
        {Keyword.get(opts, :status, "200"), %{"description" => "Success", "content" => json(result)}}
      else
        {"204", %{"description" => "Removed"}}
      end

    %{
      "tags" => ["Passkeys"],
      "summary" => summary,
      "description" => description,
      "security" => security(opts),
      "responses" => %{
        code => success,
        "400" => %{"description" => "Invalid request"},
        "401" => %{"description" => "Authentication required or failed"},
        "403" => %{"description" => "Forbidden"},
        "404" => %{"description" => "Passkey or account not found"},
        "410" => %{"description" => "Passkey challenge expired, missing or already used"},
        "422" => %{"description" => "Invalid input"},
        "429" => %{"description" => "Too many attempts"},
        "503" => %{"description" => "Authentication unavailable"}
      }
    }
    |> maybe_body(opts[:body])
    |> maybe_id(opts[:id])
  end

  defp security(opts) do
    if opts[:read], do: [%{"sessionAuth" => []}], else: [%{"sessionAuth" => [], "csrfToken" => []}]
  end

  defp maybe_body(op, nil), do: op
  defp maybe_body(op, name), do: Map.put(op, "requestBody", %{"required" => true, "content" => json(name)})
  defp maybe_id(op, nil), do: op
  defp maybe_id(op, true), do: Map.put(op, "parameters", [%{"$ref" => "#/components/parameters/IdPathParam"}])
  defp object(fields), do: %{"type" => "object", "properties" => fields, "required" => Enum.sort(Map.keys(fields))}
  defp json(name), do: %{"application/json" => %{"schema" => ref(name)}}
  defp ref(name), do: %{"$ref" => "#/components/schemas/#{name}"}
end

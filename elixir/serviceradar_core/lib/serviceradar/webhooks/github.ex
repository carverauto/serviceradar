defmodule ServiceRadar.Webhooks.GitHub do
  @moduledoc "Verification and allowlisted GitHub event projection shared by webhook receivers."

  alias ServiceRadar.EventWriter.StableId

  @events ~w(deployment_status workflow_run push release pull_request)
  def events, do: @events

  def valid_signature?(body, "sha256=" <> hex, secret)
      when byte_size(hex) == 64 and is_binary(secret) and secret != "" do
    case Base.decode16(hex, case: :lower) do
      {:ok, bytes} -> :crypto.hash_equals(:crypto.mac(:hmac, :sha256, secret, body), bytes)
      :error -> false
    end
  end

  def valid_signature?(_, _, _), do: false

  def normalize(endpoint, delivery, kind, payload, received_at) when is_map(payload) do
    with :ok <- allowed(endpoint, payload, kind) do
      cond do
        kind == "ping" -> ping(payload["hook_id"])
        kind not in endpoint.subscriptions -> :filtered
        true -> project(endpoint.id, delivery, kind, payload, received_at)
      end
    end
  end

  def normalize(_, _, _, _, _), do: :invalid

  defp ping(id) when is_integer(id) and id > 0, do: :ping
  defp ping(_), do: :invalid

  defp allowed(endpoint, %{"repository" => %{"id" => id} = repository}, _)
       when is_integer(id) and id > 0 do
    repo = String.downcase(to_string_or_empty(repository["full_name"]))

    case String.split(repo, "/") do
      [org, name] when org != "" and name != "" ->
        if permitted?(endpoint.organizations, org) and permitted?(endpoint.repositories, repo),
          do: :ok,
          else: :forbidden

      _ ->
        :invalid
    end
  end

  defp allowed(%{repositories: []} = endpoint, %{"organization" => %{"login" => org}}, "ping")
       when is_binary(org) and org != "" do
    if permitted?(endpoint.organizations, String.downcase(org)), do: :ok, else: :forbidden
  end

  defp allowed(_, _, _), do: :forbidden

  defp permitted?(values, name), do: values == [] or name in values

  defp to_string_or_empty(value) when is_binary(value), do: value
  defp to_string_or_empty(_), do: ""

  def event_id(id, delivery),
    do: ["github:", id, ":", delivery] |> StableId.uuid() |> Ecto.UUID.load!()

  defp project(id, delivery, kind, payload, received_at) do
    with {state, source_time, fields} <- details(kind, payload),
         true <- Enum.all?(fields, fn {_, value} -> is_binary(value) and value != "" end) do
      repo = payload["repository"]
      occurred = timestamp(source_time)
      outcome = outcome(kind, state)
      ordered = occurred != nil or outcome == "neutral"

      attrs =
        Map.merge(fields, %{
          "provider" => "github",
          "event_type" => kind,
          "endpoint_id" => id,
          "delivery_id" => delivery,
          "repository" => repo["full_name"],
          "repository_id" => to_string(repo["id"]),
          "outcome" => outcome,
          "current" => to_string(ordered),
          "source_time" => if(occurred, do: "provider", else: "received"),
          "action" => if(is_binary(payload["action"]), do: payload["action"], else: kind)
        })

      event_id = event_id(id, delivery)

      {:ok,
       %{
         id: event_id,
         time: occurred || received_at,
         class_uid: 1008,
         category_uid: 1,
         type_uid: 100_801,
         activity_id: 1,
         severity_id: if(outcome == "failure", do: 4, else: 1),
         metadata: %{"event_type" => kind},
         log_provider: "github",
         log_name: "github." <> kind,
         message: "GitHub #{repo["full_name"]} #{kind} #{state}",
         unmapped: %{"log_attributes" => attrs},
         raw_data: nil
       }}
    else
      _ -> :invalid
    end
  end

  defp details("deployment_status", %{
         "deployment_status" => %{"state" => state} = status,
         "deployment" => %{"environment" => env, "sha" => sha}
       })
       when is_binary(state) and state != "" do
    {state, status["created_at"], %{"environment" => env, "revision" => sha}}
  end

  defp details("workflow_run", %{
         "action" => action,
         "workflow_run" =>
           %{"workflow_id" => id, "head_branch" => branch, "head_sha" => sha} = run
       })
       when is_integer(id) and id > 0 and is_binary(action) and action != "" do
    result =
      if action == "completed" and is_binary(run["conclusion"]),
        do: run["conclusion"],
        else: "pending"

    {result, run["updated_at"],
     %{"workflow_id" => to_string(id), "head_branch" => branch, "revision" => sha}}
  end

  defp details("push", %{"ref" => ref, "after" => sha}),
    do: {"push", nil, %{"ref" => ref, "revision" => sha}}

  defp details("release", %{"release" => %{"tag_name" => tag} = release}),
    do: {"release", release["updated_at"], %{"ref" => tag}}

  defp details("pull_request", %{"pull_request" => %{"head" => %{"sha" => sha}} = pr}),
    do: {"pull_request", pr["updated_at"], %{"revision" => sha}}

  defp details(_, _), do: :invalid

  defp outcome(kind, "success") when kind in ~w(deployment_status workflow_run), do: "success"
  defp outcome("deployment_status", state) when state in ~w(error failure), do: "failure"
  defp outcome("workflow_run", state) when state in ~w(failure timed_out), do: "failure"
  defp outcome(_, _), do: "neutral"

  defp timestamp(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp timestamp(_), do: nil
end

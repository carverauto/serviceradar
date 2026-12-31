defmodule ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Policies do
  @moduledoc false
  import Phoenix.Component
  import Phoenix.LiveView

  alias ServiceRadar.Notifications.NotificationEscalationPolicy
  alias ServiceRadar.Notifications.NotificationEscalationStep
  alias ServiceRadar.Notifications.NotificationEscalationStepChannel
  alias ServiceRadar.Repo
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.EdgeRouteSafety
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Form
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Loading
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.LadderLock

  def blank_policy_form do
    %{
      mode: :new,
      id: nil,
      record: nil,
      params: %{
        "name" => "",
        "repeat_count" => "0",
        "repeat_interval_seconds" => "300",
        "resolve_notifies" => "true"
      },
      steps: [blank_step(0)],
      warning: nil,
      error: nil
    }
  end

  def blank_step(index) do
    %{
      "delay_seconds" => to_string(index * 300),
      "condition" => if(index == 0, do: "always", else: "if_unacknowledged"),
      "channel_ids" => []
    }
  end

  def policy_form(policy) do
    %{
      mode: :edit,
      id: to_string(policy.id),
      record: policy,
      params: %{
        "name" => policy.name || "",
        "repeat_count" => to_string(policy.repeat_count),
        "repeat_interval_seconds" => to_string(policy.repeat_interval_seconds),
        "resolve_notifies" => to_string(policy.resolve_notifies)
      },
      steps: policy_form_steps(policy),
      warning: nil,
      error: nil
    }
  end

  defp policy_form_steps(%{steps: steps}) when is_list(steps) do
    steps
    |> Enum.sort_by(& &1.step_number)
    |> Enum.map(fn step ->
      %{
        "delay_seconds" => to_string(step.delay_seconds),
        "condition" => to_string(step.condition),
        "channel_ids" =>
          step
          |> Map.get(:step_channels, [])
          |> List.wrap()
          |> Enum.map(&to_string(&1.channel_id))
      }
    end)
  end

  defp policy_form_steps(_policy), do: []

  def merge_policy_form(nil, params), do: merge_policy_form(blank_policy_form(), params)

  def merge_policy_form(form, params) do
    form
    |> Map.put(:params, Map.merge(form.params, Map.delete(params, "steps")))
    |> Map.put(:steps, indexed_steps(params["steps"], form.steps))
    |> Map.put(:error, nil)
  end

  defp indexed_steps(nil, current), do: current

  defp indexed_steps(steps, _current) when is_map(steps) do
    steps
    |> Enum.sort_by(fn {index, _step} -> Form.integer_or_nil(index) || 0 end)
    |> Enum.map(fn {_index, step} -> normalize_step(step) end)
  end

  defp indexed_steps(steps, _current) when is_list(steps), do: Enum.map(steps, &normalize_step/1)
  defp indexed_steps(_steps, current), do: current

  defp normalize_step(%{} = step) do
    %{
      "delay_seconds" => to_string(Map.get(step, "delay_seconds", "0")),
      "condition" => condition(Map.get(step, "condition")),
      "channel_ids" => step |> Map.get("channel_ids", []) |> List.wrap() |> Enum.map(&to_string/1)
    }
  end

  defp normalize_step(_step), do: blank_step(0)

  # The condition vocabulary is closed; anything else falls back rather than
  # being cast into an atom.
  defp condition("always"), do: "always"
  defp condition("if_unacknowledged"), do: "if_unacknowledged"
  defp condition(_other), do: "always"

  def update_steps(socket, fun) do
    case socket.assigns.policy_form do
      nil ->
        socket

      form ->
        form = Map.update!(form, :steps, fun)
        assign(socket, :policy_form, with_policy_warning(form, socket.assigns.channel_index))
    end
  end

  def move(steps, nil, _direction), do: steps

  def move(steps, index, direction) do
    target = if direction == "up", do: index - 1, else: index + 1

    if target < 0 or target >= length(steps) or index < 0 or index >= length(steps) do
      steps
    else
      a = Enum.at(steps, index)
      b = Enum.at(steps, target)

      steps
      |> List.replace_at(index, b)
      |> List.replace_at(target, a)
    end
  end

  def with_policy_warning(form, index) do
    sets = Enum.map(form.steps, &(&1["channel_ids"] || []))
    Map.put(form, :warning, EdgeRouteSafety.evaluate(sets, index))
  end

  def empty_step_number(steps) do
    steps
    |> Enum.find_index(&((&1["channel_ids"] || []) == []))
    |> case do
      nil -> 1
      index -> index + 1
    end
  end

  # Steps are rewritten wholesale and renumbered contiguously from 1, which is
  # what makes add / remove / reorder produce a policy whose step numbers still
  # mean what the timeline showed.
  def save_policy_and_steps(socket, form) do
    scope = socket.assigns.current_scope

    attrs = %{
      name: Form.blank_to_nil(form.params["name"]),
      repeat_count: Form.integer_or_default(form.params["repeat_count"], 0),
      repeat_interval_seconds: Form.integer_or_default(form.params["repeat_interval_seconds"], 300),
      resolve_notifies: Form.truthy?(form.params["resolve_notifies"])
    }

    fn ->
      with {:ok, policy} <- save_policy(scope, form, attrs),
           :ok <- replace_steps(scope, policy, form.steps) do
        policy
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end
    |> Repo.transaction()
    |> case do
      {:ok, _policy} ->
        {:noreply,
         socket
         |> put_flash(:info, "Escalation policy saved")
         |> assign(:policy_form, nil)
         |> Loading.do_load_tab("routes")}

      {:error, reason} ->
        {:noreply, assign(socket, :policy_form, Map.put(form, :error, Form.error_message(reason)))}
    end
  end

  defp save_policy(scope, %{mode: :new}, attrs) do
    NotificationEscalationPolicy
    |> Ash.Changeset.for_create(:create, attrs, scope: scope)
    |> Ash.create()
  end

  defp save_policy(scope, %{record: record}, attrs) when not is_nil(record) do
    record
    |> Ash.Changeset.for_update(:update, attrs, scope: scope)
    |> Ash.update()
  end

  defp save_policy(_scope, _form, _attrs), do: {:error, :no_policy}

  defp replace_steps(scope, policy, steps) do
    scope
    |> LadderLock.run(policy.id, fn current ->
      with :ok <- LadderLock.ensure_monotonic_delays(Enum.map(steps, &Form.integer_or_default(&1["delay_seconds"], 0))),
           :ok <- destroy_steps(scope, current),
           :ok <- create_steps(scope, policy, steps) do
        {:ok, :ok}
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, _tag, message} -> {:error, message}
      {:error, reason} -> {:error, reason}
    end
  end

  defp create_steps(scope, policy, steps) do
    steps
    |> Enum.with_index(1)
    |> Enum.reduce_while(:ok, fn {step, number}, :ok ->
      case create_step(scope, policy, step, number) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp destroy_steps(scope, steps) do
    Enum.reduce_while(steps, :ok, fn step, :ok ->
      case Ash.destroy(step, scope: scope) do
        :ok -> {:cont, :ok}
        {:ok, _destroyed} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp create_step(scope, policy, step, number) do
    attrs = %{
      policy_id: policy.id,
      step_number: number,
      delay_seconds: Form.integer_or_default(step["delay_seconds"], 0),
      condition: condition(step["condition"])
    }

    with {:ok, created} <-
           NotificationEscalationStep
           |> Ash.Changeset.for_create(:create, attrs, scope: scope)
           |> Ash.create() do
      attach_channels(scope, created, step["channel_ids"] || [])
    end
  end

  defp attach_channels(scope, step, channel_ids) do
    Enum.reduce_while(channel_ids, :ok, fn channel_id, :ok ->
      NotificationEscalationStepChannel
      |> Ash.Changeset.for_create(:attach, %{step_id: step.id, channel_id: channel_id}, scope: scope)
      |> Ash.create()
      |> case do
        {:ok, _link} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end
end

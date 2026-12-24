defmodule ServiceRadarWebNGWeb.AuthoredDashboardLive.CameraPinPicker do
  @moduledoc """
  Picks and orders a camera grid's pinned cameras inside the panel editor form.

  The component owns the list while the editor is open and submits it through a
  hidden input as comma-separated camera ids. Cameras are found by name with
  SRQL, so an editor is offered only the cameras they may view. A pin they may
  not view stays in the list by its id.
  """
  use ServiceRadarWebNGWeb, :live_component

  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.CameraGridParams
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.DashboardVariables
  alias ServiceRadarWebNGWeb.CameraSensorComponents

  @result_limit 10

  @impl true
  def update(assigns, socket) do
    opened? = not is_map_key(socket.assigns, :ids)
    socket = assign(socket, Map.take(assigns, [:id, :name, :scope]))

    if opened? do
      ids = CameraGridParams.pins(assigns.value)
      {:ok, assign(socket, ids: ids, cameras: pinned(assigns.scope, ids), results: [], error: nil)}
    else
      {:ok, socket}
    end
  end

  @impl true
  def handle_event("search", %{"camera_pin_search" => text}, socket) do
    case search(socket.assigns.scope, String.trim(text)) do
      {:ok, cameras} -> {:noreply, assign(socket, results: cameras, error: nil)}
      {:error, _reason} -> {:noreply, assign(socket, results: [], error: "Cameras could not be searched")}
    end
  end

  def handle_event("pin", %{"id" => id}, socket) do
    %{ids: ids, cameras: cameras, results: results} = socket.assigns

    case Enum.find(results, &(&1.id == id)) do
      %{} = camera -> {:noreply, assign(socket, ids: Enum.uniq(ids ++ [id]), cameras: Map.put(cameras, id, camera))}
      nil -> {:noreply, socket}
    end
  end

  def handle_event("unpin", %{"id" => id}, socket), do: {:noreply, update(socket, :ids, &List.delete(&1, id))}

  def handle_event("move_up", %{"id" => id}, socket) do
    {:noreply,
     update(socket, :ids, fn ids ->
       at = Enum.find_index(ids, &(&1 == id))
       if at in [nil, 0], do: ids, else: ids |> List.delete_at(at) |> List.insert_at(at - 1, id)
     end)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} class="grid gap-2">
      <span class="text-sm font-medium text-sr-ink">Pinned cameras</span>
      <input type="hidden" name={@name} value={Enum.join(@ids, ",")} />
      <ol :if={@ids != []} class="grid gap-1 text-sm">
        <li
          :for={{id, index} <- Enum.with_index(@ids)}
          id={"#{@id}-pin-#{id}"}
          class="flex items-center justify-between gap-2"
        >
          <.camera_name camera={Map.get(@cameras, id, %{id: id, name: id})} position={index + 1} />
          <span class="flex shrink-0 gap-1">
            <.ui_button
              type="button"
              size="xs"
              variant="ghost"
              phx-click="move_up"
              phx-value-id={id}
              phx-target={@myself}
              disabled={index == 0}
            >
              Move up
            </.ui_button>
            <.ui_button
              type="button"
              size="xs"
              variant="ghost"
              phx-click="unpin"
              phx-value-id={id}
              phx-target={@myself}
            >
              Unpin
            </.ui_button>
          </span>
        </li>
      </ol>
      <input
        type="search"
        id={"#{@id}-search"}
        name="camera_pin_search"
        phx-change="search"
        phx-target={@myself}
        phx-debounce="250"
        autocomplete="off"
        placeholder="Find a camera by name to pin..."
        aria-label="Find a camera by name to pin"
        class={ui_field_class(size: "sm", class: "w-full")}
      />
      <p :if={@error} class="text-sm text-error">{@error}</p>
      <ul :if={@results != []} class="grid gap-1 text-sm">
        <li
          :for={camera <- @results}
          :if={camera.id not in @ids}
          class="flex items-center justify-between gap-2"
        >
          <.camera_name camera={camera} />
          <.ui_button
            id={"#{@id}-add-#{camera.id}"}
            type="button"
            size="xs"
            variant="ghost"
            phx-click="pin"
            phx-value-id={camera.id}
            phx-target={@myself}
          >
            Pin
          </.ui_button>
        </li>
      </ul>
    </div>
    """
  end

  attr :camera, :map, required: true
  attr :position, :integer, default: nil

  defp camera_name(assigns) do
    ~H"""
    <span class="flex min-w-0 items-center gap-2">
      <span class="truncate">{@position && "#{@position}. "}{@camera.name}</span>
      <CameraSensorComponents.radar_badge source={@camera} />
    </span>
    """
  end

  defp pinned(_scope, []), do: %{}

  defp pinned(scope, ids) do
    case cameras(scope, "in:cameras id:(#{Enum.join(ids, ",")})", length(ids)) do
      {:ok, cameras} -> Map.new(cameras, &{&1.id, &1})
      {:error, _reason} -> %{}
    end
  end

  defp search(_scope, ""), do: {:ok, []}

  defp search(scope, text) do
    query = DashboardVariables.substitute("in:cameras name:$text", %{"text" => "%#{text}%"})
    cameras(scope, query, @result_limit)
  end

  defp cameras(scope, query, limit) do
    srql = Application.get_env(:serviceradar_web_ng, :srql_module, ServiceRadarWebNG.SRQL)

    case srql.query(query, %{scope: scope, limit: limit}) do
      {:ok, %{"results" => rows}} -> {:ok, for(%{"id" => _id} = row <- rows, do: camera(row))}
      {:ok, _response} -> {:error, :unexpected_response}
      {:error, reason} -> {:error, reason}
    end
  end

  defp camera(%{"id" => id} = row) do
    %{id: id, name: row["display_name"] || id, sensor_kind: if(row["sensor_kind"] == "radar", do: :radar)}
  end
end

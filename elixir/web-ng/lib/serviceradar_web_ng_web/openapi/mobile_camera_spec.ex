defmodule ServiceRadarWebNGWeb.OpenAPI.MobileCameraSpec do
  @moduledoc "OpenAPI 3.0 definitions of the mobile apps' recorded video and PTZ controls. See `MobileSpec`."

  import ServiceRadarWebNGWeb.OpenAPI.MobileSchemas

  alias OpenApiSpex.MediaType
  alias OpenApiSpex.Operation
  alias OpenApiSpex.Parameter
  alias OpenApiSpex.PathItem
  alias OpenApiSpex.Response
  alias OpenApiSpex.Schema

  @media "/api/mobile/v1/media/cameras/{camera_source_id}"
  @ptz "/api/mobile/v1/cameras/{camera_source_id}/ptz"

  @spec paths(String.t()) :: map()
  def paths(tag) do
    block = path_parameter(:entry_id, "The recorded block's id, from the playlist")

    %{
      "/api/mobile/v1/cameras/{camera_source_id}/playback" => %PathItem{post: playback_operation(tag)},
      @ptz => %PathItem{get: ptz_status_operation(tag)},
      (@ptz <> "/move") => %PathItem{post: ptz_move_operation(tag)},
      (@ptz <> "/hold") => %PathItem{post: ptz_hold_operation(tag)},
      (@ptz <> "/stop") => %PathItem{post: ptz_action_operation(tag, "stopMobileCameraPtz", "Stop active PTZ motion")},
      (@ptz <> "/preset") => %PathItem{post: ptz_preset_operation(tag)},
      (@ptz <> "/release") => %PathItem{
        post: ptz_action_operation(tag, "releaseMobileCameraPtz", "Release PTZ control of the camera")
      },
      (@media <> "/playlist.m3u8") => %PathItem{
        get:
          media_operation(tag, "getMobileCameraPlaylist", "Get the HLS playlist of the ticket's window",
            type: "application/vnd.apple.mpegurl"
          )
      },
      (@media <> "/blocks/{entry_id}/init") => %PathItem{
        get:
          media_operation(tag, "getMobileCameraBlockInit", "Get the initialization segment of a recorded block",
            type: "video/mp4",
            parameters: [block]
          )
      },
      (@media <> "/blocks/{entry_id}/fragments/{index}") => %PathItem{
        get:
          media_operation(tag, "getMobileCameraBlockFragment", "Get one media segment of a recorded block",
            type: "video/mp4",
            parameters: [block, path_parameter(:index, "The segment's number, from the playlist")]
          )
      }
    }
  end

  @spec schemas() :: %{String.t() => Schema.t()}
  def schemas do
    %{
      "MobileCameraPlaybackRequest" => %{
        object(%{
          from_us: microseconds("Start of the window"),
          to_us: microseconds("End of the window, at most 60 minutes after its start"),
          stream_profile_id: nullable(uuid(), "Play only this stream of the camera")
        })
        | required: [:from_us, :to_us]
      },
      "MobileCameraPlayback" =>
        object(%{
          data:
            object(%{
              playlist_path:
                path("The HLS playlist, relative to the installation. It contains a secret: do not store or log it."),
              expires_at: %Schema{
                type: :string,
                format: :"date-time",
                description: "When the path and everything the playlist lists stop working. Then ask for a new one."
              },
              from_us: microseconds("Start of the window"),
              to_us: microseconds("End of the window")
            })
        }),
      "MobileCameraPtzStatus" =>
        object(%{
          data:
            object(%{
              supported: %Schema{type: :boolean},
              capabilities:
                object(%{
                  pan_tilt: %Schema{type: :boolean},
                  zoom: %Schema{type: :boolean},
                  presets: %Schema{type: :boolean}
                }),
              presets: %Schema{
                type: :array,
                items: object(%{id: string(), name: string()})
              },
              controller_name: %Schema{type: :string, nullable: true},
              is_controlled_by_me: %Schema{type: :boolean}
            })
        }),
      "MobileCameraPtzMoveRequest" =>
        object(%{
          hold_id: %Schema{type: :string, minLength: 1, maxLength: 64},
          pan: %Schema{type: :integer, minimum: -100, maximum: 100},
          tilt: %Schema{type: :integer, minimum: -100, maximum: 100},
          zoom: %Schema{type: :integer, minimum: -100, maximum: 100}
        }),
      "MobileCameraPtzHoldRequest" =>
        object(%{
          hold_id: %Schema{type: :string, minLength: 1, maxLength: 64}
        }),
      "MobileCameraPtzPresetRequest" =>
        object(%{
          preset_id: %Schema{type: :string, minLength: 1, maxLength: 256}
        }),
      "MobileCameraPtzAck" => object(%{data: object(%{ok: %Schema{type: :boolean}})}),
      "MobileCameraError" => object(%{error: string("New values may appear")})
    }
  end

  defp ptz_status_operation(tag) do
    %Operation{
      operationId: "getMobileCameraPtz",
      summary: "Read PTZ capabilities, presets and current controller for a camera",
      description: "Requires live camera view and `devices.cameras.ptz.control`.",
      tags: [tag],
      parameters: [camera_parameter()],
      responses: Map.put(ptz_errors(), 200, json_response("PTZ status", "MobileCameraPtzStatus"))
    }
  end

  defp ptz_move_operation(tag) do
    %Operation{
      operationId: "moveMobileCameraPtz",
      summary: "Start or update continuous PTZ movement",
      description: "Opens or reuses the caller's PTZ control session and commands movement.",
      tags: [tag],
      parameters: [camera_parameter()],
      requestBody: body("MobileCameraPtzMoveRequest"),
      responses: Map.put(ptz_errors(), 200, json_response("Movement accepted", "MobileCameraPtzAck"))
    }
  end

  defp ptz_hold_operation(tag) do
    %Operation{
      operationId: "holdMobileCameraPtz",
      summary: "Confirm that an active PTZ press is still held",
      description: "Extends the agent dead-man timer for an active movement. Never starts a movement.",
      tags: [tag],
      parameters: [camera_parameter()],
      requestBody: body("MobileCameraPtzHoldRequest"),
      responses: Map.put(ptz_errors(), 200, json_response("Hold acknowledged", "MobileCameraPtzAck"))
    }
  end

  defp ptz_preset_operation(tag) do
    %Operation{
      operationId: "presetMobileCameraPtz",
      summary: "Move a PTZ camera to a saved preset",
      description: "Requires `presets` capability and `devices.cameras.ptz.control`.",
      tags: [tag],
      parameters: [camera_parameter()],
      requestBody: body("MobileCameraPtzPresetRequest"),
      responses: Map.put(ptz_errors(), 200, json_response("Preset accepted", "MobileCameraPtzAck"))
    }
  end

  defp ptz_action_operation(tag, id, summary) do
    %Operation{
      operationId: id,
      summary: summary,
      tags: [tag],
      parameters: [camera_parameter()],
      responses: Map.put(ptz_errors(), 200, json_response("Action completed", "MobileCameraPtzAck"))
    }
  end

  defp ptz_errors do
    Map.merge(signed_in_errors(), %{
      400 => error("Invalid camera id or PTZ parameters"),
      403 => error("The user lacks `devices.cameras.ptz.control` for this camera"),
      404 => error("The camera does not exist, the user may not view it, or the preset was not found"),
      409 => error("Camera controlled by another operator, retired, unavailable, or session closed"),
      422 => error("Camera does not support PTZ or the requested PTZ capability"),
      429 => json_response("Too many PTZ requests", "MobileError"),
      503 => error("The camera agent or control plane is temporarily unavailable")
    })
  end

  defp playback_operation(tag) do
    %Operation{
      operationId: "createMobileCameraPlayback",
      summary: "Get a playlist address for one window of a camera's recordings",
      description: "For the video player, which cannot send the access token. The address is valid for 15 minutes.",
      tags: [tag],
      parameters: [camera_parameter()],
      requestBody: body("MobileCameraPlaybackRequest"),
      responses:
        Map.merge(signed_in_errors(), %{
          201 => json_response("The playlist's address", "MobileCameraPlayback"),
          400 => error("The camera, the window or the stream is not valid"),
          403 => error("The user may not see recordings, or the token is not a mobile app's"),
          404 => error("The camera does not exist, or the user may not see its recordings"),
          409 => error("`recording_unavailable`: nothing in the window can be played"),
          416 => error("`recording_window_not_satisfiable`: the window is too long"),
          503 => error("The recordings could not be read. Try again.")
        })
    }
  end

  defp media_operation(tag, id, summary, opts) do
    %Operation{
      operationId: id,
      summary: summary,
      description: "Authorized by the ticket in the address alone. An access token or session is not read.",
      tags: [tag],
      security: [],
      parameters: [camera_parameter() | Keyword.get(opts, :parameters, [])] ++ [ticket_parameter()],
      responses: %{
        200 => %Response{
          description: "The media. A `Range` header is ignored.",
          content: %{opts[:type] => %MediaType{schema: %Schema{type: :string, format: :binary}}}
        },
        400 => error("A parameter is not valid"),
        403 =>
          error(
            "`media_ticket_refused`: the ticket is missing, altered, expired or for something else, the user lost access, " <>
              "or the block is not one the ticket's playlist can list"
          ),
        404 => error("The recorded block has no such segment"),
        409 => error("The recording cannot be played"),
        429 => json_response("Too many requests", "MobileError"),
        503 => error("The recording could not be read, or too many are read at once. Try again.")
      }
    }
  end

  defp camera_parameter, do: path_parameter(:camera_source_id, "The camera's id")

  defp ticket_parameter do
    %Parameter{
      name: :media_token,
      in: :query,
      required: true,
      schema: string(),
      description: "The ticket. Every address in the playlist already has it."
    }
  end

  defp error(description), do: json_response(description, "MobileCameraError")

  defp microseconds(description),
    do: %Schema{type: :integer, format: :int64, minimum: 0, description: description <> ", in Unix microseconds"}
end

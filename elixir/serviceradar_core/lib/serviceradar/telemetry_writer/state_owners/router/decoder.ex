defmodule ServiceRadar.TelemetryWriter.StateOwners.Router.Decoder do
  @moduledoc """
  Decodes `serviceradar.writer.v1.StateInput` envelopes (protobuf wire bytes or
  pre-built maps) into a normalized envelope map whose `:payload` is the decoded
  oneof payload message as an atom-keyed map.

  Family identity comes from `ServiceRadar.TelemetryWriter.StateStreamSpec`,
  the single definition of every `STATE_V1` family. A wire envelope whose
  `family` disagrees with the populated payload oneof is rejected.
  """

  alias ServiceRadar.TelemetryWriter.StateOwners.Wire
  alias ServiceRadar.TelemetryWriter.StateStreamSpec

  @family_atoms Map.new(StateStreamSpec.families(), fn {_, token, _, _, _} ->
                  {token, String.to_atom(token)}
                end)

  @enum_name_to_token Map.new(StateStreamSpec.families(), fn {_, token, _, _, _} ->
                        {"STATE_FAMILY_" <> String.upcase(token), token}
                      end)

  @envelope_fields [
    :contract_version,
    :idempotency_key,
    :block,
    :source_stream,
    :source_sequence,
    :source_subject,
    :received_at_ns
  ]

  @doc "Family atoms in `StateStreamSpec.families/0` order."
  @spec family_atoms() :: [atom()]
  def family_atoms do
    Enum.map(StateStreamSpec.families(), fn {_, token, _, _, _} ->
      Map.fetch!(@family_atoms, token)
    end)
  end

  @doc """
  Normalizes a family identifier (atom, subject token, `STATE_FAMILY_*` name,
  or enum integer) to its family atom.
  """
  @spec normalize_family(term()) :: {:ok, atom()} | {:error, term()}
  def normalize_family(family) when is_atom(family) and not is_nil(family) do
    token = Atom.to_string(family)

    case Map.fetch(@family_atoms, token) do
      {:ok, atom} -> {:ok, atom}
      :error -> normalize_family_name(token, family)
    end
  end

  def normalize_family(family) when is_integer(family) do
    case StateStreamSpec.token_for_enum(family) do
      {:ok, token} -> {:ok, Map.fetch!(@family_atoms, token)}
      :error -> {:error, {:unknown_family, family}}
    end
  end

  def normalize_family(family) when is_binary(family) do
    case Map.fetch(@family_atoms, family) do
      {:ok, atom} -> {:ok, atom}
      :error -> normalize_family_name(family, family)
    end
  end

  def normalize_family(other), do: {:error, {:unknown_family, other}}

  defp normalize_family_name(name, original) do
    case Map.fetch(@enum_name_to_token, name) do
      {:ok, token} -> {:ok, Map.fetch!(@family_atoms, token)}
      :error -> {:error, {:unknown_family, original}}
    end
  end

  @doc """
  Decodes a `StateInput`. Binaries are decoded as protobuf wire bytes; maps are
  accepted as already-decoded envelopes.
  """
  @spec decode(binary() | map()) :: {:ok, map()} | {:error, term()}
  def decode(input) when is_map(input) and not is_struct(input), do: {:ok, input}

  def decode(binary) when is_binary(binary) do
    case safe_decode(binary) do
      {:ok, %Wire.StateInput{} = message} -> from_message(message)
      {:error, _} = error -> error
    end
  end

  def decode(_), do: {:error, :invalid_state_input}

  defp safe_decode(binary) do
    {:ok, Wire.StateInput.decode(binary)}
  rescue
    error -> {:error, {:invalid_protobuf, Exception.message(error)}}
  end

  defp from_message(%Wire.StateInput{family: family, payload: payload} = message) do
    with {:ok, family_atom} <- normalize_family(family),
         {:ok, payload_family, payload_map} <- decode_payload(payload),
         :ok <- match_payload_family(family_atom, payload_family) do
      envelope =
        message
        |> Map.take(@envelope_fields)
        |> Map.merge(%{family: family_atom, payload: payload_map})

      {:ok, envelope}
    end
  end

  defp decode_payload(nil), do: {:error, :missing_payload}

  defp decode_payload({field, struct}) when is_atom(field) do
    case StateStreamSpec.token_for_payload(field) do
      {:ok, token} -> {:ok, Map.fetch!(@family_atoms, token), to_plain(struct)}
      :error -> {:error, {:unknown_payload, field}}
    end
  end

  defp match_payload_family(family, family), do: :ok

  defp match_payload_family(family, payload_family),
    do: {:error, {:family_payload_mismatch, %{family: family, payload: payload_family}}}

  @doc "Converts a decoded protobuf struct (recursively) to a plain atom-keyed map."
  @spec to_plain(term()) :: term()
  def to_plain(%Wire.HeaderEntry{key: key, value: value}), do: {key, value}

  def to_plain(%_{} = struct) do
    struct
    |> Map.from_struct()
    |> Map.delete(:__unknown_fields__)
    |> Map.new(fn {k, v} -> {k, to_plain(v)} end)
  end

  def to_plain(list) when is_list(list), do: Enum.map(list, &to_plain/1)
  def to_plain(value), do: value
end

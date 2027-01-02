defmodule ServiceRadar.NetworkConfig.GnmiRollback.ExactJson do
  @moduledoc """
  RFC 8259 JSON decoder that preserves arbitrary-precision decimal numbers via
  canonical `Jason.Fragment` values so rollback derivation and re-serialization
  never lose precision to IEEE-754 float64 rounding.
  """

  defmodule Decimal do
    @moduledoc false
    @enforce_keys [:raw]
    defstruct [:raw]

    defimpl Jason.Encoder do
      def encode(%{raw: raw}, _opts), do: raw
    end

    defimpl String.Chars do
      def to_string(%{raw: raw}), do: raw
    end
  end

  @max_exp_expand 1024

  @spec decode(String.t()) :: {:ok, term()} | {:error, :invalid_json}
  def decode(input) when is_binary(input) do
    case parse_value(skip_ws(input)) do
      {:ok, val, rest} ->
        if skip_ws(rest) == "", do: {:ok, val}, else: {:error, :invalid_json}

      :error ->
        {:error, :invalid_json}
    end
  end

  def decode(_), do: {:error, :invalid_json}

  @spec canonicalize_decimal(String.t()) :: {:ok, String.t()} | :error
  def canonicalize_decimal(raw) when is_binary(raw) do
    case Regex.run(~r/\A(-?)(0|[1-9][0-9]*)(?:\.([0-9]+))?(?:[eE]([+-]?[0-9]+))?\z/, raw) do
      [_, sign, int_part, frac_part, exp_part] ->
        format_decimal(sign == "-", int_part, frac_part, parse_exp(exp_part))

      [_, sign, int_part, frac_part] ->
        format_decimal(sign == "-", int_part, frac_part, 0)

      [_, sign, int_part] ->
        format_decimal(sign == "-", int_part, "", 0)

      _ ->
        :error
    end
  end

  defp parse_exp(""), do: 0
  defp parse_exp(s), do: String.to_integer(s)

  defp format_decimal(neg?, int_part, frac_part, exp) do
    digits = String.trim_leading(int_part <> frac_part, "0")

    if digits == "" do
      {:ok, "0"}
    else
      leading_trimmed = byte_size(int_part) + byte_size(frac_part) - byte_size(digits)
      point = byte_size(int_part) - leading_trimmed + exp

      if abs(point) > @max_exp_expand do
        format_scientific(neg?, digits, point - 1)
      else
        format_fixed(neg?, digits, point)
      end
    end
  end

  defp format_fixed(neg?, digits, point) do
    prefix = if neg?, do: "-", else: ""
    len = byte_size(digits)

    {int_s, frac_s} =
      cond do
        point <= 0 ->
          {"0", String.duplicate("0", -point) <> digits}

        point >= len ->
          {digits <> String.duplicate("0", point - len), ""}

        true ->
          {binary_part(digits, 0, point), binary_part(digits, point, len - point)}
      end

    trimmed_frac = String.trim_trailing(frac_s, "0")

    if trimmed_frac == "" do
      {:ok, prefix <> int_s}
    else
      {:ok, prefix <> int_s <> "." <> trimmed_frac}
    end
  end

  defp format_scientific(neg?, digits, exp) do
    prefix = if neg?, do: "-", else: ""
    trimmed = String.trim_trailing(digits, "0")
    first = binary_part(trimmed, 0, 1)
    rest = binary_part(trimmed, 1, byte_size(trimmed) - 1)
    mantissa = if rest == "", do: first, else: first <> "." <> rest
    {:ok, "#{prefix}#{mantissa}e#{exp}"}
  end

  defp parse_value("{" <> rest), do: parse_object(skip_ws(rest), %{})
  defp parse_value("[" <> rest), do: parse_array(skip_ws(rest), [])
  defp parse_value("\"" <> _ = input), do: parse_string(input)
  defp parse_value("true" <> rest), do: {:ok, true, rest}
  defp parse_value("false" <> rest), do: {:ok, false, rest}
  defp parse_value("null" <> rest), do: {:ok, nil, rest}
  defp parse_value(<<c, _::binary>> = input) when c == ?- or c in ?0..?9, do: parse_number(input)
  defp parse_value(_), do: :error

  defp parse_object("}" <> rest, acc), do: {:ok, acc, rest}

  defp parse_object(input, acc) do
    with {:ok, key, rest} <- parse_string(input),
         ":" <> after_colon <- skip_ws(rest),
         {:ok, val, after_val} <- parse_value(skip_ws(after_colon)) do
      next_acc = Map.put(acc, key, val)

      case skip_ws(after_val) do
        "," <> more -> parse_object_non_empty(skip_ws(more), next_acc)
        "}" <> tail -> {:ok, next_acc, tail}
        _ -> :error
      end
    else
      _ -> :error
    end
  end

  defp parse_object_non_empty("}" <> _, _acc), do: :error
  defp parse_object_non_empty(input, acc), do: parse_object(input, acc)

  defp parse_array("]" <> rest, acc), do: {:ok, Enum.reverse(acc), rest}

  defp parse_array(input, acc) do
    with {:ok, val, after_val} <- parse_value(input) do
      next_acc = [val | acc]

      case skip_ws(after_val) do
        "," <> more -> parse_array_non_empty(skip_ws(more), next_acc)
        "]" <> tail -> {:ok, Enum.reverse(next_acc), tail}
        _ -> :error
      end
    end
  end

  defp parse_array_non_empty("]" <> _, _acc), do: :error
  defp parse_array_non_empty(input, acc), do: parse_array(input, acc)

  defp parse_string("\"" <> _ = input) do
    case scan_string_end(input, 1) do
      {:ok, end_pos} ->
        slice = binary_part(input, 0, end_pos)
        rest = binary_part(input, end_pos, byte_size(input) - end_pos)

        case Jason.decode(slice) do
          {:ok, str} when is_binary(str) -> {:ok, str, rest}
          _ -> :error
        end

      :error ->
        :error
    end
  end

  defp parse_string(_), do: :error

  defp scan_string_end(bin, pos) when pos >= byte_size(bin), do: :error

  defp scan_string_end(bin, pos) do
    case :binary.at(bin, pos) do
      ?" -> {:ok, pos + 1}
      ?\\ -> scan_string_end(bin, pos + 2)
      c when c < 0x20 -> :error
      _ -> scan_string_end(bin, pos + 1)
    end
  end

  defp parse_number(input) do
    len = scan_number_len(input, 0)
    token = binary_part(input, 0, len)
    rest = binary_part(input, len, byte_size(input) - len)

    if String.contains?(token, [".", "e", "E"]) do
      case canonicalize_decimal(token) do
        {:ok, canon} ->
          if String.contains?(canon, [".", "e"]) do
            {:ok, %Decimal{raw: canon}, rest}
          else
            {:ok, String.to_integer(canon), rest}
          end

        :error ->
          :error
      end
    else
      if Regex.match?(~r/\A-?(?:0|[1-9][0-9]*)\z/, token) do
        {:ok, String.to_integer(token), rest}
      else
        :error
      end
    end
  end

  defp scan_number_len(bin, pos) when pos >= byte_size(bin), do: pos

  defp scan_number_len(bin, pos) do
    case :binary.at(bin, pos) do
      c when c in ?0..?9 or c in [?-, ?+, ?., ?e, ?E] -> scan_number_len(bin, pos + 1)
      _ -> pos
    end
  end

  defp skip_ws(<<c, rest::binary>>) when c in [?\s, ?\t, ?\n, ?\r], do: skip_ws(rest)
  defp skip_ws(rest), do: rest
end

defmodule ServiceRadar.SysmonProfiles.Validations.ValidateCgroups do
  @moduledoc """
  Validates Linux cgroup v2 workload collection settings on `SysmonProfile`.

  Mirrors the agent-side rules in `go/pkg/sysmon/cgroup_config.go` so invalid
  selectors are rejected cleanly before being pushed to agents:

  - At most 32 entries per list (`cgroup_roots`, `cgroup_include`, `cgroup_exclude`)
  - Each entry must be valid UTF-8, non-empty, <= 512 bytes, with no null byte
  - Each entry must be a cleaned absolute POSIX path (no `//`, `.`, `..`, or trailing `/`)
  - `cgroup_roots` entries must be `/sys/fs/cgroup` or beneath `/sys/fs/cgroup/`
  - `cgroup_include` and `cgroup_exclude` entries must have valid Go `path.Match` glob syntax
  - `cgroup_limit` must be an integer between 1 and 128
  """

  use Ash.Resource.Validation

  alias Ash.Changeset

  @default_limit 32
  @max_limit 128
  @max_path_bytes 512
  @max_selectors 32
  @cgroup_mount "/sys/fs/cgroup"
  @list_fields [:cgroup_roots, :cgroup_include, :cgroup_exclude]

  @doc "Default maximum number of cgroups sampled per collection cycle."
  @spec default_limit() :: pos_integer()
  def default_limit, do: @default_limit

  @doc "Maximum allowed value for `cgroup_limit`."
  @spec max_limit() :: pos_integer()
  def max_limit, do: @max_limit

  @impl true
  def atomic(changeset, opts, context) do
    case validate(changeset, opts, context) do
      :ok -> :ok
      {:error, error} -> {:error, error}
    end
  end

  @impl true
  def validate(changeset, _opts, _context) do
    with :ok <- validate_limit(changeset) do
      validate_all_lists(changeset)
    end
  end

  @doc """
  Validates a list of cgroup selector strings for the given field.

  Set `root?: true` for `cgroup_roots`.
  """
  @spec validate_selectors(atom(), term(), boolean()) :: :ok | {:error, String.t()}
  def validate_selectors(_field, nil, _root?), do: :ok

  def validate_selectors(field, value, root?) when is_list(value) do
    cond do
      length(value) > @max_selectors ->
        {:error, "at most #{@max_selectors} entries allowed in #{field}"}

      bad = Enum.find(value, fn entry -> not valid_selector?(entry, root?) end) ->
        {:error, invalid_selector_message(field, bad, root?)}

      true ->
        :ok
    end
  end

  def validate_selectors(field, _value, _root?),
    do: {:error, "#{field} must be a list of strings"}

  @doc """
  Returns true when `selector` satisfies the agent's cgroup selector rules.
  """
  @spec valid_selector?(term(), boolean()) :: boolean()
  def valid_selector?(selector, root?) when is_binary(selector) do
    selector != "" and
      String.valid?(selector) and
      byte_size(selector) <= @max_path_bytes and
      not String.contains?(selector, <<0>>) and
      String.starts_with?(selector, "/") and
      posix_clean(selector) == selector and
      if root? do
        selector == @cgroup_mount or String.starts_with?(selector, @cgroup_mount <> "/")
      else
        valid_glob_syntax?(selector)
      end
  end

  def valid_selector?(_, _), do: false

  defp validate_limit(changeset) do
    if changeset.action_type == :create or Changeset.changing_attribute?(changeset, :cgroup_limit) do
      case Changeset.get_attribute(changeset, :cgroup_limit) do
        nil ->
          :ok

        limit when is_integer(limit) and limit >= 1 and limit <= @max_limit ->
          :ok

        _ ->
          {:error, field: :cgroup_limit, message: "must be between 1 and #{@max_limit}"}
      end
    else
      :ok
    end
  end

  defp validate_all_lists(changeset) do
    Enum.reduce_while(@list_fields, :ok, fn field, :ok ->
      if changeset.action_type == :create or Changeset.changing_attribute?(changeset, field) do
        value = Changeset.get_attribute(changeset, field)

        case validate_selectors(field, value, field == :cgroup_roots) do
          :ok -> {:cont, :ok}
          {:error, message} -> {:halt, {:error, field: field, message: message}}
        end
      else
        {:cont, :ok}
      end
    end)
  end

  defp invalid_selector_message(field, bad, true) do
    "invalid #{field} selector #{inspect(bad)}: must be a clean absolute path under #{@cgroup_mount} (max #{@max_path_bytes} bytes)"
  end

  defp invalid_selector_message(field, bad, false) do
    "invalid #{field} selector #{inspect(bad)}: must be a clean absolute glob path (max #{@max_path_bytes} bytes)"
  end

  # Matches Go's path.Clean for absolute paths.
  defp posix_clean("/" <> rest) do
    segments =
      rest
      |> String.split("/")
      |> Enum.reduce([], fn
        "", acc -> acc
        ".", acc -> acc
        "..", [] -> []
        "..", [_ | tail] -> tail
        seg, acc -> [seg | acc]
      end)
      |> Enum.reverse()

    "/" <> Enum.join(segments, "/")
  end

  # Validates Go path.Match pattern syntax (escapes and bracket character classes).
  defp valid_glob_syntax?(pattern) do
    check_glob(pattern)
  end

  defp check_glob(<<>>), do: true
  defp check_glob(<<"\\", _ch::utf8, rest::binary>>), do: check_glob(rest)
  defp check_glob(<<"\\">>), do: false
  defp check_glob(<<"[", rest::binary>>), do: check_class_start(rest)
  defp check_glob(<<_ch::utf8, rest::binary>>), do: check_glob(rest)

  defp check_class_start(<<"^", rest::binary>>), do: check_class(rest, true)
  defp check_class_start(rest), do: check_class(rest, true)

  defp check_class(<<>>, _first?), do: false
  defp check_class(<<"]", _rest::binary>>, true), do: false
  defp check_class(<<"]", rest::binary>>, false), do: check_glob(rest)

  defp check_class(<<"\\", _ch::utf8, rest::binary>>, _first?),
    do: check_class_after_char(rest, nil)

  defp check_class(<<"\\">>, _first?), do: false

  defp check_class(<<lo::utf8, rest::binary>>, _first?) do
    check_class_after_char(rest, lo)
  end

  defp check_class_after_char(<<"-", rest::binary>>, lo) when not is_nil(lo) do
    case rest do
      <<>> ->
        false

      <<"]", _::binary>> ->
        false

      <<"\\", hi::utf8, tail::binary>> ->
        if lo <= hi, do: check_class(tail, false), else: false

      <<"\\">> ->
        false

      <<hi::utf8, tail::binary>> ->
        if lo <= hi, do: check_class(tail, false), else: false
    end
  end

  defp check_class_after_char(rest, _lo), do: check_class(rest, false)
end

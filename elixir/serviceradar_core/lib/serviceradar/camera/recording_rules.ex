defmodule ServiceRadar.Camera.RecordingRules do
  @moduledoc """
  Works out what the recording rules mean for one camera.

  These functions read nothing. The caller supplies the rules and the cameras
  that each rule's query picked.
  """

  alias ServiceRadar.Camera.CameraRecordingRule
  alias ServiceRadar.Camera.RecordingStreamChoice

  @typedoc "The camera IDs each rule's query picked, or `:error` when the query failed."
  @type selections :: %{String.t() => {:ok, MapSet.t(String.t())} | :error}

  @typedoc """
  The first enabled rule that picks a camera. `:undecided` names a rule whose
  query failed and that might have picked the camera first.
  """
  @type match :: {:rule, CameraRecordingRule.t()} | {:undecided, CameraRecordingRule.t()} | :none

  @type decision ::
          :own_settings
          | {:record, CameraRecordingRule.t(), stream :: map()}
          | {:waiting, CameraRecordingRule.t(), RecordingStreamChoice.reason()}
          | {:do_not_record, CameraRecordingRule.t()}
          | {:undecided, CameraRecordingRule.t()}
          | :no_rule

  @type retention :: {pos_integer() | :unlimited, rule_id :: String.t()} | nil

  @doc "Finds the rule that decides for a camera. An enabled rule without a selection counts as failed."
  @spec match(String.t(), [CameraRecordingRule.t()], selections()) :: match()
  def match(camera_id, rules, selections) do
    rules
    |> Enum.filter(& &1.enabled)
    |> Enum.sort_by(& &1.priority)
    |> Enum.find_value(:none, fn rule ->
      case Map.get(selections, rule.id, :error) do
        {:ok, camera_ids} -> if MapSet.member?(camera_ids, camera_id), do: {:rule, rule}
        :error -> {:undecided, rule}
      end
    end)
  end

  @doc """
  Decides whether and how a camera is recorded.

  Options:

    * `:own_settings?` -- whether any stream of the camera has its own recording
      settings, including settings that turn recording off. They win over rules.
    * `:streams` -- the camera's stream profiles.
    * `:kept_stream_id` -- the stream chosen before, if the choice of the rule has
      not changed since.

  A camera that is `:undecided` keeps the result it has.
  """
  @spec decide(match(), keyword()) :: decision()
  def decide(match, opts) do
    if Keyword.fetch!(opts, :own_settings?), do: :own_settings, else: decide_by_rule(match, opts)
  end

  defp decide_by_rule(:none, _opts), do: :no_rule
  defp decide_by_rule({:undecided, rule}, _opts), do: {:undecided, rule}

  defp decide_by_rule({:rule, %{action: :do_not_record} = rule}, _opts),
    do: {:do_not_record, rule}

  defp decide_by_rule({:rule, rule}, opts) do
    streams = Keyword.fetch!(opts, :streams)

    case RecordingStreamChoice.choose(stream_choice(rule), streams, opts[:kept_stream_id]) do
      {:ok, stream} -> {:record, rule, stream}
      {:error, reason} -> {:waiting, rule, reason}
    end
  end

  defp stream_choice(%{stream: :named, stream_name: name}), do: {:named, name}
  defp stream_choice(%{stream: stream}), do: stream

  @doc """
  The retention that the rules give one stream. `nil` means that no rule sets one
  and the installation's default applies. The stream's own override is separate
  and wins over it.

  `recorded?` says whether the stream is recorded from now on, by a rule or by the
  camera's own settings. A stream that is not keeps `stored`, the retention it had:
  turning recording off must not delete video sooner. So does an undecided camera.
  """
  @spec retention(match(), boolean(), retention()) :: retention()
  def retention(_match, false, stored), do: stored
  def retention({:undecided, _rule}, true, stored), do: stored

  def retention({:rule, %{retention_mode: :limited} = rule}, true, _),
    do: {rule.retention_days, rule.id}

  def retention({:rule, %{retention_mode: :unlimited} = rule}, true, _), do: {:unlimited, rule.id}
  def retention(_match, true, _stored), do: nil
end

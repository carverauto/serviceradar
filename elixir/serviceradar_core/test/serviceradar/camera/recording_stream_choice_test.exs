defmodule ServiceRadar.Camera.RecordingStreamChoiceTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Camera.RecordingStreamChoice
  alias ServiceRadar.Camera.StreamProfile

  test "highest and lowest compare size first, then bitrate" do
    streams = [
      stream("Low", 640, 360, 6_000_000),
      stream("High", 2_688, 1_512, 4_000_000),
      stream("High 2", 2_688, 1_512, 8_000_000)
    ]

    assert choose(:highest, streams) == {:ok, "High 2"}
    assert choose(:lowest, streams) == {:ok, "Low"}
  end

  test "bitrate decides when a stream reports no size" do
    streams = [stream("a", nil, nil, 500_000), stream("b", 640, 360, 2_000_000)]

    assert choose(:highest, streams) == {:ok, "b"}
    assert choose(:lowest, streams) == {:ok, "a"}
  end

  test "streams that cannot be compared are not guessed" do
    assert choose(:highest, [stream("a"), stream("b")]) == {:error, :streams_not_comparable}

    # The stream without figures could be the higher one.
    assert choose(:highest, [stream("a", 1_920, 1_080, nil), stream("b")]) ==
             {:error, :streams_not_comparable}
  end

  test "a camera with one usable stream uses it, whatever it reports" do
    streams = [stream("only"), %{stream("jpeg", 3_840, 2_160, nil) | relay_eligible: false}]

    assert choose(:highest, streams) == {:ok, "only"}
    assert choose(:lowest, streams) == {:ok, "only"}
  end

  test "a name ignores case and has no substitute" do
    streams = [stream("Main"), stream("main"), stream("Sub")]

    assert choose({:named, "SUB"}, streams) == {:ok, "Sub"}
    assert choose({:named, "main"}, streams) == {:ok, "main"}
    assert choose({:named, "Main"}, [stream("only")]) == {:error, :no_matching_stream}
    assert choose(:highest, []) == {:error, :no_matching_stream}
  end

  test "the chosen stream is kept while the camera offers it" do
    high = stream("High", 1_920, 1_080, nil)
    low = stream("Low", 3_840, 2_160, nil)

    assert choose(:highest, [high, low], high.id) == {:ok, "High"}
    assert choose(:highest, [low], high.id) == {:ok, "Low"}
    assert choose(:highest, [%{high | relay_eligible: false}, low], high.id) == {:ok, "Low"}
  end

  defp choose(choice, streams, kept \\ nil) do
    with {:ok, stream} <- RecordingStreamChoice.choose(choice, streams, kept) do
      {:ok, stream.profile_name}
    end
  end

  defp stream(name, width \\ nil, height \\ nil, bitrate \\ nil) do
    %StreamProfile{
      id: "stream-#{name}",
      profile_name: name,
      relay_eligible: true,
      metadata: %{"width" => width, "height" => height, "bitrate" => bitrate}
    }
  end
end

defmodule ServiceRadarCoreElx.CameraRecording.ArchiveObjects do
  @moduledoc """
  Signed `HEAD` and `DELETE` of the archive objects one receipt describes.

  `inspect_all/3` compares every object with its receipt and reports which are
  still present. `delete/3` removes one present object and confirms with another
  `HEAD` that it is gone. An object whose ETag or length differs from the receipt
  is never deleted.

  On a versioned bucket the exact version `HEAD` reported is deleted. A plain
  `DELETE` there only hides the object behind a delete marker, so a `404` that
  carries a marker does not count as absent.

  `config.deadline` is the monotonic millisecond at which the caller's pass ends.
  No request starts after it or outlives it: both answer `:pass_deadline`.
  """

  alias ServiceRadar.Camera.ArchiveStorageHTTP, as: HTTP

  @request_timeout_ms 20_000
  @max_error_bytes 16_384
  @refused_statuses [403, 409, 423]

  @type object :: %{key: String.t(), etag: String.t(), length: non_neg_integer(), version_id: String.t() | nil}

  @doc """
  Parses the objects of a receipt, refusing any key outside the binding's namespace.

  The quarantine prefix is refused too: object retention never deletes those copies.
  """
  @spec from_receipt(map(), map()) :: {:ok, [object()]} | {:error, atom()}
  def from_receipt(%{objects: [_ | _] = objects}, %{namespace: namespace}) when is_binary(namespace) do
    prefix = String.trim(namespace, "/") <> "/"

    objects
    |> Enum.reduce_while({:ok, []}, fn object, {:ok, acc} ->
      case parse(object, prefix) do
        {:ok, parsed} -> {:cont, {:ok, [parsed | acc]}}
        :error -> {:halt, {:error, :invalid_archive_receipt}}
      end
    end)
    |> case do
      {:ok, parsed} -> {:ok, Enum.reverse(parsed)}
      error -> error
    end
  end

  def from_receipt(_receipt, _binding), do: {:error, :invalid_archive_receipt}

  defp parse(%{"key" => key, "etag" => etag, "length" => length} = object, prefix)
       when is_binary(key) and is_binary(etag) and etag != "" and is_integer(length) and length >= 0 do
    if String.starts_with?(key, prefix) and
         "_quarantine" not in (key |> String.replace_prefix(prefix, "") |> String.split("/")) do
      {:ok, %{key: key, etag: etag, length: length, version_id: object["version_id"]}}
    else
      :error
    end
  end

  defp parse(_object, _prefix), do: :error

  @doc "Returns the objects still present, each with the version to delete."
  @spec inspect_all(map(), map(), [object()]) :: {:ok, [object()]} | {:error, atom()}
  def inspect_all(config, provider, objects) do
    objects
    |> Enum.reduce_while({:ok, []}, fn object, {:ok, present} ->
      case head(config, provider, object) do
        :absent -> {:cont, {:ok, present}}
        {:present, object} -> {:cont, {:ok, [object | present]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, present} -> {:ok, Enum.reverse(present)}
      error -> error
    end
  end

  @doc """
  Deletes one object and confirms it is gone.

  `{:error, :blocked_by_provider}` means the provider refused and the object is
  untouched. After any other error the outcome is unknown.
  """
  @spec delete(map(), map(), object()) :: :ok | {:error, atom()}
  def delete(config, provider, object) do
    with :ok <- request_delete(config, provider, object) do
      case head(config, provider, object) do
        :absent -> :ok
        {:present, _object} -> {:error, :object_still_present}
        {:error, _} = error -> error
      end
    end
  end

  defp request_delete(config, provider, object) do
    case request(config, provider, :delete, object) do
      {:ok, %{status: status}} when status in [200, 204, 404] -> :ok
      {:ok, %{status: status}} when status in @refused_statuses -> {:error, :blocked_by_provider}
      {:ok, %{status: 400, body: body}} -> {:error, refused_or_failed(body)}
      {:ok, _response} -> {:error, :provider_unavailable}
      {:error, _} = error -> error
    end
  end

  # Some S3-compatible stores answer 400 for an object under a retention lock.
  defp refused_or_failed(body) do
    if String.contains?(body, "<Code>ObjectLocked</Code>"),
      do: :blocked_by_provider,
      else: :provider_unavailable
  end

  defp head(config, provider, object) do
    case request(config, provider, :head, object) do
      {:ok, %{status: 200} = response} -> compare(response, object)
      {:ok, %{status: 404} = response} -> absent_unless_hidden(response)
      {:ok, %{status: 403}} -> {:error, :provider_denied}
      {:ok, _response} -> {:error, :provider_unavailable}
      {:error, _} = error -> error
    end
  end

  defp compare(response, object) do
    same? =
      unquoted(header(response, "etag")) == unquoted(object.etag) and
        header(response, "content-length") == Integer.to_string(object.length)

    if same?,
      do: {:present, %{object | version_id: object.version_id || header(response, "x-amz-version-id")}},
      else: {:error, :object_changed}
  end

  defp absent_unless_hidden(response) do
    if header(response, "x-amz-delete-marker") == "true",
      do: {:error, :object_hidden_by_delete_marker},
      else: :absent
  end

  defp request(config, provider, method, object) do
    destination = provider.destination

    with {:ok, uri} <- HTTP.object_uri(destination["endpoint"], destination["bucket"], object.key) do
      url = uri |> with_version(object.version_id) |> URI.to_string()
      headers = HTTP.sign(provider, method, url, [], nil)
      request_before_deadline(config, method, url, headers)
    end
  end

  defp request_before_deadline(config, method, url, headers) do
    timeout = min(@request_timeout_ms, config.deadline - System.monotonic_time(:millisecond))

    if timeout > 0 do
      config
      |> HTTP.request(method, url, headers, nil, timeout, @max_error_bytes)
      |> deadline_error(config.deadline)
    else
      {:error, :pass_deadline}
    end
  end

  defp deadline_error({:error, _reason} = error, deadline),
    do: if(System.monotonic_time(:millisecond) >= deadline, do: {:error, :pass_deadline}, else: error)

  defp deadline_error(response, _deadline), do: response

  defp with_version(uri, nil), do: uri
  defp with_version(uri, version), do: %{uri | query: "versionId=" <> URI.encode(version, &URI.char_unreserved?/1)}

  defp unquoted(nil), do: nil
  defp unquoted(etag), do: String.trim(etag, "\"")

  defp header(response, name), do: response |> Req.Response.get_header(name) |> List.first()
end

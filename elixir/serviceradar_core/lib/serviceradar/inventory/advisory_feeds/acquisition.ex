defmodule ServiceRadar.Inventory.AdvisoryFeeds.Acquisition do
  @moduledoc """
  Disk-staged feed acquisition (design D2, tasks 3.1/3.2).

  * **VulnCheck** uses the verified two-step backup flow: `GET /v3/backup/<index>`
    with `Authorization: Bearer <token>` returns `data[].url`, a presigned zip
    (15-min TTL). VulnCheck chooses the host of that URL -- it has been an S3
    Global Access Point and is now `serve.vulncheck.com` -- so an egress
    allowlist must admit it alongside `api.vulncheck.com`. The presigned URL is
    fetched **without** the Authorization header and streamed straight to
    `download.zip` on disk. When the index entry carries a `sha256` it is
    verified.
  * **CISA** is a single public JSON streamed to disk.

  Every download (CISA, presigned VulnCheck, the Ubuntu OSV/VEX pair, and
  distribution security exports) uses
  `ServiceRadar.HTTP.EgressClient`; see its module documentation for the
  streaming and CONNECT-proxy contract.
  All downloads stream to a file - the archive is never held whole in memory.
  Extraction uses Erlang `:zip`, leaving `*.json.gz`
  members in place for shard-by-shard decoding by `StreamReader`.

  `:http_get` / `:http_get_json` are injectable for tests.
  """

  alias Palisade.OutboundURLPolicy
  alias ServiceRadar.HTTP.EgressClient
  alias ServiceRadar.Inventory.AdvisoryFeeds.Staging

  defmodule SecretDownloadLimitError do
    @moduledoc false
    defexception message: "archive download exceeded compressed byte limit"
  end

  defmodule CappedFile do
    @moduledoc false
    defstruct [:path, :max_bytes]
  end

  defimpl Collectable, for: CappedFile do
    def into(%{path: path, max_bytes: max_bytes} = original) do
      {:ok, io} = File.open(path, [:write, :binary])

      {{io, 0},
       fn
         {file, size}, {:cont, chunk} ->
           next_size = size + IO.iodata_length(chunk)

           if next_size > max_bytes do
             File.close(file)
             raise ServiceRadar.Inventory.AdvisoryFeeds.Acquisition.SecretDownloadLimitError
           end

           :ok = IO.binwrite(file, chunk)
           {file, next_size}

         {file, _size}, :done ->
           File.close(file)
           original

         {file, _size}, :halt ->
           File.close(file)
           :ok
       end}
    end
  end

  @vulncheck_base "https://api.vulncheck.com/v3/backup"
  @default_timeout_ms 120_000
  @user_agent "ServiceRadar advisory-feed-fetcher"
  @archive_limits %{
    members: 250_000,
    path_bytes: 1_024,
    file_bytes: 64 * 1_024 * 1_024,
    total_bytes: 4 * 1_024 * 1_024 * 1_024,
    compressed_bytes: 2 * 1_024 * 1_024 * 1_024
  }
  @ubuntu_archive_limits %{compressed_bytes: 256 * 1_024 * 1_024}
  @distro_export_limits %{compressed_bytes: 512 * 1_024 * 1_024}
  # A document is decoded in memory, and the largest one seen is 23 MB.
  @distro_document_limits %{compressed_bytes: 128 * 1_024 * 1_024}
  @distro_document_concurrency 2
  @ubuntu_combined_compressed_bytes 512 * 1_024 * 1_024

  @type acquired :: %{
          extracted_dir: Path.t(),
          run_dir: Path.t(),
          download_path: Path.t() | nil,
          format: :json | :json_gz_shards,
          source_url: String.t() | nil,
          sha256: String.t() | nil
        }

  @doc """
  Resolve and download a VulnCheck backup index to disk, then extract it.

  `index` is e.g. `"vulncheck-kev"` or `"nist-nvd2"`. A failed archive transfer
  names the host it came from: `{:download_failed, %{host: "...", reason: reason}}`.
  """
  @spec acquire_vulncheck(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, acquired()} | {:error, term()}
  def acquire_vulncheck(index, token, run_id, opts \\ []) do
    with {:ok, paths} <- Staging.prepare_run(index, run_id) do
      result =
        with {:ok, entry} <- resolve_backup_index(index, token, opts),
             url when is_binary(url) <- entry["url"] || {:error, :no_presigned_url},
             :ok <- stream_to_disk(url, paths.download_path, opts),
             :ok <- maybe_verify_sha256(paths.download_path, entry["sha256"], opts),
             {:ok, format} <- extract(paths.download_path, paths.extracted_dir) do
          {:ok,
           %{
             extracted_dir: paths.extracted_dir,
             run_dir: paths.run_dir,
             download_path: paths.download_path,
             format: format,
             source_url: url,
             sha256: entry["sha256"]
           }}
        else
          {:error, _} = error -> error
          other -> {:error, {:acquire_failed, other}}
        end

      cleanup_failed_run(paths.run_dir, result)
    end
  end

  @doc """
  Download CISA KEV JSON to disk (no archive).

  A failed transfer names the URL host:
  `{:download_failed, %{host: "...", reason: reason}}`.
  """
  @spec acquire_cisa(String.t(), String.t(), keyword()) :: {:ok, acquired()} | {:error, term()}
  def acquire_cisa(url, run_id, opts \\ []) do
    with {:ok, paths} <- Staging.prepare_run("cisa-kev", run_id) do
      json_path = Path.join(paths.extracted_dir, "cisa-kev.json")

      result =
        case stream_to_disk(url, json_path, opts) do
          :ok ->
            {:ok,
             %{
               extracted_dir: paths.extracted_dir,
               run_dir: paths.run_dir,
               download_path: nil,
               format: :json,
               source_url: url,
               sha256: nil
             }}

          {:error, _} = error ->
            error
        end

      cleanup_failed_run(paths.run_dir, result)
    end
  end

  @doc """
  Download the export of a distribution security feed to disk.

  Returns the path of the file inside the run directory, which the caller
  removes. A failed transfer names the URL host:
  `{:download_failed, %{host: "...", reason: reason}}`.
  """
  @spec acquire_export(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, %{run_dir: Path.t(), path: Path.t()}} | {:error, term()}
  def acquire_export(feed, url, run_id, opts \\ []) do
    with {:ok, paths} <- Staging.prepare_run(feed, run_id) do
      path = Path.join(paths.run_dir, "export")
      opts = Keyword.put_new(opts, :limits, @distro_export_limits)

      result =
        case stream_archive(url, path, opts) do
          {:ok, _response} ->
            {:ok, %{run_dir: paths.run_dir, path: path}}

          {:error, {:download_failed, reason}} ->
            {:error, {:download_failed, %{host: url_host(url), reason: reason}}}
        end

      cleanup_failed_run(paths.run_dir, result)
    end
  end

  @doc """
  Download the documents that the index of a distribution security feed lists.

  Each document is passed to `read` as a path in `run_dir` and removed
  afterwards, so the disk holds only the few that are being read. Returns what
  `read` returned for each, in no particular order. The first failure ends it.
  """
  @spec read_documents(
          Path.t(),
          [String.t()],
          (Path.t() -> {:ok, term()} | {:error, term()}),
          keyword()
        ) ::
          {:ok, [term()]} | {:error, term()}
  def read_documents(run_dir, urls, read, opts \\ []) do
    opts = Keyword.put_new(opts, :limits, @distro_document_limits)

    urls
    |> Enum.with_index()
    |> Task.async_stream(
      fn {url, index} ->
        read_document(url, Path.join(run_dir, "document-#{index}"), read, opts)
      end,
      ordered: false,
      max_concurrency: @distro_document_concurrency,
      timeout: :infinity
    )
    |> Enum.reduce_while({:ok, []}, fn
      {:ok, {:ok, result}}, {:ok, results} -> {:cont, {:ok, [result | results]}}
      {:ok, {:error, _reason} = error}, _results -> {:halt, error}
    end)
  end

  defp read_document(url, path, read, opts) do
    result =
      case stream_archive(url, path, opts) do
        {:ok, _response} -> read.(path)
        {:error, {:download_failed, reason}} -> {:error, reason}
      end

    _ = File.rm(path)

    with {:error, reason} <- result, do: {:error, {:document_failed, %{url: url, reason: reason}}}
  end

  @doc """
  Download and validator-pin Canonical's compact OSV/VEX publication pair.

  A plain revalidation HEAD after each download pins the publication the bytes
  came from; the pair only loads when both files still carry the same
  validators. A publication that rolls between a download and its revalidation
  surfaces as `{:error, {:validator_changed, _}}` and is left to Oban's normal
  backoff retry, the same disposition as any other acquisition error.

  Both the downloads and the revalidation HEADs go through `EgressClient`, so
  they leave over `SERVICERADAR_EGRESS_PROXY` like every other external fetch.
  A direct connection is dropped wherever a default-deny egress NetworkPolicy
  admits only the proxy, and surfaced as an opaque connect timeout. URLs must
  still pass the public HTTPS URL policy before any request is made.

  A failure names the artifact (`:osv` or `:vex`) and the URL host, e.g.
  `{:download_failed, %{artifact: :vex, host: "...", reason: reason}}`.
  """
  def acquire_ubuntu_pair(feed, osv_url, vex_url, run_id, opts \\ []) do
    with {:ok, paths} <- Staging.prepare_run(feed, run_id) do
      result = acquire_pair_once(paths, osv_url, vex_url, opts)

      cleanup_failed_run(paths.run_dir, result)
    end
  end

  defp acquire_pair_once(paths, osv_url, vex_url, opts) do
    osv_path = Path.join(paths.run_dir, "osv-all.tar.xz")
    vex_path = Path.join(paths.run_dir, "vex-all.tar.xz")

    download_opts =
      Keyword.update(opts, :limits, @ubuntu_archive_limits, fn limits ->
        Map.merge(@ubuntu_archive_limits, Map.new(limits))
      end)

    combined_limit =
      Keyword.get(opts, :combined_compressed_bytes, @ubuntu_combined_compressed_bytes)

    with {:ok, %{osv: osv_response, vex: vex_response}} <-
           download_ubuntu_pair(
             [{:osv, osv_url, osv_path}, {:vex, vex_url, vex_path}],
             download_opts
           ),
         :ok <- combined_archive_cap(osv_path, vex_path, combined_limit),
         {:ok, osv_current} <- revalidate_archive(:osv, osv_url, opts),
         {:ok, vex_current} <- revalidate_archive(:vex, vex_url, opts),
         {:ok, publication} <-
           validate_ubuntu_publication(
             %{osv: osv_response, vex: vex_response},
             %{osv: osv_current, vex: vex_current},
             Keyword.get(opts, :now, DateTime.utc_now())
           ) do
      artifacts = %{
        osv: artifact_provenance(osv_url, osv_path, osv_response, publication.osv),
        vex: artifact_provenance(vex_url, vex_path, vex_response, publication.vex)
      }

      generation_provenance = combined_generation_provenance(artifacts)

      {:ok,
       %{
         run_dir: paths.run_dir,
         osv_path: osv_path,
         vex_path: vex_path,
         prepared_dir: Path.join(paths.run_dir, "prepared"),
         artifacts: artifacts,
         acquired_at: DateTime.utc_now(),
         generation_provenance: generation_provenance,
         format: :ubuntu_tar_xz_pair
       }}
    end
  end

  defp download_ubuntu_pair(artifacts, opts) do
    artifacts
    |> Task.async_stream(
      fn {kind, url, path} -> {kind, url, stream_archive(url, path, opts)} end,
      ordered: false,
      max_concurrency: 2,
      timeout: :infinity
    )
    |> Enum.reduce_while({:ok, %{}}, fn
      {:ok, {kind, _url, {:ok, response}}}, {:ok, responses} ->
        {:cont, {:ok, Map.put(responses, kind, response)}}

      {:ok, {kind, url, {:error, {:download_failed, reason}}}}, _ ->
        {:halt, {:error, {:download_failed, artifact_error(kind, url, reason)}}}

      {:ok, {_kind, _url, {:error, _} = error}}, _ ->
        {:halt, error}

      {:exit, reason}, _ ->
        {:halt, {:error, {:download_task_exit, reason}}}
    end)
    |> case do
      {:ok, %{osv: _, vex: _} = responses} -> {:ok, responses}
      {:ok, _} -> {:error, :incomplete_pair_download}
      {:error, _} = error -> error
    end
  end

  @doc false
  def validate_ubuntu_publication(download, current, now) do
    with {:ok, osv} <- publication_validator(download.osv),
         {:ok, vex} <- publication_validator(download.vex),
         {:ok, current_osv} <- publication_validator(current.osv),
         {:ok, current_vex} <- publication_validator(current.vex),
         true <- osv == current_osv || {:error, {:validator_changed, :osv}},
         true <- vex == current_vex || {:error, {:validator_changed, :vex}},
         true <-
           abs(DateTime.diff(osv.timestamp, vex.timestamp, :second)) <= 5 ||
             {:error, :publication_skew},
         true <-
           DateTime.diff(osv.timestamp, now, :second) <= 300 ||
             {:error, :future_publication},
         true <-
           DateTime.diff(vex.timestamp, now, :second) <= 300 ||
             {:error, :future_publication} do
      {:ok, %{osv: osv, vex: vex}}
    else
      {:error, _} = error -> error
    end
  end

  defp artifact_provenance(url, path, response, validator) do
    %{
      url: url,
      requested_url: url,
      final_url: Map.get(response, :resolved_url, url),
      etag: validator.etag,
      last_modified: validator.last_modified,
      sha256: sha256(path),
      bytes: File.stat!(path).size
    }
  end

  @doc false
  def combined_generation_provenance(%{osv: osv, vex: vex}) do
    [
      osv.requested_url,
      osv.final_url,
      osv.etag,
      osv.last_modified,
      osv.sha256,
      Integer.to_string(osv.bytes),
      vex.requested_url,
      vex.final_url,
      vex.etag,
      vex.last_modified,
      vex.sha256,
      Integer.to_string(vex.bytes)
    ]
    |> Enum.map(fn value -> [<<byte_size(value)::64-big>>, value] end)
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp combined_archive_cap(osv_path, vex_path, limit) when is_integer(limit) and limit > 0 do
    with {:ok, osv} <- File.stat(osv_path),
         {:ok, vex} <- File.stat(vex_path) do
      cap(osv.size + vex.size, limit, :combined_compressed_bytes)
    end
  end

  defp combined_archive_cap(_, _, _), do: {:error, :invalid_combined_compressed_limit}

  # The revalidation HEAD is deliberately unconditional. A conditional HEAD
  # (`If-Match`/`If-Unmodified-Since`) turns the expected event it guards
  # against — the origin publishing a new archive between the download and the
  # revalidation — into `{:revalidation_status, %{status: 412}}`, discarding the
  # current validators the 412 withholds. A plain HEAD always returns the current
  # `ETag`/`Last-Modified`, and `validate_ubuntu_publication/3` already
  # compares them against the downloaded pair, reporting a roll as
  # `{:validator_changed, _}` (left to Oban's normal backoff retry).
  # Preconditions here would also fail closed forever against weak ETags,
  # which can never satisfy `If-Match` strong comparison (RFC 9110 13.1.1).
  defp revalidate_archive(kind, url, opts) do
    http_head = Keyword.get(opts, :http_head, &default_archive_head/2)
    timeout = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    case http_head.(url, [receive_timeout: timeout] ++ egress_opts(opts)) do
      {:ok, %{status: status} = response} when status in 200..299 ->
        {:ok, response}

      {:ok, %{status: status}} ->
        {:error, {:revalidation_status, %{artifact: kind, host: url_host(url), status: status}}}

      {:error, reason} ->
        {:error, {:revalidation_failed, artifact_error(kind, url, reason)}}

      other ->
        {:error, {:invalid_revalidation_result, artifact_error(kind, url, other)}}
    end
  end

  defp default_archive_head(url, opts) do
    with {:ok, _uri} <- OutboundURLPolicy.validate_https_public_url(url) do
      EgressClient.head(url, [headers: [{"user-agent", @user_agent}]] ++ opts)
    end
  end

  defp artifact_error(kind, url, reason) do
    %{artifact: kind, host: url_host(url), reason: reason}
  end

  defp url_host(url), do: URI.parse(url).host

  # Transport settings a caller (or a test) may pin for the egress client.
  defp egress_opts(opts), do: Keyword.take(opts, [:proxy, :profile, :cacerts, :cacertfile])

  defp publication_validator(response) do
    etag = response_header(response, "etag")
    modified = response_header(response, "last-modified")

    with true <-
           (is_binary(etag) and String.trim(etag) != "" and
              not String.contains?(etag, <<0>>)) || {:error, :missing_etag},
         true <-
           (is_binary(modified) and String.trim(modified) != "" and
              not String.contains?(modified, <<0>>)) ||
             {:error, :missing_last_modified},
         {:ok, timestamp} <- parse_http_date(modified) do
      {:ok, %{etag: etag, last_modified: modified, timestamp: timestamp}}
    else
      {:error, _} = error -> error
    end
  end

  defp parse_http_date(value) do
    case :httpd_util.convert_request_date(String.to_charlist(value)) do
      {{year, month, day}, {hour, minute, second}} ->
        DateTime.new(Date.new!(year, month, day), Time.new!(hour, minute, second), "Etc/UTC")

      _ ->
        {:error, :invalid_last_modified}
    end
  rescue
    _ -> {:error, :invalid_last_modified}
  end

  defp response_header(%{headers: headers}, name) when is_map(headers) do
    case Map.get(headers, name) do
      [value | _] when is_binary(value) -> value
      value when is_binary(value) -> value
      _ -> nil
    end
  end

  defp response_header(%{etag: value}, "etag") when is_binary(value), do: value

  defp response_header(%{last_modified: value}, "last-modified") when is_binary(value), do: value

  defp response_header(_, _), do: nil

  defp stream_archive(url, path, opts) do
    http_get = Keyword.get(opts, :http_get, &default_archive_get/2)
    timeout = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    limits = Map.merge(@archive_limits, Map.new(Keyword.get(opts, :limits, %{})))
    _ = File.rm(path)

    case http_get.(
           url,
           [
             into: %CappedFile{path: path, max_bytes: limits.compressed_bytes},
             receive_timeout: timeout
           ] ++
             Keyword.take(opts, [:accept]) ++ egress_opts(opts)
         ) do
      :ok -> {:ok, %{status: 200}}
      {:ok, %{status: status} = response} when status in 200..299 -> {:ok, response}
      {:ok, %{status: status}} -> download_error(path, {:http_status, status})
      {:error, reason} -> download_error(path, reason)
      other -> download_error(path, {:invalid_http_result, other})
    end
  rescue
    _error in SecretDownloadLimitError ->
      download_error(path, {:archive_limit_exceeded, :compressed_bytes})

    error ->
      download_error(path, error)
  end

  # Redirects are not followed (`EgressClient.get/2`), so a 3xx surfaces as
  # `{:http_status, status}` instead of silently fetching another origin. The
  # compressed cap is enforced by the client before a chunk reaches the file.
  defp default_archive_get(url, opts) do
    {%CappedFile{path: path, max_bytes: max_bytes}, opts} = Keyword.pop!(opts, :into)
    {accept, opts} = Keyword.pop(opts, :accept, "*/*")

    with {:ok, _uri} <- OutboundURLPolicy.validate_https_public_url(url) do
      opts =
        Keyword.merge(opts,
          max_bytes: max_bytes,
          headers: [{"user-agent", @user_agent}, {"accept", accept}]
        )

      case write_to_file(path, &EgressClient.get(url, Keyword.put(opts, :into, &1))) do
        {:error, :response_too_large} -> {:error, {:archive_limit_exceeded, :compressed_bytes}}
        result -> result
      end
    end
  end

  defp cap(value, limit, _kind) when is_integer(value) and value <= limit, do: :ok
  defp cap(_value, _limit, kind), do: {:error, {:archive_limit_exceeded, kind}}

  defp sha256(path) do
    path
    |> File.stream!(1_048_576, [])
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  defp cleanup_failed_run(_run_dir, {:ok, _} = ok), do: ok

  defp cleanup_failed_run(run_dir, {:error, _} = error) do
    Staging.cleanup_run(run_dir)
    error
  end

  @doc """
  Resolve the backup index: `GET /v3/backup/<index>` (Bearer) → first `data[]`.
  """
  @spec resolve_backup_index(String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def resolve_backup_index(index, token, opts \\ []) do
    url = "#{@vulncheck_base}/#{index}"
    http_get_json = Keyword.get(opts, :http_get_json, &default_get_json/2)

    headers = [{"authorization", "Bearer #{token}"}]

    case http_get_json.(url, headers) do
      {:ok, %{"data" => [first | _]}} when is_map(first) -> {:ok, first}
      {:ok, %{"data" => []}} -> {:error, :empty_backup_index}
      {:ok, other} -> {:error, {:unexpected_backup_response, response_shape(other)}}
      {:error, reason} -> {:error, {:backup_index_failed, reason}}
    end
  end

  # The index body lists presigned download URLs, whose query is a credential,
  # so an unexpected body is reported by its shape and never by its content.
  defp response_shape(%{} = body), do: {:map, body |> Map.keys() |> Enum.sort() |> Enum.take(20)}
  defp response_shape(body) when is_list(body), do: {:list, length(body)}
  defp response_shape(body) when is_binary(body), do: {:binary, byte_size(body)}
  defp response_shape(_body), do: :other

  @doc """
  Extract `download.zip` into `extracted_dir`; classify the payload.

  Returns `{:ok, :json_gz_shards}` when the archive contains `*.json.gz` members
  (nist-nvd2) or `{:ok, :json}` for a single `.json` (KEV).
  """
  @spec extract(Path.t(), Path.t()) :: {:ok, :json | :json_gz_shards} | {:error, term()}
  def extract(zip_path, extracted_dir) do
    case :zip.unzip(String.to_charlist(zip_path), [{:cwd, String.to_charlist(extracted_dir)}]) do
      {:ok, _files} ->
        {:ok, classify(extracted_dir)}

      {:error, reason} ->
        {:error, {:unzip_failed, reason}}
    end
  end

  defp classify(extracted_dir) do
    case File.ls(extracted_dir) do
      {:ok, names} ->
        if Enum.any?(names, &String.ends_with?(&1, ".json.gz")) do
          :json_gz_shards
        else
          :json
        end

      _ ->
        :json
    end
  end

  defp stream_to_disk(url, dest_path, opts) do
    http_get = Keyword.get(opts, :http_get, &default_stream_get/2)
    timeout = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    _ = File.mkdir_p(Path.dirname(dest_path))
    _ = File.rm(dest_path)

    # No Authorization header on the presigned GET — the URL is self-signed.
    download_opts =
      opts
      |> Keyword.take([:proxy, :profile, :cacerts, :cacertfile])
      |> Keyword.merge(into: File.stream!(dest_path), receive_timeout: timeout)

    case http_get.(url, download_opts) do
      :ok -> :ok
      {:ok, %{status: status}} when status in 200..299 -> :ok
      {:ok, %{status: status}} -> download_error(dest_path, url, {:http_status, status})
      {:error, reason} -> download_error(dest_path, url, reason)
      other -> download_error(dest_path, url, {:invalid_http_result, other})
    end
  rescue
    error -> download_error(dest_path, url, error)
  end

  # The reason names the host because the transport error does not. The
  # VulnCheck archive comes from whichever host the backup index hands back, and
  # an egress proxy that refuses it answers CONNECT with a 407 that :httpc
  # reports as `{:could_not_establish_ssl_tunnel, {_, 407, _}}` -- with no
  # destination in it. Only the host: a presigned URL's query is a credential.
  defp download_error(dest_path, url, reason),
    do: download_error(dest_path, %{host: url_host(url), reason: reason})

  defp download_error(dest_path, reason) do
    _ = File.rm(dest_path)
    {:error, {:download_failed, reason}}
  end

  defp maybe_verify_sha256(_path, sha256, _opts) when sha256 in [nil, ""], do: :ok

  defp maybe_verify_sha256(path, expected, _opts) do
    actual =
      path
      |> File.stream!(1_048_576, [])
      |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
      |> :crypto.hash_final()
      |> Base.encode16(case: :lower)

    if String.downcase(expected) == actual do
      :ok
    else
      {:error, {:sha256_mismatch, expected: String.downcase(expected), actual: actual}}
    end
  end

  # EgressClient, not the shared Finch pool (`ServiceRadar.HTTP.EgressProxy`).
  # No per-request retry: a failed lookup fails this acquisition, like any
  # other download failure here.
  defp default_get_json(url, headers) do
    opts = [
      headers: [{"user-agent", @user_agent} | headers],
      receive_timeout: @default_timeout_ms
    ]

    case EgressClient.fetch_json(url, opts) do
      {:ok, %Req.Response{status: 200, body: %{} = body}} -> {:ok, body}
      {:ok, %Req.Response{status: 200}} -> {:error, :unexpected_json}
      {:ok, %Req.Response{status: status}} -> {:error, {:http_status, status}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp default_stream_get(url, opts) do
    {%{path: path}, opts} = Keyword.pop!(opts, :into)
    opts = Keyword.put(opts, :headers, [{"user-agent", @user_agent}])

    write_to_file(path, &EgressClient.get(url, Keyword.put(opts, :into, &1)))
  end

  # Opens `path` and hands `fetch` an `EgressClient` `:into` callback that
  # writes each streamed chunk to it.
  defp write_to_file(path, fetch) do
    case File.open(path, [:write, :binary], fn file ->
           fetch.(fn {:data, chunk}, acc ->
             case :file.write(file, chunk) do
               :ok -> {:cont, acc}
               {:error, reason} -> {:error, reason}
             end
           end)
         end) do
      {:ok, result} -> result
      {:error, _} = error -> error
    end
  end
end

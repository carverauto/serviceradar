defmodule ServiceRadar.Accounting.StatementDispatch do
  @moduledoc """
  Handles immutable PDF statement download verification and email dispatch
  (on-demand multi-recipient sends and automated period-close delivery).

  Finalized periods always serve the persisted immutable PDF artifact verified
  against `statement_sha256` without re-querying expired raw telemetry.
  """

  alias ServiceRadar.Accounting.BillingPeriod
  alias ServiceRadar.Accounting.PowerBillingPeriod
  alias ServiceRadar.Accounting.StatementStore
  alias ServiceRadar.OutboundMail

  @max_recipients 25

  @doc """
  Retrieves the verified PDF bytes for a finalized traffic or power billing period.
  """
  @spec fetch_statement_pdf(struct(), keyword()) ::
          {:ok, binary(), String.t()} | {:error, term()}
  def fetch_statement_pdf(period, opts \\ []) do
    artifact_ref = Map.get(period, :statement_artifact_ref)
    sha = Map.get(period, :statement_sha256)

    cond do
      Map.get(period, :status) != "closed" ->
        {:error, :period_not_closed}

      not (is_binary(artifact_ref) and artifact_ref != "" and is_binary(sha) and sha != "") ->
        {:error, :statement_not_available}

      true ->
        with {:ok, bytes} <- StatementStore.fetch_verified(artifact_ref, sha, opts) do
          {:ok, bytes, statement_filename(period)}
        end
    end
  end

  @doc """
  Validates recipients, retrieves and digest-verifies the persisted immutable
  PDF statement, dispatches email via `OutboundMail`, updates
  `email_dispatched_at`, and emits an audit telemetry event.
  """
  @spec send_statement_email(struct(), [String.t()], keyword()) ::
          {:ok, map()} | {:error, term()}
  def send_statement_email(period, recipients, opts \\ []) do
    actor = Keyword.get(opts, :actor)
    notes = opts |> Keyword.get(:notes, "") |> to_string() |> String.trim()
    subject_override = Keyword.get(opts, :subject)
    mailer_fn = Keyword.get(opts, :mailer_fn, &default_send/1)
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with {:ok, clean_recipients} <- validate_recipients(recipients),
         {:ok, pdf_bytes, filename} <- fetch_statement_pdf(period, opts),
         email =
           build_email(period, clean_recipients, filename, pdf_bytes, notes, subject_override),
         {:ok, _meta} <- mailer_fn.(email),
         :ok <- maybe_record_dispatch(period, now, actor, opts) do
      audit = %{
        period_id: period.id,
        artifact_ref: period.statement_artifact_ref,
        statement_sha256: period.statement_sha256,
        recipients: clean_recipients,
        notes: notes,
        dispatched_at: DateTime.to_iso8601(now),
        filename: filename,
        byte_size: byte_size(pdf_bytes)
      }

      :telemetry.execute(
        [:serviceradar, :accounting, :statement, :dispatched],
        %{byte_size: byte_size(pdf_bytes), recipient_count: length(clean_recipients)},
        %{
          period_id: period.id,
          statement_sha256: period.statement_sha256,
          actor_id: actor && Map.get(actor, :id)
        }
      )

      {:ok, audit}
    end
  end

  @doc "Validates email recipients and rejects header injection."
  @spec validate_recipients([term()] | term()) :: {:ok, [String.t()]} | {:error, term()}
  def validate_recipients(recipients) when is_list(recipients) do
    cleaned =
      recipients
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    cond do
      cleaned == [] ->
        {:error, :missing_recipients}

      length(cleaned) > @max_recipients ->
        {:error, :too_many_recipients}

      Enum.any?(cleaned, &invalid_email?/1) ->
        {:error, :invalid_recipient_email}

      true ->
        {:ok, cleaned}
    end
  end

  def validate_recipients(_), do: {:error, :missing_recipients}

  defp invalid_email?(addr) do
    String.contains?(addr, ["\r", "\n", "\0"]) or
      not Regex.match?(~r/^[^@\s]+@[^@\s]+\.[^@\s]+$/, addr)
  end

  defp build_email(period, recipients, filename, pdf_bytes, notes, subject_override) do
    subject =
      (subject_override || "ServiceRadar Usage Statement - #{period_window(period)}")
      |> String.replace(~r/[\r\n]+/, " ")
      |> String.trim()

    notes_html =
      if notes == "" do
        ""
      else
        "<p style=\"margin-top:12px;color:#334155;\"><strong>Notes:</strong> #{html_escape(notes)}</p>"
      end

    html =
      """
      <div style="font-family:system-ui,-apple-system,sans-serif;color:#0f172a;max-width:640px;">
        <h2 style="margin:0 0 8px;">ServiceRadar Usage Statement</h2>
        <p style="margin:0;color:#475569;">Period: #{html_escape(period_window(period))}</p>
        <p style="margin:8px 0 0;color:#475569;">SHA-256: <code>#{html_escape(period.statement_sha256)}</code></p>
        #{notes_html}
        <p style="margin-top:16px;font-size:12px;color:#64748b;">
          The immutable PDF usage statement is attached to this email.
        </p>
      </div>
      """

    attachment =
      Swoosh.Attachment.new({:data, pdf_bytes},
        filename: filename,
        content_type: "application/pdf",
        type: :attachment
      )

    [
      from: OutboundMail.from_tuple(),
      to: recipients,
      subject: subject,
      html_body: html,
      text_body:
        "ServiceRadar Usage Statement (#{period_window(period)})\n" <>
          "SHA-256: #{period.statement_sha256}\n" <>
          if(notes == "", do: "", else: "Notes: #{notes}\n")
    ]
    |> Swoosh.Email.new()
    |> Swoosh.Email.attachment(attachment)
  end

  defp maybe_record_dispatch(period, now, actor, opts) do
    if Keyword.get(opts, :persist_audit?, true) and
         match?(%{__struct__: m} when m in [BillingPeriod, PowerBillingPeriod], period) do
      case period
           |> Ash.Changeset.for_update(:record_email_dispatch, %{email_dispatched_at: now})
           |> Ash.update(actor: actor) do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      :ok
    end
  end

  defp default_send(email), do: OutboundMail.deliver(email)

  defp statement_filename(%{__struct__: PowerBillingPeriod} = period),
    do: "serviceradar-power-statement-#{period_slug(period)}.pdf"

  defp statement_filename(period), do: "serviceradar-traffic-statement-#{period_slug(period)}.pdf"

  defp period_slug(period) do
    start_date = period.period_start |> DateTime.to_date() |> Date.to_iso8601()
    "#{period.id}-#{start_date}"
  end

  defp period_window(period) do
    "#{DateTime.to_date(period.period_start)} to #{DateTime.to_date(period.period_end)}"
  end

  defp html_escape(value) do
    value
    |> to_string()
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&#39;")
  end
end

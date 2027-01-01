defmodule ServiceRadar.Accounting.TrafficService.Accounts do
  @moduledoc false

  alias ServiceRadar.Accounting.BackboneCapacityGroup
  alias ServiceRadar.Accounting.BillingAccount
  alias ServiceRadar.Accounting.BillingPeriod
  alias ServiceRadar.Accounting.BillingPortMember
  alias ServiceRadar.Accounting.TrafficService.Support

  require Ash.Query

  @doc "Lists all traffic billing accounts visible to `actor`."
  @spec list_accounts(keyword()) :: {:ok, [BillingAccount.t()]} | {:error, term()}
  def list_accounts(opts \\ []) do
    BillingAccount
    |> Ash.Query.sort(name: :asc)
    |> Ash.Query.load([:port_members])
    |> Ash.read(Support.ash_opts(opts))
  end

  @doc "Fetches a single billing account by UUID."
  @spec get_account(String.t(), keyword()) :: {:ok, BillingAccount.t()} | {:error, term()}
  def get_account(id, opts \\ []) do
    BillingAccount
    |> Ash.Query.for_read(:by_id, %{id: id})
    |> Ash.Query.load([:port_members])
    |> Ash.read_one(Support.ash_opts(opts))
    |> case do
      {:ok, nil} -> {:error, :not_found}
      {:ok, account} -> {:ok, account}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Creates a traffic billing account."
  @spec create_account(map(), keyword()) :: {:ok, BillingAccount.t()} | {:error, term()}
  def create_account(attrs, opts \\ []) do
    BillingAccount
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create(Support.ash_opts(opts))
  end

  @doc "Updates a traffic billing account."
  @spec update_account(BillingAccount.t(), map(), keyword()) ::
          {:ok, BillingAccount.t()} | {:error, term()}
  def update_account(account, attrs, opts \\ []) do
    account
    |> Ash.Changeset.for_update(:update, attrs)
    |> Ash.update(Support.ash_opts(opts))
  end

  @doc "Deletes a traffic billing account."
  @spec delete_account(BillingAccount.t(), keyword()) :: :ok | {:error, term()}
  def delete_account(account, opts \\ []) do
    Ash.destroy(account, Support.ash_opts(opts))
  end

  @doc "Adds a member interface port to a billing account."
  @spec add_port_member(String.t(), map(), keyword()) ::
          {:ok, BillingPortMember.t()} | {:error, term()}
  def add_port_member(billing_account_id, attrs, opts \\ []) do
    BillingPortMember
    |> Ash.Changeset.for_create(:create, Map.put(attrs, "billing_account_id", billing_account_id))
    |> Ash.create(Support.ash_opts(opts))
  end

  @doc "Removes a member port by ID."
  @spec remove_port_member(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def remove_port_member(billing_account_id, port_member_id, opts \\ []) do
    BillingPortMember
    |> Ash.Query.filter(id == ^port_member_id and billing_account_id == ^billing_account_id)
    |> Ash.read_one(Support.ash_opts(opts))
    |> case do
      {:ok, nil} -> {:error, :not_found}
      {:ok, member} -> Ash.destroy(member, Support.ash_opts(opts))
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Lists up to `limit` most recent periods for a billing account."
  @spec list_periods(String.t(), keyword()) :: {:ok, [BillingPeriod.t()]} | {:error, term()}
  def list_periods(billing_account_id, opts \\ []) do
    limit = opts |> Keyword.get(:limit, 13) |> min(120) |> max(1)

    BillingPeriod
    |> Ash.Query.for_read(:by_account, %{billing_account_id: billing_account_id})
    |> Ash.Query.limit(limit)
    |> Ash.read(Support.ash_opts(opts))
  end

  @doc "Lists up to `limit` periods strictly preceding `before_start`."
  @spec list_prior_periods(String.t(), DateTime.t(), keyword()) ::
          {:ok, [BillingPeriod.t()]} | {:error, term()}
  def list_prior_periods(billing_account_id, %DateTime{} = before_start, opts \\ []) do
    limit = opts |> Keyword.get(:limit, 12) |> min(120) |> max(1)

    BillingPeriod
    |> Ash.Query.for_read(:by_account, %{billing_account_id: billing_account_id})
    |> Ash.Query.filter(period_start < ^before_start)
    |> Ash.Query.limit(limit)
    |> Ash.read(Support.ash_opts(opts))
  end

  @doc "Fetches a single billing period by ID."
  @spec get_period(String.t(), keyword()) :: {:ok, BillingPeriod.t()} | {:error, term()}
  def get_period(id, opts \\ []) do
    BillingPeriod
    |> Ash.Query.for_read(:by_id, %{id: id})
    |> Ash.read_one(Support.ash_opts(opts))
    |> case do
      {:ok, nil} -> {:error, :not_found}
      {:ok, period} -> {:ok, period}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Lists current + 12 prior periods comparison payload combining finalized snapshots."
  @spec twelve_period_comparison(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def twelve_period_comparison(billing_account_id, opts \\ []) do
    with {:ok, periods} <- list_periods(billing_account_id, Keyword.put(opts, :limit, 13)) do
      ordered = Enum.reverse(periods)
      current = List.last(ordered)
      prior = if ordered == [], do: [], else: Enum.drop(ordered, -1)

      {:ok,
       %{
         billing_account_id: billing_account_id,
         current_period: current,
         prior_periods: prior,
         periods: ordered,
         total_in_bytes: Enum.reduce(ordered, 0, &(&1.total_in_bytes + &2)),
         total_out_bytes: Enum.reduce(ordered, 0, &(&1.total_out_bytes + &2)),
         max_p95_billable_bps: ordered |> Enum.map(& &1.p95_billable_bps) |> Enum.max(fn -> 0 end)
       }}
    end
  end

  @doc "Lists backbone capacity groups."
  @spec list_backbone_groups(keyword()) :: {:ok, [BackboneCapacityGroup.t()]} | {:error, term()}
  def list_backbone_groups(opts \\ []) do
    BackboneCapacityGroup
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(Support.ash_opts(opts))
  end

  @doc "Creates a backbone capacity group."
  @spec create_backbone_group(map(), keyword()) ::
          {:ok, BackboneCapacityGroup.t()} | {:error, term()}
  def create_backbone_group(attrs, opts \\ []) do
    BackboneCapacityGroup
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create(Support.ash_opts(opts))
  end

  @spec get_backbone_group(String.t(), keyword()) ::
          {:ok, BackboneCapacityGroup.t()} | {:error, term()}
  def get_backbone_group(id, opts) do
    BackboneCapacityGroup
    |> Ash.Query.for_read(:by_id, %{id: id})
    |> Ash.read_one(Support.ash_opts(opts))
    |> case do
      {:ok, nil} -> {:error, :not_found}
      {:ok, group} -> {:ok, group}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec existing_period(String.t(), DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, BillingPeriod.t() | nil} | {:error, term()}
  def existing_period(account_id, period_start, period_end, opts) do
    BillingPeriod
    |> Ash.Query.filter(
      billing_account_id == ^account_id and period_start == ^period_start and
        period_end == ^period_end
    )
    |> Ash.read_one(Support.ash_opts(opts))
  end
end

defmodule ServiceRadar.Accounting.PowerService.TopologyAndAccounts do
  @moduledoc false

  alias ServiceRadar.Accounting.PowerBillingAccount
  alias ServiceRadar.Accounting.PowerBillingPeriod
  alias ServiceRadar.Accounting.PowerService.Support
  alias ServiceRadar.Accounting.PowerTopologyEdge

  require Ash.Query

  @doc "Lists all power topology edges."
  @spec list_topology_edges(keyword()) :: {:ok, [PowerTopologyEdge.t()]} | {:error, term()}
  def list_topology_edges(opts \\ []) do
    PowerTopologyEdge
    |> Ash.Query.sort(source_kind: :asc, source_uid: :asc, target_uid: :asc)
    |> Ash.read(Support.ash_opts(opts))
  end

  @doc "Fetches a power topology edge by ID."
  @spec get_topology_edge(String.t(), keyword()) ::
          {:ok, PowerTopologyEdge.t()} | {:error, term()}
  def get_topology_edge(id, opts \\ []) do
    PowerTopologyEdge
    |> Ash.Query.for_read(:by_id, %{id: id})
    |> Ash.read_one(Support.ash_opts(opts))
    |> case do
      {:ok, nil} -> {:error, :not_found}
      {:ok, edge} -> {:ok, edge}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Creates a power topology edge."
  @spec create_topology_edge(map(), keyword()) ::
          {:ok, PowerTopologyEdge.t()} | {:error, term()}
  def create_topology_edge(attrs, opts \\ []) do
    PowerTopologyEdge
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create(Support.ash_opts(opts))
  end

  @doc "Updates a power topology edge."
  @spec update_topology_edge(PowerTopologyEdge.t(), map(), keyword()) ::
          {:ok, PowerTopologyEdge.t()} | {:error, term()}
  def update_topology_edge(edge, attrs, opts \\ []) do
    edge
    |> Ash.Changeset.for_update(:update, attrs)
    |> Ash.update(Support.ash_opts(opts))
  end

  @doc "Deletes a power topology edge by ID."
  @spec delete_topology_edge(String.t(), keyword()) :: :ok | {:error, term()}
  def delete_topology_edge(id, opts \\ []) do
    with {:ok, edge} <- get_topology_edge(id, opts) do
      Ash.destroy(edge, Support.ash_opts(opts))
    end
  end

  @doc "Builds a nodes + edges graph structure for the Datacentre Power NetMap."
  @spec topology_graph(keyword()) :: {:ok, map()} | {:error, term()}
  def topology_graph(opts \\ []) do
    with {:ok, edges} <- list_topology_edges(opts) do
      nodes =
        edges
        |> Enum.flat_map(fn e ->
          [
            %{uid: e.source_uid, kind: e.source_kind, label: e.source_label || e.source_uid},
            %{uid: e.target_uid, kind: e.target_kind, label: e.target_label || e.target_uid}
          ]
        end)
        |> Enum.uniq_by(& &1.uid)

      {:ok,
       %{
         nodes: nodes,
         edges:
           Enum.map(edges, fn e ->
             %{
               id: e.id,
               source_uid: e.source_uid,
               source_kind: e.source_kind,
               source_label: e.source_label,
               target_uid: e.target_uid,
               target_kind: e.target_kind,
               target_label: e.target_label,
               phase: e.phase,
               feed: e.feed,
               rated_kw: e.rated_kw,
               rated_amps: e.rated_amps
             }
           end)
       }}
    end
  end

  @doc "Lists all power billing accounts."
  @spec list_billing_accounts(keyword()) :: {:ok, [PowerBillingAccount.t()]} | {:error, term()}
  def list_billing_accounts(opts \\ []) do
    PowerBillingAccount
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(Support.ash_opts(opts))
  end

  @doc "Fetches a power billing account by ID."
  @spec get_billing_account(String.t(), keyword()) ::
          {:ok, PowerBillingAccount.t()} | {:error, term()}
  def get_billing_account(id, opts \\ []) do
    PowerBillingAccount
    |> Ash.Query.for_read(:by_id, %{id: id})
    |> Ash.read_one(Support.ash_opts(opts))
    |> case do
      {:ok, nil} -> {:error, :not_found}
      {:ok, account} -> {:ok, account}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Creates a power billing account."
  @spec create_billing_account(map(), keyword()) ::
          {:ok, PowerBillingAccount.t()} | {:error, term()}
  def create_billing_account(attrs, opts \\ []) do
    PowerBillingAccount
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create(Support.ash_opts(opts))
  end

  @doc "Updates a power billing account."
  @spec update_billing_account(PowerBillingAccount.t(), map(), keyword()) ::
          {:ok, PowerBillingAccount.t()} | {:error, term()}
  def update_billing_account(account, attrs, opts \\ []) do
    account
    |> Ash.Changeset.for_update(:update, attrs)
    |> Ash.update(Support.ash_opts(opts))
  end

  @doc "Lists power billing periods for an account."
  @spec list_periods(String.t(), keyword()) :: {:ok, [PowerBillingPeriod.t()]} | {:error, term()}
  def list_periods(account_id, opts \\ []) do
    limit = opts |> Keyword.get(:limit, 13) |> min(120) |> max(1)

    PowerBillingPeriod
    |> Ash.Query.for_read(:by_account, %{power_billing_account_id: account_id})
    |> Ash.Query.limit(limit)
    |> Ash.read(Support.ash_opts(opts))
  end

  @doc "Lists up to `limit` power periods strictly preceding `before_start`."
  @spec list_prior_periods(String.t(), DateTime.t(), keyword()) ::
          {:ok, [PowerBillingPeriod.t()]} | {:error, term()}
  def list_prior_periods(account_id, %DateTime{} = before_start, opts \\ []) do
    limit = opts |> Keyword.get(:limit, 12) |> min(120) |> max(1)

    PowerBillingPeriod
    |> Ash.Query.for_read(:by_account, %{power_billing_account_id: account_id})
    |> Ash.Query.filter(period_start < ^before_start)
    |> Ash.Query.limit(limit)
    |> Ash.read(Support.ash_opts(opts))
  end

  @doc "Lists current + 12 prior power billing periods comparison payload."
  @spec twelve_period_comparison(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def twelve_period_comparison(account_id, opts \\ []) do
    with {:ok, periods} <- list_periods(account_id, Keyword.put(opts, :limit, 13)) do
      ordered = Enum.reverse(periods)
      current = List.last(ordered)
      prior = if ordered == [], do: [], else: Enum.drop(ordered, -1)

      total_kwh =
        Enum.reduce(ordered, Decimal.new("0"), fn p, acc -> Decimal.add(acc, p.total_kwh) end)

      max_peak_kw =
        ordered
        |> Enum.map(& &1.peak_kw)
        |> Enum.reduce(Decimal.new("0"), fn kw, acc ->
          if Decimal.gt?(kw, acc), do: kw, else: acc
        end)

      {:ok,
       %{
         power_billing_account_id: account_id,
         current_period: current,
         prior_periods: prior,
         periods: ordered,
         total_kwh: total_kwh,
         max_peak_kw: max_peak_kw
       }}
    end
  end

  @doc "Fetches a power billing period by ID."
  @spec get_period(String.t(), keyword()) :: {:ok, PowerBillingPeriod.t()} | {:error, term()}
  def get_period(id, opts \\ []) do
    PowerBillingPeriod
    |> Ash.Query.for_read(:by_id, %{id: id})
    |> Ash.read_one(Support.ash_opts(opts))
    |> case do
      {:ok, nil} -> {:error, :not_found}
      {:ok, period} -> {:ok, period}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec existing_period(String.t(), DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, PowerBillingPeriod.t() | nil} | {:error, term()}
  def existing_period(account_id, period_start, period_end, opts) do
    PowerBillingPeriod
    |> Ash.Query.filter(
      power_billing_account_id == ^account_id and period_start == ^period_start and
        period_end == ^period_end
    )
    |> Ash.read_one(Support.ash_opts(opts))
  end
end

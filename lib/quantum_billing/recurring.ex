defmodule QuantumBilling.Recurring do
  @moduledoc """
  Recurring billing profiles.

  `enqueue_due_profiles/0` runs daily and queues one job per due profile, so
  one failure doesn't block the rest. Double billing is prevented by job
  uniqueness and by advancing `next_run_date` in the invoice transaction.
  Deleting moves a profile to the Bin, where it stops billing.
  """

  import Ecto.Query, warn: false

  require Logger

  alias QuantumBilling.Audit
  alias QuantumBilling.CustomFields
  alias QuantumBilling.InvoiceNotifier
  alias QuantumBilling.Invoices
  alias QuantumBilling.Paging
  alias QuantumBilling.Recurring.RecurringProfile
  alias QuantumBilling.Repo
  alias QuantumBilling.Workers.RecurringInvoiceWorker

  @default_per_page 10
  @max_per_page 200

  @doc "Lists profiles, soonest first. Unbounded; the page uses `page/1`."
  def list_profiles do
    Repo.all(
      from p in RecurringProfile.kept(), order_by: [asc: p.next_run_date], preload: [:client]
    )
  end

  @doc "One page of profiles, soonest first."
  def page(opts \\ []) do
    per_page = opts |> Keyword.get(:per_page, @default_per_page) |> clamp(1, @max_per_page)

    result =
      RecurringProfile.kept()
      |> status_where(Keyword.get(opts, :status))
      # The id breaks ties so paging is stable.
      |> Paging.page(&order_by(&1, [p], asc: p.next_run_date, asc: p.id),
        page: Keyword.get(opts, :page, 1),
        per_page: per_page
      )

    %{result | rows: Repo.preload(result.rows, :client)}
  end

  defp status_where(query, status) when status in [nil, "", "All Status"], do: query
  defp status_where(query, status), do: where(query, [p], p.status == ^status)

  defp clamp(value, minimum, maximum) when is_integer(value),
    do: value |> max(minimum) |> min(maximum)

  defp clamp(_value, minimum, _maximum), do: minimum

  @doc "Gets a profile by id, raising when it does not exist or is in the Bin."
  def get_profile!(id) do
    RecurringProfile.kept()
    |> Repo.get!(id)
    |> Repo.preload(:client)
  end

  @doc "Gets a profile by id, or `nil`. A profile in the Bin is `nil` here."
  def get_profile(id), do: fetch_by_id(RecurringProfile.kept(), id)

  @doc "Gets a profile that is in the Bin, or `nil`."
  def get_deleted_profile(id), do: fetch_by_id(RecurringProfile.binned(), id)

  @doc "Profiles in the Bin, most recently binned first; `limit:` bounds the rows."
  def list_deleted_profiles(opts \\ []) do
    from(p in RecurringProfile.binned(),
      order_by: [desc: p.deleted_at, desc: p.id],
      preload: [:client]
    )
    |> Paging.bounded(opts)
    |> Repo.all()
  end

  @doc "How many profiles are in the Bin."
  def count_deleted_profiles, do: Repo.aggregate(RecurringProfile.binned(), :count)

  defp fetch_by_id(query, id) do
    case Integer.parse(to_string(id)) do
      {int_id, ""} ->
        case Repo.get(query, int_id) do
          nil -> nil
          profile -> Repo.preload(profile, :client)
        end

      _not_an_id ->
        nil
    end
  end

  @doc """
  Builds a changeset for a recurring profile.
  """
  def change_profile(%RecurringProfile{} = profile \\ %RecurringProfile{}, attrs \\ %{}) do
    RecurringProfile.changeset(profile, attrs)
  end

  @doc """
  Creates a recurring profile.
  """
  def create_profile(attrs) do
    %RecurringProfile{}
    |> RecurringProfile.changeset(attrs)
    |> Repo.insert()
    |> Audit.record(:recurring_profile_created, "RecurringProfile", &audit_opts/1)
  end

  @doc """
  Updates a recurring profile. Pausing and resuming are logged as such; a
  save that changes nothing is not logged.
  """
  def update_profile(%RecurringProfile{} = profile, attrs) do
    changeset = RecurringProfile.changeset(profile, attrs)
    changes = Audit.changes(changeset, summarize: [:items_json])

    action =
      case changes do
        %{"status" => %{"to" => "Paused"}} when map_size(changes) == 1 ->
          :recurring_profile_paused

        %{"status" => %{"to" => "Active"}} when map_size(changes) == 1 ->
          :recurring_profile_resumed

        _other ->
          :recurring_profile_updated
      end

    changeset
    |> Repo.update()
    |> Audit.record(action, "RecurringProfile", fn updated ->
      if changes == %{}, do: :skip, else: [changes: changes] ++ audit_opts(updated)
    end)
  end

  @doc """
  Sets a profile's next run date, and its billing day from that date.

  The day is set even when the date is unchanged: saving the clamped
  28 February of a profile billed on the 31st moves it to the 28th, as the
  Change date dialog says.
  """
  def reschedule(%RecurringProfile{} = profile, next_run_date) do
    changeset = RecurringProfile.reschedule_changeset(profile, next_run_date)
    changes = Audit.changes(changeset)

    changeset
    |> Repo.update()
    |> Audit.record(:recurring_profile_updated, "RecurringProfile", fn updated ->
      if changes == %{}, do: :skip, else: [changes: changes] ++ audit_opts(updated)
    end)
  end

  @doc """
  Moves a profile to the Bin. It stops billing; its schedule is kept.

  `opts` may carry `:user_id` for the audit entry.
  """
  def delete_profile(%RecurringProfile{} = profile, opts \\ []) do
    profile
    |> RecurringProfile.bin_changeset()
    |> Repo.update()
    |> audited(:bin_recurring_profile, opts)
  end

  @doc "Restores a profile. If overdue, it bills once on the next sweep."
  def restore_profile(%RecurringProfile{} = profile, opts \\ []) do
    profile
    |> RecurringProfile.restore_changeset()
    |> Repo.update()
    |> audited(:restore_recurring_profile, opts)
  end

  @doc "Deletes a binned profile for good. Its invoices are untouched."
  def purge_profile(profile, opts \\ [])

  def purge_profile(%RecurringProfile{deleted_at: nil}, _opts), do: {:error, :not_in_bin}

  def purge_profile(%RecurringProfile{} = profile, opts) do
    profile
    |> Repo.delete()
    |> audited(:purge_recurring_profile, opts)
  end

  defp audited({:ok, profile} = result, action, opts) do
    Audit.log_event(
      action,
      "RecurringProfile",
      profile.id,
      [user_id: Keyword.get(opts, :user_id)] ++ audit_opts(profile)
    )

    result
  end

  defp audited({:error, _changeset} = result, _action, _opts), do: result

  defp audit_opts(%RecurringProfile{} = profile),
    do: [label: profile.title, details: %{title: profile.title, frequency: profile.frequency}]

  @doc "Profiles due to bill on `date`. Profiles of binned clients are skipped."
  def due_profiles(date \\ Date.utc_today()) do
    Repo.all(
      from p in RecurringProfile.kept(),
        left_join: c in assoc(p, :client),
        where: p.status == "Active" and p.next_run_date <= ^date,
        where: is_nil(c.deleted_at),
        order_by: [asc: p.next_run_date, asc: p.id],
        preload: [:client]
    )
  end

  @doc "Queues one billing job per due profile and returns the count."
  def enqueue_due_profiles(date \\ Date.utc_today()) do
    date
    |> due_profiles()
    |> Enum.reduce(0, fn profile, queued ->
      case %{"profile_id" => profile.id} |> RecurringInvoiceWorker.new() |> Oban.insert() do
        # Already queued by an earlier sweep.
        {:ok, %Oban.Job{conflict?: true}} ->
          queued

        {:ok, _job} ->
          queued + 1

        {:error, reason} ->
          Logger.error("[Recurring] could not queue profile #{profile.id}: #{inspect(reason)}")

          queued
      end
    end)
  end

  @doc "Bills every due profile inline. For consoles and tests."
  def process_due_profiles(date \\ Date.utc_today()) do
    date
    |> due_profiles()
    |> Enum.map(&process_profile(&1, date))
  end

  @doc """
  Issues a profile's invoice and advances its schedule: `{:ok, inv}`, `{:skip, reason}` or `{:error, reason}`.
  """
  def process_profile(%RecurringProfile{} = profile, today \\ Date.utc_today()) do
    # Re-read under the lock so two runs cannot bill the same cycle or
    # advance a stale schedule after someone edits the date.
    result =
      Repo.transact(fn ->
        with {:ok, current} <- lock_due_profile(profile, today),
             {:ok, invoice} <-
               Invoices.create_invoice(invoice_attrs(current, current.client, today)),
             {:ok, _saved} <- advance_profile(current) do
          {:ok, {current, invoice}}
        end
      end)

    case result do
      {:ok, {current, invoice}} ->
        maybe_queue_email(current, current.client, invoice)
        {:ok, invoice}

      {:error, {:skip, reason}} ->
        {:skip, reason}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp lock_due_profile(%RecurringProfile{id: id, next_run_date: scheduled}, today) do
    profile =
      Repo.one(
        from p in RecurringProfile,
          where: p.id == ^id,
          lock: "FOR UPDATE",
          preload: [:client]
      )

    cond do
      is_nil(profile) or not is_nil(profile.deleted_at) -> {:error, {:skip, :deleted}}
      profile.status != "Active" -> {:error, {:skip, :not_active}}
      is_nil(profile.next_run_date) -> {:error, {:skip, :no_schedule}}
      Date.after?(profile.next_run_date, today) -> {:error, {:skip, :not_due}}
      profile.next_run_date != scheduled -> {:error, {:skip, :schedule_changed}}
      is_nil(profile.client) -> {:error, {:skip, :client_missing}}
      not is_nil(profile.client.deleted_at) -> {:error, {:skip, :client_deleted}}
      true -> {:ok, profile}
    end
  end

  defp advance_profile(profile) do
    next = advance_date(profile.next_run_date, profile.frequency, profile.billing_day)
    profile |> Ecto.Changeset.change(next_run_date: next) |> Repo.update()
  end

  # Queued, not sent: a mail failure must not roll back the billing.
  defp maybe_queue_email(%RecurringProfile{auto_send_email: true}, client, invoice) do
    if is_binary(client.email) and String.trim(client.email) != "" do
      case InvoiceNotifier.deliver_invoice_pdf_async(client.email, invoice) do
        {:ok, _delivery} ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "[Recurring] invoice #{invoice.invoice_number} could not be queued for " <>
              "email: #{inspect(reason)}"
          )
      end
    end
  end

  defp maybe_queue_email(_profile, _client, _invoice), do: :ok

  defp invoice_attrs(%RecurringProfile{} = profile, client, today) do
    %{
      client_id: client.id,
      client_name: client.name,
      client_gstin: client.gstin,
      client_email: client.email,
      client_state: client.billing_state,
      client_billing_address: billing_address(client),
      client_city: client.billing_city,
      client_pincode: client.billing_pin,
      place_of_supply: client.billing_state,
      invoice_date: today,
      due_date: Date.add(today, client.payment_terms_days || 30),
      remarks: "Generated automatically from recurring profile: #{profile.title}",
      items: items(profile),
      custom_fields: carried_fields(profile),
      custom_fields_system: true
    }
  end

  # Profile values go to the invoice fields with the same key and type.
  defp carried_fields(%RecurringProfile{custom_fields: values}) when values in [nil, %{}], do: %{}

  defp carried_fields(%RecurringProfile{custom_fields: values}) do
    CustomFields.carry_over(
      values,
      CustomFields.active_definitions("recurring_profile"),
      CustomFields.active_definitions("invoice"),
      QuantumBilling.Settings.currency_code()
    )
  end

  defp billing_address(client) do
    [client.billing_line1, client.billing_line2, client.billing_city, client.billing_state]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(", ")
    |> then(fn address ->
      case client.billing_pin do
        pin when is_binary(pin) and pin != "" -> address <> " - " <> pin
        _no_pin -> address
      end
    end)
  end

  # A profile with no items bills a single line for its title.
  defp items(%RecurringProfile{items_json: json, title: title}) do
    case Jason.decode(json || "[]") do
      {:ok, [_ | _] = parsed} ->
        parsed

      _empty_or_invalid ->
        [
          %{
            "description" => title,
            "hsn_sac" => "998314",
            "quantity" => 1,
            "unit" => "Nos",
            "rate" => 10_000,
            "tax_rate" => 18,
            "position" => 1
          }
        ]
    end
  end

  @doc "Steps from a date by calendar months, using its day if no billing day is supplied."
  def advance_date(%Date{} = date, frequency), do: advance_date(date, frequency, date.day)

  @doc "Steps the schedule by calendar months, clamping the intended billing day for short months."
  def advance_date(%Date{} = date, "Quarterly", billing_day), do: add_months(date, 3, billing_day)
  def advance_date(%Date{} = date, "Annually", billing_day), do: add_months(date, 12, billing_day)
  def advance_date(%Date{} = date, _monthly, billing_day), do: add_months(date, 1, billing_day)

  defp add_months(%Date{} = date, months, billing_day) do
    total = date.year * 12 + (date.month - 1) + months
    year = div(total, 12)
    month = rem(total, 12) + 1
    day = min(billing_day, Date.days_in_month(%Date{date | year: year, month: month, day: 1}))

    Date.new!(year, month, day)
  end
end

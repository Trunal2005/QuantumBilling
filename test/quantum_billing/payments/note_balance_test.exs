defmodule QuantumBilling.Payments.NoteBalanceTest do
  use QuantumBilling.DataCase, async: false

  alias QuantumBilling.Clients.Client
  alias QuantumBilling.CreditNotes
  alias QuantumBilling.Invoices
  alias QuantumBilling.Payments
  alias QuantumBilling.Payments.QRCode
  alias QuantumBilling.Settings

  setup do
    {:ok, _} =
      Settings.update_section(
        Settings.ensure_organization(),
        %{"state" => "Maharashtra (27)", "company_name" => "Example Supplies"},
        :general
      )

    :ok
  end

  defp invoice(items, attrs) do
    params = %{
      "invoice_date" => "2026-11-12",
      "client_name" => "Example Buyer",
      "place_of_supply" => "Maharashtra (27)",
      "items" => items
    }

    {:ok, invoice} = Invoices.create_invoice(Map.merge(params, attrs))
    invoice
  end

  defp bolts(unit, quantity, rate) do
    %{
      "description" => "Bolts",
      "hsn_sac" => "731815",
      "unit" => unit,
      "quantity" => quantity,
      "rate" => rate,
      "tax_rate" => "18"
    }
  end

  test "payment requests use the amount owed after a partial credit note" do
    {:ok, _} =
      Settings.update_section(
        Settings.get_organization(),
        %{
          "upi_vpa" => "example@bank",
          "razorpay_key_id" => "rzp_test_local_only",
          "razorpay_key_secret" => "local-stub-only"
        },
        :integrations,
        scope: QuantumBilling.AccountsFixtures.owner_scope_fixture()
      )

    client = Repo.insert!(%Client{name: "Example Buyer"})

    invoice =
      invoice(%{"0" => bolts("Pcs", "1", "1000")}, %{"client_id" => client.id})

    assert invoice.grand_total == 118_000

    assert {:ok, _} =
             CreditNotes.create_credit_note_for_invoice(invoice, %{"grand_total" => "236"})

    assert QuantumBilling.Clients.outstanding(client) == 94_400

    original_options = Req.default_options()
    Req.default_options(Keyword.put(original_options, :plug, {Req.Test, __MODULE__}))
    on_exit(fn -> Req.default_options(original_options) end)
    receiver = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(receiver, {:gateway_request, Jason.decode!(body)})
      Req.Test.json(conn, %{"id" => "plink_local", "short_url" => "https://rzp.io/i/local"})
    end)

    assert {:ok, _updated} = Payments.generate_payment_link(invoice)
    assert_received {:gateway_request, gateway_request}

    assert {:ok, upi} = QRCode.upi_uri(invoice)

    upi_amount =
      upi |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("am")

    assert gateway_request["amount"] == 94_400
    assert upi_amount == "944.00"

    second = invoice(%{"0" => bolts("Pcs", "1", "1000")}, %{"client_id" => client.id})

    assert {:error, :partial_payment} =
             Payments.record_payment(invoice, "local-settlement", 94_399)

    assert {:ok, %{status: "Paid", settled_amount: 94_400, grand_total: 118_000}} =
             Payments.record_payment(invoice, "local-settlement", 94_400)

    assert QuantumBilling.Clients.outstanding(client) == second.grand_total

    assert {:ok, _note} =
             CreditNotes.create_credit_note_for_invoice(invoice, %{"grand_total" => "118"})

    assert QuantumBilling.Clients.outstanding(client) == second.grand_total - 11_800
  end

  test "reconciles a gateway payment for the balance after a debit note" do
    client = Repo.insert!(%Client{name: "Example Buyer"})
    sale = invoice(%{"0" => bolts("Pcs", "1", "1000")}, %{"client_id" => client.id})

    assert {:ok, _note} =
             CreditNotes.create_credit_note_for_invoice(sale, %{
               "note_type" => "Debit",
               "grand_total" => "236"
             })

    assert {:ok, linked} = Payments.generate_payment_link(sale)
    assert linked.razorpay_payment_link_amount == 141_600
    assert {:ok, %{razorpay_payment_link_id: link_id}} = Payments.generate_payment_link(sale)
    assert link_id == linked.razorpay_payment_link_id

    assert {:error, :amount_mismatch} =
             Payments.process_razorpay_webhook(payment_event(linked, 118_000))

    assert {:ok, %{status: "Paid", settled_amount: 141_600, grand_total: 118_000} = paid} =
             Payments.process_razorpay_webhook(payment_event(linked, 141_600))

    assert {:ok, %{settled_amount: 141_600}} =
             Payments.process_razorpay_webhook(payment_event(linked, 141_600))

    assert paid.razorpay_payment_id == "pay_local"
    assert QuantumBilling.Clients.outstanding(client) == 0
  end

  test "refuses to reuse a legacy link when its invoice balance changes" do
    client = Repo.insert!(%Client{name: "Example Buyer"})
    sale = invoice(%{"0" => bolts("Pcs", "1", "1000")}, %{"client_id" => client.id})

    linked =
      sale
      |> Ecto.Changeset.change(
        razorpay_payment_link_id: "plink_legacy",
        razorpay_payment_url: "https://rzp.io/i/legacy"
      )
      |> Repo.update!()

    assert {:ok, _note} =
             CreditNotes.create_credit_note_for_invoice(sale, %{"grand_total" => "10"})

    assert {:error, :stale_payment_link} = Payments.generate_payment_link(sale)

    assert {:error, :stale_payment_link} =
             Payments.process_razorpay_webhook(payment_event(linked, 118_000))

    assert Repo.reload!(sale).status == "Draft"
  end

  defp payment_event(invoice, amount) do
    %{
      "event" => "payment_link.paid",
      "payload" => %{
        "payment_link" => %{
          "entity" => %{
            "id" => invoice.razorpay_payment_link_id,
            "reference_id" => invoice.invoice_number,
            "amount_paid" => amount,
            "currency" => "INR"
          }
        },
        "payment" => %{"entity" => %{"id" => "pay_local"}}
      }
    }
  end
end

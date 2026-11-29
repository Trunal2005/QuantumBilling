defmodule QuantumBilling.GSTParityTest do
  use ExUnit.Case, async: true

  alias QuantumBilling.Tax.GST

  test "odd paisa intra-state tax has equal heads and preserves the total" do
    totals = GST.totals([%{quantity: 1, rate: 55_561, tax_rate: 18}], true)

    assert totals.cgst_amount == totals.sgst_amount
    assert totals.grand_total == 65_600

    assert totals.taxable_value + totals.cgst_amount + totals.sgst_amount + totals.round_off ==
             totals.grand_total
  end

  test "inter-state tax stays in IGST" do
    totals = GST.totals([%{quantity: 1, rate: 55_561, tax_rate: 18}], false)

    assert totals.cgst_amount == 0
    assert totals.sgst_amount == 0
    assert totals.igst_amount == 10_001
  end

  test "unrounded and reverse-charge totals use the same line tax" do
    items = [%{quantity: 1, rate: 55_561, tax_rate: 18}]
    totals = QuantumBilling.Tax.totals(items, %{round_to_whole_units: false, intra_state?: true})
    assert totals.grand_total == 65_561
    assert totals.round_off == 0
    rc = QuantumBilling.Tax.totals(items, %{reverse_charge: true, intra_state?: true})
    assert rc.rc_cgst_amount == 5_000
    assert rc.rc_sgst_amount == 5_000
  end

  test "historical invoice line allocations preserve unequal stored heads" do
    invoice = %QuantumBilling.Invoices.Invoice{
      items: [%QuantumBilling.Invoices.InvoiceItem{quantity: 1, rate: 55_561, tax_rate: 18}],
      cgst_amount: 5_000,
      sgst_amount: 5_001
    }

    assert GST.invoice_line_heads(invoice, true) == [{5_000, 5_001, 0}]
  end
end

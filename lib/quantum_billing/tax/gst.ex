defmodule QuantumBilling.Tax.GST do
  @moduledoc """
  India GST totals: CGST and SGST within the company's state, IGST otherwise.
  Each line carries a whole-percent slab (`InvoiceItem.tax_rate`).
  """

  alias QuantumBilling.Invoices.InvoiceItem
  alias QuantumBilling.Money

  @doc "GST heads computed independently at half the rate for intra-state supplies."
  def line_heads(item, true) do
    half = Money.tax_bp(InvoiceItem.amount(item), (item.tax_rate || 0) * 50)
    {half, half, 0}
  end

  def line_heads(item, false), do: {0, 0, InvoiceItem.tax(item)}

  @doc "Allocates the stored invoice heads to its lines, preserving historical documents."
  def invoice_line_heads(invoice, intra_state?) do
    heads = Enum.map(invoice.items, &line_heads(&1, intra_state?))

    totals =
      Enum.reduce(heads, {0, 0, 0}, fn {c, s, i}, {ac, as, ai} -> {ac + c, as + s, ai + i} end)

    {c, s, i} = totals
    dc = (invoice.cgst_amount || 0) + (invoice.rc_cgst_amount || 0) - c
    ds = (invoice.sgst_amount || 0) + (invoice.rc_sgst_amount || 0) - s
    di = (invoice.igst_amount || 0) + (invoice.rc_igst_amount || 0) - i

    if heads == [],
      do: [],
      else: List.update_at(heads, -1, fn {c, s, i} -> {c + dc, s + ds, i + di} end)
  end

  @doc "The totals for `items`; `intra_state?` picks CGST/SGST or IGST."
  def totals(items, intra_state?) do
    items = Enum.reject(items, &is_nil/1)

    taxable_value = Enum.reduce(items, 0, &(InvoiceItem.amount(&1) + &2))

    total_quantity =
      Enum.reduce(items, Decimal.new(0), &Decimal.add(Money.quantity(&1.quantity) || 0, &2))

    {cgst, sgst, igst} =
      Enum.reduce(items, {0, 0, 0}, fn item, {c, s, i} ->
        {lc, ls, li} = line_heads(item, intra_state?)
        {c + lc, s + ls, i + li}
      end)

    # No cess rate is entered yet, so this is always zero.
    cess = 0

    # The total is billed in whole rupees; the difference is printed, not lost.
    {grand_total, _} = Money.round_to_rupee(taxable_value + cgst + sgst + igst + cess)
    round_off = grand_total - taxable_value - cgst - sgst - igst - cess

    %{
      total_items: length(items),
      total_quantity: total_quantity,
      taxable_value: taxable_value,
      cgst_amount: cgst,
      sgst_amount: sgst,
      igst_amount: igst,
      cess_amount: cess,
      round_off: round_off,
      grand_total: grand_total
    }
  end
end

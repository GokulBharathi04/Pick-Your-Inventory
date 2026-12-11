-- Partial receipts (design: docs/superpowers/specs/2026-12-10-partial-receipts-design.md)
-- Vendors often send an order in several dispatches. A receipt against an order now leaves
-- whatever has not come on order for a later delivery: lines not delivered, the balance of
-- lines that came short, and quantities rejected at the door. This reverses the 25 Nov rule
-- that a delivery completes the order.
--   1. goods_receipts.is_partial: each receipt against an order is labelled partial or completing
--   2. post_goods_receipt: p_keep_open becomes p_final_delivery; only a final delivery closes short
--   3. close_purchase_order: also closes an approved order that already has a receipt
--   4. refresh_purchase_order_status: a closed order stays closed when a receipt is voided

-- ---------------------------------------------------------------------------
-- 1. Partial label
-- ---------------------------------------------------------------------------
alter table public.goods_receipts add column is_partial boolean;

comment on column public.goods_receipts.is_partial is
  'Against an order: true if the order still had something open after this receipt, false if it completed or closed it. Null for receipts without an order.';

-- ---------------------------------------------------------------------------
-- 2. Receipts leave the rest on order unless marked as the final delivery
-- ---------------------------------------------------------------------------
drop function public.post_goods_receipt(uuid, uuid, uuid, jsonb, uuid, text, date, text, timestamptz, boolean);

create function public.post_goods_receipt(
  p_outlet_id         uuid,
  p_vendor_id         uuid,
  p_location_id       uuid,
  p_lines             jsonb,
  p_purchase_order_id uuid default null,
  p_invoice_no        text default null,
  p_invoice_date      date default null,
  p_note              text default null,
  p_received_at       timestamptz default null,
  p_final_delivery    boolean default false)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_org     uuid;
  v_po      public.purchase_orders;
  v_pol     public.purchase_order_lines;
  v_id      uuid;
  v_grn     text;
  v_e       jsonb;
  v_item    public.items;
  v_pack    uuid;
  v_unit    text;
  v_u       public.units;
  v_pu      public.units;
  v_rate    numeric;
  v_gst     numeric;
  v_bpu     numeric;
  v_qty     numeric;
  v_in_base numeric;
  v_pieces  numeric;
  v_wt_unit text;
  v_vrate   numeric;
  v_vbase   text;
  v_vfactor numeric;
  v_credit  numeric;
  v_status  text;
  v_line_id uuid;
  v_acc     numeric;
  v_rej     numeric;
  v_reason  text;
  v_at      timestamptz := coalesce(p_received_at, now());
begin
  v_org := private.require_outlet_permission(p_outlet_id, 'purchase.receive');

  if not exists (select 1 from public.storage_locations l
                 where l.id = p_location_id and l.outlet_id = p_outlet_id and l.is_active and l.receives_goods) then
    raise exception 'Receive into an active location of this outlet that receives goods' using errcode = '22023';
  end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'Add at least one item' using errcode = '22023';
  end if;

  if p_purchase_order_id is not null then
    select * into v_po from public.purchase_orders where id = p_purchase_order_id for update;
    if not found or v_po.outlet_id <> p_outlet_id then
      raise exception 'Purchase order not found' using errcode = 'P0002';
    end if;
    if v_po.status not in ('approved', 'partially_received') then
      raise exception 'Goods can be received only against an approved order; this one is %',
        replace(v_po.status, '_', ' ') using errcode = '55000';
    end if;
    if v_po.vendor_id <> p_vendor_id then
      raise exception 'This order is from a different vendor' using errcode = '22023';
    end if;
  elsif not exists (select 1 from public.vendors v where v.id = p_vendor_id and v.organisation_id = v_org) then
    raise exception 'Choose a vendor' using errcode = '22023';
  end if;

  v_grn := private.next_doc_no(p_outlet_id, 'grn', 'GRN');
  insert into public.goods_receipts (
    organisation_id, outlet_id, vendor_id, purchase_order_id, grn_no, location_id,
    invoice_no, invoice_date, received_at, note, received_by)
  values (
    v_org, p_outlet_id, p_vendor_id, p_purchase_order_id, v_grn, p_location_id,
    nullif(trim(p_invoice_no), ''), p_invoice_date, v_at, nullif(trim(p_note), ''), auth.uid())
  returning id into v_id;

  for v_e in select * from jsonb_array_elements(p_lines) loop
    v_acc := coalesce(nullif(v_e ->> 'quantity', '')::numeric, nullif(v_e ->> 'weight', '')::numeric, 0);
    v_rej := coalesce(nullif(v_e ->> 'rejected_quantity', '')::numeric, 0);
    v_reason := nullif(trim(v_e ->> 'reject_reason'), '');
    if v_acc < 0 or v_rej < 0 then
      raise exception 'Quantities cannot be negative' using errcode = '22023';
    end if;
    if v_acc = 0 and v_rej = 0 then
      continue;  -- lines left at zero were not delivered
    end if;
    if v_rej > 0 and v_reason is null then
      raise exception 'Give a reason for the rejected goods' using errcode = '22023';
    end if;

    v_pol := null;
    if nullif(v_e ->> 'purchase_order_line_id', '') is not null then
      if p_purchase_order_id is null then
        raise exception 'A line refers to an order, but no order was chosen' using errcode = '22023';
      end if;
      select * into v_pol from public.purchase_order_lines
      where id = (v_e ->> 'purchase_order_line_id')::uuid and purchase_order_id = p_purchase_order_id
      for update;
      if not found then
        raise exception 'A line does not belong to this order' using errcode = '22023';
      end if;
      v_item := private.require_item(v_org, v_pol.item_id);
      v_pack := coalesce(nullif(v_e ->> 'pack_size_id', '')::uuid, case when v_e ? 'unit' then null else v_pol.pack_size_id end);
      v_unit := case when v_pack is null then coalesce(nullif(v_e ->> 'unit', ''), v_pol.unit, v_item.stock_unit) end;
    else
      if nullif(v_e ->> 'item_id', '') is null then
        raise exception 'Every line needs an item' using errcode = '22023';
      end if;
      v_item := private.require_item(v_org, (v_e ->> 'item_id')::uuid);
      v_pack := nullif(v_e ->> 'pack_size_id', '')::uuid;
      v_unit := case when v_pack is null then coalesce(nullif(v_e ->> 'unit', ''), v_item.stock_unit) end;
    end if;

    v_pieces := null;
    if v_item.variable_weight then
      -- Pieces and the weight that arrived; priced per piece or per weight.
      v_pieces  := nullif(v_e ->> 'pieces', '')::numeric;
      v_wt_unit := coalesce(nullif(v_e ->> 'weight_unit', ''), v_item.stock_unit);
      if v_acc = 0 then
        v_pieces := null;  -- all rejected: no pieces or weight to record
      elsif v_pieces is null or v_pieces <= 0 or coalesce(nullif(v_e ->> 'weight', '')::numeric, 0) <= 0 then
        raise exception '%: enter how many pieces arrived and what they weighed', v_item.name using errcode = '22023';
      end if;
      if (select u.base_code from public.units u where u.code = v_wt_unit) is distinct from v_item.base_unit then
        raise exception '%: enter the weight in % or a unit like it', v_item.name, v_item.stock_unit using errcode = '22023';
      end if;
      if v_pack is not null then
        raise exception '%: its weight varies, so receive it by the piece or by weight, not in packs', v_item.name using errcode = '22023';
      end if;
      select * into v_u from public.units u where u.code = v_unit;
      if v_acc = 0 then
        if v_u.code is null then
          raise exception '%: price it per piece or per weight', v_item.name using errcode = '22023';
        end if;
        v_qty := 0;
        v_in_base := 0;
        v_bpu := v_u.factor_to_base;
      else
        v_in_base := private.to_base_qty(v_item.id, (v_e ->> 'weight')::numeric, v_wt_unit);
      end if;
      if v_acc = 0 then
        null;
      elsif v_u.base_code = v_item.base_unit then
        v_qty := round(v_in_base / v_u.factor_to_base, 6);
        v_bpu := v_u.factor_to_base;
      elsif v_u.base_code = v_item.alt_unit then
        v_qty := round(v_pieces / v_u.factor_to_base, 6);
        v_bpu := v_in_base / v_qty;   -- the actual weight of one piece (or dozen)
      else
        raise exception '%: price it per piece or per weight', v_item.name using errcode = '22023';
      end if;
    else
      v_qty := v_acc;
      v_bpu := private.base_per_purchase_unit(v_item.id, v_pack, v_unit);
      v_in_base := round(v_qty * v_bpu, 6);
    end if;

    -- The ordered price, in the unit the bill is priced in.
    select * into v_pu from public.units u where u.code = v_pol.unit;
    v_rate := nullif(v_e ->> 'rate', '')::numeric;
    if v_rate is null and v_acc = 0 and v_item.variable_weight then
      v_rate := case when v_pol.id is not null and v_pu.code is not distinct from v_unit then v_pol.rate else 0 end;
    end if;
    if v_rate is null and v_pol.id is not null then
      if v_item.variable_weight and v_pu.base_code = v_item.alt_unit then
        -- ordered by the piece: the bill is pieces × the piece price
        v_rate := round(v_pol.rate / v_pu.factor_to_base * v_pieces / v_qty, 2);
      else
        v_rate := round(v_pol.rate_per_base * v_bpu, 2);
      end if;
    end if;
    if v_rate is null and v_item.variable_weight then
      -- the vendor's price per piece or per weight, whichever they have
      select vi.rate, u.base_code, u.factor_to_base into v_vrate, v_vbase, v_vfactor
      from public.vendor_items vi join public.units u on u.code = vi.price_unit
      where vi.vendor_id = p_vendor_id and vi.item_id = v_item.id and vi.valid_to is null
      order by (vi.price_unit = v_unit) desc, vi.valid_from desc
      limit 1;
      if v_vrate is not null then
        v_rate := round(v_vrate * case when v_vbase = v_item.base_unit then v_in_base else v_pieces end
                        / v_vfactor / v_qty, 2);
      end if;
    elsif v_rate is null then
      v_rate := private.vendor_rate(p_vendor_id, v_item.id, v_pack, v_unit);
    end if;
    if v_rate is null then
      raise exception '%: enter the rate on the bill (this vendor has no price for it)', v_item.name using errcode = '22023';
    end if;
    v_gst := coalesce(nullif(v_e ->> 'gst_rate', '')::numeric, v_pol.gst_rate, v_item.gst_rate);

    v_credit := null;
    if v_pol.id is not null and v_acc > 0 then
      v_credit := case when v_item.variable_weight and v_pu.base_code = v_item.alt_unit
                       then round(v_pieces / v_pu.factor_to_base * v_pol.base_per_unit, 6)
                       else v_in_base end;
      update public.purchase_order_lines
      set received_in_base = received_in_base + v_credit
      where id = v_pol.id;
    end if;

    insert into public.goods_receipt_lines (
      organisation_id, outlet_id, receipt_id, purchase_order_line_id, item_id, pack_size_id, unit,
      base_per_unit, quantity, rate, gst_rate, pieces, credited_in_base, note,
      rejected_quantity, reject_reason, batch_no, expiry_date)
    values (
      v_org, p_outlet_id, v_id, v_pol.id, v_item.id, v_pack, v_unit,
      v_bpu, v_qty, v_rate, v_gst, v_pieces, v_credit, nullif(trim(v_e ->> 'note'), ''),
      v_rej, case when v_rej > 0 then v_reason end, nullif(trim(v_e ->> 'batch_no'), ''),
      nullif(v_e ->> 'expiry_date', '')::date)
    returning id into v_line_id;

    if v_in_base > 0 then
      perform private.add_ledger_entry(
        v_org, p_outlet_id, p_location_id, v_item.id, 'receipt',
        v_in_base, round(v_rate / v_bpu, 6),
        'goods_receipt', v_id, v_line_id, v_at, null);
    end if;
  end loop;

  if not exists (select 1 from public.goods_receipt_lines where receipt_id = v_id) then
    raise exception 'Enter the quantity received or rejected for at least one item' using errcode = '22023';
  end if;

  update public.goods_receipts g
  set total_amount = t.amount, tax_amount = t.tax
  from (select coalesce(sum(l.amount), 0) as amount,
               coalesce(round(sum(l.amount * coalesce(l.gst_rate, 0) / 100), 2), 0) as tax
        from public.goods_receipt_lines l where l.receipt_id = v_id) t
  where g.id = v_id;

  if p_purchase_order_id is not null then
    v_status := private.refresh_purchase_order_status(p_purchase_order_id);
    -- Whatever has not come stays on order for a later delivery. Only a receipt marked as the
    -- final delivery closes a short order, and only if it touched an order line (a receipt of
    -- extra items only leaves the order as it was).
    if v_status in ('approved', 'partially_received') and coalesce(p_final_delivery, false)
       and exists (select 1 from public.goods_receipt_lines l
                   where l.receipt_id = v_id and l.purchase_order_line_id is not null) then
      update public.purchase_orders
      set status = 'closed', closed_by = auth.uid(), closed_at = now(),
          close_reason = 'Delivered short (' || v_grn || ')'
      where id = p_purchase_order_id;
      v_status := 'closed';
    end if;
    -- Partial if anything is still open on the order after this receipt.
    update public.goods_receipts
    set is_partial = v_status in ('approved', 'partially_received')
    where id = v_id;
  end if;

  return v_id;
end;
$$;


revoke all on function public.post_goods_receipt(uuid, uuid, uuid, jsonb, uuid, text, date, text, timestamptz, boolean) from public, anon;
grant execute on function public.post_goods_receipt(uuid, uuid, uuid, jsonb, uuid, text, date, text, timestamptz, boolean) to authenticated;

-- ---------------------------------------------------------------------------
-- 3. Close short: also an approved order with a receipt (for example, everything rejected)
-- ---------------------------------------------------------------------------
create or replace function public.close_purchase_order(p_purchase_order_id uuid, p_reason text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v public.purchase_orders;
begin
  select * into v from public.purchase_orders where id = p_purchase_order_id for update;
  if not found then
    raise exception 'Purchase order not found' using errcode = 'P0002';
  end if;
  perform private.require_outlet_permission(v.outlet_id, 'purchase.approve');
  if not (v.status = 'partially_received'
          or (v.status = 'approved'
              and exists (select 1 from public.goods_receipts g
                          where g.purchase_order_id = v.id and g.voided_at is null))) then
    raise exception 'Only an order with something received can be closed short' using errcode = '55000';
  end if;
  if coalesce(trim(p_reason), '') = '' then
    raise exception 'Give a reason for closing short' using errcode = '22023';
  end if;
  update public.purchase_orders
  set status = 'closed', closed_by = auth.uid(), closed_at = now(), close_reason = trim(p_reason)
  where id = v.id;
end;
$$;

-- ---------------------------------------------------------------------------
-- 4. A close short stands when a receipt is voided later
-- ---------------------------------------------------------------------------
-- A closed order used to drop back to approved once nothing on it counted as received, which
-- silently undid a manager's close short (now possible on an order where everything was rejected).
-- It stays closed now. void_goods_receipt still reopens the order when the receipt being voided is
-- the one that closed it ('Delivered short (GRN-…)'), before it calls this.
create or replace function private.refresh_purchase_order_status(p_purchase_order_id uuid)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_status text;
  v_new text;
  v_any boolean;
  v_all boolean;
begin
  select status into v_status from public.purchase_orders where id = p_purchase_order_id;
  if v_status not in ('approved', 'partially_received', 'received', 'closed') then
    return v_status;
  end if;

  select coalesce(bool_or(l.received_in_base > 0), false),
         coalesce(bool_and(l.received_in_base >= l.quantity_in_base), false)
  into v_any, v_all
  from public.purchase_order_lines l where l.purchase_order_id = p_purchase_order_id;

  v_new := case
    when v_all then 'received'
    when v_status = 'closed' then 'closed'
    when v_any then 'partially_received'
    else 'approved' end;

  if v_new <> v_status then
    update public.purchase_orders
    set status = v_new,
        closed_at    = case when v_new = 'closed' then closed_at end,
        closed_by    = case when v_new = 'closed' then closed_by end,
        close_reason = case when v_new = 'closed' then close_reason end
    where id = p_purchase_order_id;
  end if;
  return v_new;
end;
$$;

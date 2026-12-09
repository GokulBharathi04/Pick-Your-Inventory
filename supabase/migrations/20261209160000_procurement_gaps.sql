-- Procurement gaps (design: docs/superpowers/specs/2026-12-09-procurement-gaps-design.md)
-- One migration, built in sections:
--   1. Receipts: rejections, batch and expiry, sign-off, delivery note photo
--   2. Returns to vendor: vendor_returns and lines, post/void functions
--   3. Orders: auto-approve limit, sent and acknowledged columns

-- ---------------------------------------------------------------------------
-- 1. Receipts: rejections, batch and expiry, sign-off, photo
-- ---------------------------------------------------------------------------
alter table public.goods_receipt_lines
  add column rejected_quantity numeric not null default 0 check (rejected_quantity >= 0),
  add column reject_reason     text,
  add column batch_no          text,
  add column expiry_date       date;

-- A line may now hold nothing accepted, if something was rejected.
alter table public.goods_receipt_lines drop constraint goods_receipt_lines_quantity_check;
alter table public.goods_receipt_lines
  add constraint goods_receipt_lines_quantity_check check (quantity >= 0),
  add constraint goods_receipt_lines_has_quantity check (quantity > 0 or rejected_quantity > 0),
  add constraint goods_receipt_lines_reject_reason check (rejected_quantity = 0 or reject_reason is not null);

comment on column public.goods_receipt_lines.rejected_quantity is 'Goods turned away at the door, in the same unit as quantity. They never reach stock or the order.';
comment on column public.goods_receipt_lines.reject_reason is 'Why goods were rejected. Required when rejected_quantity is above 0.';
comment on column public.goods_receipt_lines.batch_no is 'Supplier batch or lot number, for items that track expiry.';
comment on column public.goods_receipt_lines.expiry_date is 'Best-before or expiry date of this delivery.';

alter table public.goods_receipts
  add column photo_path      text,
  add column signed_off_by   uuid references auth.users (id) on delete set null,
  add column signed_off_at   timestamptz,
  add column sign_off_note   text;

comment on column public.goods_receipts.photo_path is 'Delivery note photo in the documents bucket: <organisation_id>/<outlet_id>/goods-receipts/<file>.';
comment on column public.goods_receipts.signed_off_at is 'When a manager checked a purchase made without an order. Set by sign_off_goods_receipt.';

-- p_lines also takes, per line: "rejected_quantity" (same unit as the quantity),
-- "reject_reason" (required when something is rejected), "batch_no" and
-- "expiry_date". Only what was accepted goes into stock and counts against the
-- order. A line with nothing accepted and something rejected is recorded with
-- no stock movement; for an item whose weight varies it needs no pieces or weight.
create or replace function public.post_goods_receipt(
  p_outlet_id         uuid,
  p_vendor_id         uuid,
  p_location_id       uuid,
  p_lines             jsonb,
  p_purchase_order_id uuid default null,
  p_invoice_no        text default null,
  p_invoice_date      date default null,
  p_note              text default null,
  p_received_at       timestamptz default null,
  p_keep_open         boolean default false)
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
    -- A delivery that leaves the order short closes it, including one where everything was
    -- rejected, unless the receiver keeps the rest on order. A receipt that touches no order
    -- line (extra items only) leaves the order as it was.
    if v_status in ('approved', 'partially_received') and not coalesce(p_keep_open, false)
       and exists (select 1 from public.goods_receipt_lines l
                   where l.receipt_id = v_id and l.purchase_order_line_id is not null) then
      update public.purchase_orders
      set status = 'closed', closed_by = auth.uid(), closed_at = now(),
          close_reason = 'Delivered short (' || v_grn || ')'
      where id = p_purchase_order_id;
    end if;
  end if;

  return v_id;
end;
$$;

-- Sign-off: a manager checks a purchase that was made without an order.
create function public.sign_off_goods_receipt(p_receipt_id uuid, p_note text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v public.goods_receipts;
begin
  select * into v from public.goods_receipts where id = p_receipt_id for update;
  if not found then
    raise exception 'Goods receipt not found' using errcode = 'P0002';
  end if;
  perform private.require_outlet_permission(v.outlet_id, 'purchase.approve');
  if v.purchase_order_id is not null then
    raise exception 'Only a purchase made without an order needs sign-off' using errcode = '22023';
  end if;
  if v.voided_at is not null then
    raise exception 'This receipt is void' using errcode = '55000';
  end if;
  if v.signed_off_at is not null then
    raise exception 'This receipt is already signed off' using errcode = '55000';
  end if;

  update public.goods_receipts
  set signed_off_by = auth.uid(), signed_off_at = now(), sign_off_note = nullif(trim(p_note), '')
  where id = v.id;
end;
$$;

-- Delivery note photo: the file is uploaded to the documents bucket first.
create function public.attach_goods_receipt_photo(p_receipt_id uuid, p_path text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v public.goods_receipts;
begin
  select * into v from public.goods_receipts where id = p_receipt_id for update;
  if not found then
    raise exception 'Goods receipt not found' using errcode = 'P0002';
  end if;
  perform private.require_outlet_permission(v.outlet_id, 'purchase.receive');
  if p_path is null
     or left(p_path, length(v.organisation_id::text || '/' || v.outlet_id::text || '/goods-receipts/'))
        <> v.organisation_id::text || '/' || v.outlet_id::text || '/goods-receipts/'
     or length(p_path) = length(v.organisation_id::text || '/' || v.outlet_id::text || '/goods-receipts/') then
    raise exception 'The photo must be stored in this outlet''s goods-receipts folder' using errcode = '22023';
  end if;

  update public.goods_receipts set photo_path = p_path where id = v.id;
end;
$$;

revoke all on function public.sign_off_goods_receipt(uuid, text) from public, anon;
revoke all on function public.attach_goods_receipt_photo(uuid, text) from public, anon;
grant execute on function public.sign_off_goods_receipt(uuid, text) to authenticated;
grant execute on function public.attach_goods_receipt_photo(uuid, text) to authenticated;

-- File store: a private bucket for documents. Path: <organisation_id>/<outlet_id>/goods-receipts/<file>
insert into storage.buckets (id, name, public)
values ('documents', 'documents', false)
on conflict do nothing;

create policy "Purchasing staff can read documents"
  on storage.objects for select to authenticated
  using (bucket_id = 'documents'
         and (storage.foldername(name))[1] in (select x.id::text from private.my_organisation_ids() as x(id))
         and (storage.foldername(name))[2] in (select x.id::text from private.outlet_ids_with('purchase.view') as x(id)));

create policy "Receiving staff can upload documents"
  on storage.objects for insert to authenticated
  with check (bucket_id = 'documents'
              and (storage.foldername(name))[1] in (select x.id::text from private.my_organisation_ids() as x(id))
              and (storage.foldername(name))[2] in (select x.id::text from private.outlet_ids_with('purchase.receive') as x(id)));

-- ---------------------------------------------------------------------------
-- 2. Returns to vendor
-- ---------------------------------------------------------------------------
create table public.vendor_returns (
  id                uuid primary key default gen_random_uuid(),
  organisation_id   uuid not null,
  outlet_id         uuid not null,
  vendor_id         uuid not null,
  goods_receipt_id  uuid,
  return_no         text,
  location_id       uuid not null,
  returned_at       timestamptz not null default now(),
  note              text,
  total_amount      numeric(14,2) not null default 0,
  created_by        uuid default auth.uid() references auth.users (id) on delete set null,
  voided_at         timestamptz,
  voided_by         uuid references auth.users (id) on delete set null,
  void_reason       text,
  created_at        timestamptz not null default now(),
  updated_at        timestamptz not null default now(),
  sync_version      bigint not null default 0,
  unique (id, outlet_id),
  check (voided_at is null or void_reason is not null),
  foreign key (outlet_id, organisation_id)
    references public.outlets (id, organisation_id) on delete restrict,
  foreign key (vendor_id, organisation_id)
    references public.vendors (id, organisation_id) on delete restrict,
  foreign key (goods_receipt_id, outlet_id)
    references public.goods_receipts (id, outlet_id) on delete restrict,
  foreign key (location_id, outlet_id)
    references public.storage_locations (id, outlet_id) on delete restrict
);

create unique index vendor_returns_outlet_no_key on public.vendor_returns (outlet_id, return_no) where return_no is not null;
create index vendor_returns_outlet_time_idx on public.vendor_returns (outlet_id, returned_at);
create index vendor_returns_goods_receipt_idx on public.vendor_returns (goods_receipt_id);
create index vendor_returns_vendor_id_idx on public.vendor_returns (vendor_id);
create index vendor_returns_organisation_id_idx on public.vendor_returns (organisation_id);

create table public.vendor_return_lines (
  id                    uuid primary key default gen_random_uuid(),
  organisation_id       uuid not null,
  outlet_id             uuid not null,
  return_id             uuid not null,
  goods_receipt_line_id uuid references public.goods_receipt_lines (id) on delete restrict,
  item_id               uuid not null,
  pack_size_id          uuid,
  unit                  text references public.units (code),
  base_per_unit         numeric not null check (base_per_unit > 0),
  quantity              numeric not null check (quantity > 0),
  rate                  numeric(14,2) not null check (rate >= 0),
  reason                text not null check (length(trim(reason)) > 0),
  quantity_in_base      numeric generated always as (round(quantity * base_per_unit, 6)) stored,
  amount                numeric(14,2) generated always as (round(quantity * rate, 2)) stored,
  created_at            timestamptz not null default now(),
  updated_at            timestamptz not null default now(),
  sync_version          bigint not null default 0,
  check (num_nonnulls(pack_size_id, unit) = 1),
  foreign key (return_id, outlet_id)
    references public.vendor_returns (id, outlet_id) on delete cascade,
  foreign key (outlet_id, organisation_id)
    references public.outlets (id, organisation_id) on delete restrict,
  foreign key (item_id, organisation_id)
    references public.items (id, organisation_id) on delete restrict,
  foreign key (pack_size_id, item_id)
    references public.item_pack_sizes (id, item_id) on delete restrict
);

create index vendor_return_lines_return_idx on public.vendor_return_lines (return_id);
create index vendor_return_lines_receipt_line_idx on public.vendor_return_lines (goods_receipt_line_id);
create index vendor_return_lines_item_id_idx on public.vendor_return_lines (item_id);

comment on table public.vendor_returns is 'Goods sent back to a vendor after they were received. Written only by post_vendor_return and void_vendor_return.';
comment on column public.vendor_return_lines.reason is 'Why the goods go back (stale, wrong item, damaged, ...). Required.';

create trigger set_updated_at before update on public.vendor_returns
  for each row execute function private.set_updated_at();
create trigger set_updated_at before update on public.vendor_return_lines
  for each row execute function private.set_updated_at();
create trigger bump_sync_version before insert or update on public.vendor_returns
  for each row execute function private.bump_sync_version();
create trigger bump_sync_version before insert or update on public.vendor_return_lines
  for each row execute function private.bump_sync_version();

insert into private.sync_tables (table_name, direction, scope) values
  ('vendor_returns',      'up', 'outlet'),
  ('vendor_return_lines', 'up', 'outlet');

alter table public.vendor_returns      enable row level security;
alter table public.vendor_return_lines enable row level security;

revoke all on table public.vendor_returns, public.vendor_return_lines from anon, authenticated;
grant select on public.vendor_returns, public.vendor_return_lines to authenticated;

create policy "Purchasing staff can read returns to vendor"
  on public.vendor_returns for select to authenticated
  using (outlet_id in (select private.outlet_ids_with('purchase.view')));

create policy "Purchasing staff can read return lines"
  on public.vendor_return_lines for select to authenticated
  using (outlet_id in (select private.outlet_ids_with('purchase.view')));

insert into public.app_tabs (key, label, path, section, view_permission, sort_order) values
  ('vendor_returns', 'Returns to vendor', '/vendor-returns', 'Purchasing', 'purchase.view', 275);

-- p_lines: [{"goods_receipt_line_id": "...", "item_id": "...", "pack_size_id": null,
--            "unit": "kg", "quantity": 5, "rate": 80, "reason": "Stale"}]
-- A line taken from a receipt line (the receipt must then be given) defaults to
-- that line's unit or pack and rate, and cannot exceed what was accepted less
-- what earlier returns already took back. A line without one needs item_id, and
-- a rate if the vendor has no price. Stock may go negative, as with wastage.
create function public.post_vendor_return(
  p_outlet_id        uuid,
  p_vendor_id        uuid,
  p_location_id      uuid,
  p_lines            jsonb,
  p_goods_receipt_id uuid default null,
  p_note             text default null,
  p_returned_at      timestamptz default null)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_org      uuid;
  v_grn      public.goods_receipts;
  v_id       uuid;
  v_no       text;
  v_e        jsonb;
  v_grl      public.goods_receipt_lines;
  v_item     public.items;
  v_pack     uuid;
  v_unit     text;
  v_same     boolean;
  v_bpu      numeric;
  v_qty      numeric;
  v_in_base  numeric;
  v_rate     numeric;
  v_reason   text;
  v_left     numeric;
  v_line_id  uuid;
  v_at       timestamptz := coalesce(p_returned_at, now());
begin
  v_org := private.require_outlet_permission(p_outlet_id, 'purchase.receive');

  if not exists (select 1 from public.storage_locations l
                 where l.id = p_location_id and l.outlet_id = p_outlet_id and l.is_active and l.receives_goods) then
    raise exception 'Return from an active location of this outlet that receives goods' using errcode = '22023';
  end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'Add at least one item' using errcode = '22023';
  end if;
  if not exists (select 1 from public.vendors v where v.id = p_vendor_id and v.organisation_id = v_org) then
    raise exception 'Choose a vendor' using errcode = '22023';
  end if;

  if p_goods_receipt_id is not null then
    select * into v_grn from public.goods_receipts where id = p_goods_receipt_id for update;
    if not found or v_grn.outlet_id <> p_outlet_id then
      raise exception 'Goods receipt not found' using errcode = 'P0002';
    end if;
    if v_grn.vendor_id <> p_vendor_id then
      raise exception 'This receipt is from a different vendor' using errcode = '22023';
    end if;
    if v_grn.voided_at is not null then
      raise exception 'This receipt is void, so nothing can be returned against it' using errcode = '22023';
    end if;
  end if;

  v_no := private.next_doc_no(p_outlet_id, 'rtv', 'RTV');
  insert into public.vendor_returns (
    organisation_id, outlet_id, vendor_id, goods_receipt_id, return_no, location_id, returned_at, note)
  values (v_org, p_outlet_id, p_vendor_id, p_goods_receipt_id, v_no, p_location_id, v_at, nullif(trim(p_note), ''))
  returning id into v_id;

  for v_e in select * from jsonb_array_elements(p_lines) loop
    v_qty := nullif(v_e ->> 'quantity', '')::numeric;
    v_reason := nullif(trim(v_e ->> 'reason'), '');
    if v_qty is null or v_qty <= 0 then
      raise exception 'Enter a quantity above zero for every line' using errcode = '22023';
    end if;
    if v_reason is null then
      raise exception 'Give a reason for each returned item' using errcode = '22023';
    end if;

    v_grl := null;
    if nullif(v_e ->> 'goods_receipt_line_id', '') is not null then
      if p_goods_receipt_id is null then
        raise exception 'A line refers to a receipt, but no receipt was chosen' using errcode = '22023';
      end if;
      select * into v_grl from public.goods_receipt_lines
      where id = (v_e ->> 'goods_receipt_line_id')::uuid and receipt_id = p_goods_receipt_id
      for update;
      if not found then
        raise exception 'A line does not belong to this receipt' using errcode = '22023';
      end if;
      v_item := private.require_item(v_org, v_grl.item_id);
      v_same := nullif(v_e ->> 'unit', '') is null and nullif(v_e ->> 'pack_size_id', '') is null;
      if v_same then
        v_pack := v_grl.pack_size_id;
        v_unit := v_grl.unit;
        v_bpu  := v_grl.base_per_unit;
      else
        v_pack := nullif(v_e ->> 'pack_size_id', '')::uuid;
        v_unit := case when v_pack is null then v_e ->> 'unit' end;
        v_bpu  := private.base_per_purchase_unit(v_item.id, v_pack, v_unit);
      end if;
    else
      if nullif(v_e ->> 'item_id', '') is null then
        raise exception 'Every line needs an item' using errcode = '22023';
      end if;
      v_item := private.require_item(v_org, (v_e ->> 'item_id')::uuid);
      v_pack := nullif(v_e ->> 'pack_size_id', '')::uuid;
      v_unit := case when v_pack is null then coalesce(nullif(v_e ->> 'unit', ''), v_item.stock_unit) end;
      v_bpu  := private.base_per_purchase_unit(v_item.id, v_pack, v_unit);
      v_same := false;
    end if;
    v_in_base := round(v_qty * v_bpu, 6);

    v_rate := nullif(v_e ->> 'rate', '')::numeric;
    if v_rate is null and v_grl.id is not null then
      v_rate := case when v_same then v_grl.rate else round(v_grl.rate_per_base * v_bpu, 2) end;
    elsif v_rate is null then
      v_rate := private.vendor_rate(p_vendor_id, v_item.id, v_pack, v_unit);
    end if;
    if v_rate is null then
      raise exception '%: enter the rate (this vendor has no price for it)', v_item.name using errcode = '22023';
    end if;

    if v_grl.id is not null then
      select v_grl.quantity_in_base - coalesce(sum(rl.quantity_in_base), 0) into v_left
      from public.vendor_return_lines rl
      join public.vendor_returns r on r.id = rl.return_id and r.voided_at is null
      where rl.goods_receipt_line_id = v_grl.id;
      v_left := coalesce(v_left, v_grl.quantity_in_base);
      if v_in_base > v_left then
        raise exception '%: more than was received (at most % can still go back)', v_item.name,
          trim(trailing '.' from trim(trailing '0' from round(v_left, 3)::text)) || ' ' || v_item.base_unit
          using errcode = '22023';
      end if;
    end if;

    insert into public.vendor_return_lines (
      organisation_id, outlet_id, return_id, goods_receipt_line_id, item_id, pack_size_id, unit,
      base_per_unit, quantity, rate, reason)
    values (
      v_org, p_outlet_id, v_id, v_grl.id, v_item.id, v_pack, v_unit,
      v_bpu, v_qty, v_rate, v_reason)
    returning id into v_line_id;

    perform private.add_ledger_entry(
      v_org, p_outlet_id, p_location_id, v_item.id, 'vendor_return',
      -v_in_base, round(v_rate / v_bpu, 6),
      'vendor_return', v_id, v_line_id, v_at, v_reason);
  end loop;

  update public.vendor_returns r
  set total_amount = (select coalesce(sum(l.amount), 0) from public.vendor_return_lines l where l.return_id = v_id)
  where r.id = v_id;

  return v_id;
end;
$$;

create function public.void_vendor_return(p_return_id uuid, p_reason text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v public.vendor_returns;
begin
  select * into v from public.vendor_returns where id = p_return_id for update;
  if not found then
    raise exception 'Return not found' using errcode = 'P0002';
  end if;
  perform private.require_outlet_permission(v.outlet_id, 'purchase.approve');
  if v.voided_at is not null then
    raise exception 'This return is already void' using errcode = '55000';
  end if;
  if coalesce(trim(p_reason), '') = '' then
    raise exception 'Give a reason for voiding' using errcode = '22023';
  end if;

  perform private.reverse_ledger_entries('vendor_return', v.id, 'Return voided: ' || p_reason);

  update public.vendor_returns
  set voided_at = now(), voided_by = auth.uid(), void_reason = trim(p_reason)
  where id = v.id;
end;
$$;

revoke all on function public.post_vendor_return(uuid, uuid, uuid, jsonb, uuid, text, timestamptz) from public, anon;
revoke all on function public.void_vendor_return(uuid, text) from public, anon;
grant execute on function public.post_vendor_return(uuid, uuid, uuid, jsonb, uuid, text, timestamptz) to authenticated;
grant execute on function public.void_vendor_return(uuid, text) to authenticated;

-- A receipt cannot be voided while returns to vendor that stand refer to it.
create or replace function public.void_goods_receipt(p_receipt_id uuid, p_reason text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v public.goods_receipts;
begin
  select * into v from public.goods_receipts where id = p_receipt_id for update;
  if not found then
    raise exception 'Goods receipt not found' using errcode = 'P0002';
  end if;
  perform private.require_outlet_permission(v.outlet_id, 'purchase.approve');
  if v.voided_at is not null then
    raise exception 'This receipt is already void' using errcode = '55000';
  end if;
  if coalesce(trim(p_reason), '') = '' then
    raise exception 'Give a reason for voiding' using errcode = '22023';
  end if;
  if exists (select 1 from public.vendor_returns r where r.goods_receipt_id = v.id and r.voided_at is null) then
    raise exception 'Void its returns to vendor first' using errcode = '55000';
  end if;

  if v.purchase_order_id is not null then
    perform 1 from public.purchase_orders where id = v.purchase_order_id for update;
    update public.purchase_order_lines pol
    set received_in_base = greatest(pol.received_in_base - r.qty, 0)
    from (select l.purchase_order_line_id, sum(coalesce(l.credited_in_base, l.quantity_in_base)) as qty
          from public.goods_receipt_lines l
          where l.receipt_id = v.id and l.purchase_order_line_id is not null
          group by l.purchase_order_line_id) r
    where pol.id = r.purchase_order_line_id;

    update public.purchase_orders
    set status = 'approved', closed_by = null, closed_at = null, close_reason = null
    where id = v.purchase_order_id and status = 'closed'
      and close_reason = 'Delivered short (' || v.grn_no || ')';
  end if;

  perform private.reverse_ledger_entries('goods_receipt', v.id, 'Receipt voided: ' || p_reason);

  update public.goods_receipts
  set voided_at = now(), voided_by = auth.uid(), void_reason = trim(p_reason)
  where id = v.id;

  if v.purchase_order_id is not null then
    perform private.refresh_purchase_order_status(v.purchase_order_id);
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- 3. Orders: auto-approve, sent, acknowledged
-- ---------------------------------------------------------------------------
-- Orders up to this amount (total plus GST) are approved on submit. 0 means no limit,
-- so every order waits for a person.
alter table public.organisations
  add column po_auto_approve_limit numeric(14,2) not null default 0 check (po_auto_approve_limit >= 0);
comment on column public.organisations.po_auto_approve_limit is
  'Orders up to this amount including GST are approved when submitted. 0 turns auto-approval off.';

grant update (po_auto_approve_limit) on public.organisations to authenticated;

alter table public.purchase_orders
  add column sent_at              timestamptz,
  add column sent_by              uuid references auth.users (id) on delete set null,
  add column sent_via             text check (sent_via in ('whatsapp', 'print', 'phone', 'other')),
  add column acknowledged_at      timestamptz,
  add column acknowledged_by      uuid references auth.users (id) on delete set null,
  add column acknowledgement_note text;

-- Same as before, plus: an order within the organisation's limit is approved straight away.
-- The grouping pattern gives Indian digits (1,25,000.00).
create or replace function public.submit_purchase_order(p_purchase_order_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v public.purchase_orders;
  v_limit numeric;
begin
  select * into v from public.purchase_orders where id = p_purchase_order_id for update;
  if not found then
    raise exception 'Purchase order not found' using errcode = 'P0002';
  end if;
  perform private.require_outlet_permission(v.outlet_id, 'purchase.order');
  if v.status <> 'draft' then
    raise exception 'Only a draft order can be submitted' using errcode = '55000';
  end if;
  if not exists (select 1 from public.purchase_order_lines where purchase_order_id = v.id) then
    raise exception 'Add at least one item before submitting' using errcode = '22023';
  end if;
  update public.purchase_orders
  set status = 'submitted', submitted_by = auth.uid(), submitted_at = now(),
      decided_by = null, decided_at = null, decision_note = null
  where id = v.id;

  select o.po_auto_approve_limit into v_limit from public.organisations o where o.id = v.organisation_id;
  if v_limit > 0 and v.total_amount + v.tax_amount <= v_limit then
    update public.purchase_orders
    set status = 'approved', decided_at = now(), decided_by = null,
        decision_note = 'Approved automatically (up to ₹' || to_char(v_limit, 'FM99,99,99,99,99,990.00') || ')'
    where id = v.id;
  end if;
end;
$$;

create or replace function public.mark_purchase_order_sent(p_purchase_order_id uuid, p_via text)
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
  perform private.require_outlet_permission(v.outlet_id, 'purchase.order');
  if v.status not in ('approved', 'partially_received') then
    raise exception 'Only an approved order can be marked sent' using errcode = '55000';
  end if;
  if p_via is null or p_via not in ('whatsapp', 'print', 'phone', 'other') then
    raise exception 'Say how it was sent: whatsapp, print, phone or other' using errcode = '22023';
  end if;
  update public.purchase_orders
  set sent_at = now(), sent_by = auth.uid(), sent_via = p_via
  where id = v.id;
end;
$$;

create or replace function public.mark_purchase_order_acknowledged(p_purchase_order_id uuid, p_note text default null)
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
  perform private.require_outlet_permission(v.outlet_id, 'purchase.order');
  if v.status not in ('approved', 'partially_received') then
    raise exception 'Only an approved order can be marked acknowledged' using errcode = '55000';
  end if;
  update public.purchase_orders
  set acknowledged_at = now(), acknowledged_by = auth.uid(), acknowledgement_note = nullif(trim(p_note), '')
  where id = v.id;
end;
$$;

revoke all on function public.mark_purchase_order_sent(uuid, text) from public, anon;
revoke all on function public.mark_purchase_order_acknowledged(uuid, text) from public, anon;
grant execute on function public.mark_purchase_order_sent(uuid, text) to authenticated;
grant execute on function public.mark_purchase_order_acknowledged(uuid, text) to authenticated;

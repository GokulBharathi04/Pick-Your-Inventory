-- Vendor tags on items (design: docs/superpowers/specs/2026-12-12-vendor-tags-design.md)
-- Each item can be bought, at each outlet, only from the vendors tagged on it. An item with
-- no tags can't be bought from anyone.
--   1. item_outlet_vendors: the tags, per outlet and item (synced down), written by set_item_vendors
--   2. private.vendor_supplies: true when a vendor is tagged for an item at an outlet
--   3. Existing preferred vendors become the first tag, and a trigger keeps the preferred vendor
--      among the tags
--   4. save_purchase_order, submit_purchase_order, post_goods_receipt and reorder_suggestions
--      apply the check (each copied from its latest version with only the check added)

-- ---------------------------------------------------------------------------
-- 1. The tags
-- ---------------------------------------------------------------------------
create table public.item_outlet_vendors (
  organisation_id uuid not null,
  outlet_id       uuid not null,
  item_id         uuid not null,
  vendor_id       uuid not null,
  created_at      timestamptz not null default now(),
  sync_version    bigint not null default 0,
  primary key (outlet_id, item_id, vendor_id),
  foreign key (outlet_id, organisation_id)
    references public.outlets (id, organisation_id) on delete restrict,
  foreign key (item_id, organisation_id)
    references public.items (id, organisation_id) on delete restrict,
  foreign key (vendor_id, organisation_id)
    references public.vendors (id, organisation_id) on delete restrict
);

create index item_outlet_vendors_vendor_idx on public.item_outlet_vendors (outlet_id, vendor_id);

comment on table public.item_outlet_vendors is
  'The vendors an item can be bought from at an outlet. An item with no rows here can''t be bought. Written only by set_item_vendors.';

create trigger bump_sync_version before insert or update on public.item_outlet_vendors
  for each row execute function private.bump_sync_version();
create trigger record_tombstone after delete on public.item_outlet_vendors
  for each row execute function private.record_tombstone('outlet_id', 'item_id', 'vendor_id');

insert into private.sync_tables (table_name, direction, scope) values
  ('item_outlet_vendors', 'down', 'organisation');

alter table public.item_outlet_vendors enable row level security;
revoke all on table public.item_outlet_vendors from anon, authenticated;
grant select on public.item_outlet_vendors to authenticated;

create policy "Members can read vendor tags of their outlets"
  on public.item_outlet_vendors for select to authenticated
  using (outlet_id in (select private.outlet_ids_with('masters.view'))
         or organisation_id in (select private.org_ids_with('masters.edit')));

-- Existing preferred vendors become the first tag, before the trigger below exists.
insert into public.item_outlet_vendors (organisation_id, outlet_id, item_id, vendor_id)
select organisation_id, outlet_id, item_id, preferred_vendor_id
from public.item_outlet_settings
where preferred_vendor_id is not null;

-- ---------------------------------------------------------------------------
-- 2. The check
-- ---------------------------------------------------------------------------
create function private.vendor_supplies(p_outlet_id uuid, p_item_id uuid, p_vendor_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.item_outlet_vendors t
    where t.outlet_id = p_outlet_id and t.item_id = p_item_id and t.vendor_id = p_vendor_id);
$$;

revoke all on function private.vendor_supplies(uuid, uuid, uuid) from public, anon;

-- ---------------------------------------------------------------------------
-- 3. The preferred vendor is one of the tagged vendors
-- ---------------------------------------------------------------------------
create function private.check_preferred_vendor()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.preferred_vendor_id is not null
     and not private.vendor_supplies(new.outlet_id, new.item_id, new.preferred_vendor_id) then
    raise exception 'The preferred vendor must be one of the vendors tagged for this item at this outlet'
      using errcode = '22023';
  end if;
  return new;
end;
$$;

revoke all on function private.check_preferred_vendor() from public, anon;

create trigger check_preferred_vendor before insert or update of preferred_vendor_id on public.item_outlet_settings
  for each row execute function private.check_preferred_vendor();

-- ---------------------------------------------------------------------------
-- 4. Setting an item's vendors at an outlet
-- ---------------------------------------------------------------------------
-- Replaces the tags and sets the preferred vendor. A vendor already tagged and since deactivated
-- can stay, so saving the tab again doesn't fail; a vendor being added must be active. The
-- preferred vendor must be an active vendor in the list, and may be null only when the list has
-- no active vendor (an empty list included).
create function public.set_item_vendors(
  p_outlet_id           uuid,
  p_item_id             uuid,
  p_vendor_ids          uuid[],
  p_preferred_vendor_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_org     uuid;
  v_ids     uuid[];
  v_vendor  uuid;
  v_rec     public.vendors;
begin
  if auth.uid() is null then
    raise exception 'Sign in first' using errcode = '42501';
  end if;

  select o.organisation_id into v_org from public.outlets o where o.id = p_outlet_id;
  if v_org is null then
    raise exception 'Outlet not found' using errcode = 'P0002';
  end if;
  if v_org not in (select private.org_ids_with('masters.edit')) then
    raise exception 'You do not have permission to do this' using errcode = '42501';
  end if;
  if not exists (select 1 from public.items i where i.id = p_item_id and i.organisation_id = v_org) then
    raise exception 'Item not found' using errcode = 'P0002';
  end if;

  select coalesce(array_agg(distinct x), '{}') into v_ids from unnest(coalesce(p_vendor_ids, '{}')) as x;

  foreach v_vendor in array v_ids loop
    select * into v_rec from public.vendors v where v.id = v_vendor and v.organisation_id = v_org;
    if not found then
      raise exception 'A vendor was not found in this organisation' using errcode = '22023';
    end if;
    if not v_rec.is_active
       and not exists (select 1 from public.item_outlet_vendors t
                       where t.outlet_id = p_outlet_id and t.item_id = p_item_id and t.vendor_id = v_vendor) then
      raise exception '% is inactive; activate it before adding it', v_rec.name using errcode = '22023';
    end if;
  end loop;

  if p_preferred_vendor_id is null then
    if exists (select 1 from public.vendors v where v.id = any (v_ids) and v.is_active) then
      raise exception 'Choose a preferred vendor' using errcode = '22023';
    end if;
  elsif not (p_preferred_vendor_id = any (v_ids))
        or not exists (select 1 from public.vendors v where v.id = p_preferred_vendor_id and v.is_active) then
    raise exception 'The preferred vendor must be an active vendor in the list' using errcode = '22023';
  end if;

  insert into public.item_outlet_vendors (organisation_id, outlet_id, item_id, vendor_id)
  select v_org, p_outlet_id, p_item_id, x from unnest(v_ids) as x
  on conflict do nothing;

  delete from public.item_outlet_vendors t
  where t.outlet_id = p_outlet_id and t.item_id = p_item_id and not (t.vendor_id = any (v_ids));

  insert into public.item_outlet_settings (organisation_id, outlet_id, item_id, is_stocked, preferred_vendor_id)
  values (v_org, p_outlet_id, p_item_id, true, p_preferred_vendor_id)
  on conflict (outlet_id, item_id) do update set preferred_vendor_id = excluded.preferred_vendor_id;
end;
$$;

revoke all on function public.set_item_vendors(uuid, uuid, uuid[], uuid) from public, anon;
grant execute on function public.set_item_vendors(uuid, uuid, uuid[], uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- 5. The check where goods are bought
-- ---------------------------------------------------------------------------
-- Orders: every line, when saved and again when submitted (a draft may predate a change of tags).
-- Receipts: lines that name an item directly (a purchase without an order, or an extra item);
-- a line against an order line was checked with the order. Reorder suggestions: tagged vendors only.

create or replace function public.save_purchase_order(
  p_purchase_order_id uuid,
  p_outlet_id         uuid,
  p_vendor_id         uuid,
  p_location_id       uuid,
  p_lines             jsonb,
  p_expected_date     date default null,
  p_note              text default null)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_org uuid;
  v_po  public.purchase_orders;
  v_id  uuid;
  v_e   jsonb;
  v_item public.items;
  v_pack uuid;
  v_unit text;
  v_rate numeric;
  v_vname text;
begin
  v_org := private.require_outlet_permission(p_outlet_id, 'purchase.order');

  if not exists (select 1 from public.vendors v where v.id = p_vendor_id and v.organisation_id = v_org and v.is_active) then
    raise exception 'Choose an active vendor' using errcode = '22023';
  end if;
  if not exists (select 1 from public.storage_locations l
                 where l.id = p_location_id and l.outlet_id = p_outlet_id and l.is_active and l.receives_goods) then
    raise exception 'Deliver to an active location of this outlet that receives goods' using errcode = '22023';
  end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'Add at least one item' using errcode = '22023';
  end if;

  if p_purchase_order_id is null then
    insert into public.purchase_orders (organisation_id, outlet_id, vendor_id, po_no, deliver_to_location_id, expected_date, note)
    values (v_org, p_outlet_id, p_vendor_id, private.next_doc_no(p_outlet_id, 'po', 'PO'), p_location_id,
            p_expected_date, nullif(trim(p_note), ''))
    returning id into v_id;
  else
    select * into v_po from public.purchase_orders where id = p_purchase_order_id for update;
    if not found or v_po.outlet_id <> p_outlet_id then
      raise exception 'Purchase order not found' using errcode = 'P0002';
    end if;
    if v_po.status <> 'draft' then
      raise exception 'Only a draft order can be changed; this one is %', replace(v_po.status, '_', ' ') using errcode = '55000';
    end if;
    update public.purchase_orders
    set vendor_id = p_vendor_id, deliver_to_location_id = p_location_id,
        expected_date = p_expected_date, note = nullif(trim(p_note), '')
    where id = p_purchase_order_id;
    delete from public.purchase_order_lines where purchase_order_id = p_purchase_order_id;
    v_id := p_purchase_order_id;
  end if;

  for v_e in select * from jsonb_array_elements(p_lines) loop
    if nullif(v_e ->> 'item_id', '') is null or coalesce((v_e ->> 'quantity')::numeric, 0) <= 0 then
      raise exception 'Every line needs an item and a quantity above zero' using errcode = '22023';
    end if;
    v_item := private.require_item(v_org, (v_e ->> 'item_id')::uuid);
    v_pack := nullif(v_e ->> 'pack_size_id', '')::uuid;
    v_unit := case when v_pack is null then coalesce(nullif(v_e ->> 'unit', ''), v_item.base_unit) end;
    v_rate := coalesce(nullif(v_e ->> 'rate', '')::numeric, private.vendor_rate(p_vendor_id, v_item.id, v_pack, v_unit));
    if v_rate is null then
      raise exception '%: enter a rate (this vendor has no price for it)', v_item.name using errcode = '22023';
    end if;

    if not private.vendor_supplies(p_outlet_id, v_item.id, p_vendor_id) then
      select v.name into v_vname from public.vendors v where v.id = p_vendor_id;
      raise exception '% isn''t supplied by % at this outlet', v_item.name, v_vname using errcode = '22023';
    end if;

    insert into public.purchase_order_lines (
      organisation_id, outlet_id, purchase_order_id, item_id, pack_size_id, unit, base_per_unit, quantity, rate, gst_rate, note)
    values (
      v_org, p_outlet_id, v_id, v_item.id, v_pack, v_unit,
      private.base_per_purchase_unit(v_item.id, v_pack, v_unit),
      (v_e ->> 'quantity')::numeric, v_rate,
      coalesce(nullif(v_e ->> 'gst_rate', '')::numeric, v_item.gst_rate),
      nullif(trim(v_e ->> 'note'), ''));
  end loop;

  update public.purchase_orders po
  set total_amount = t.amount, tax_amount = t.tax
  from (select coalesce(sum(l.amount), 0) as amount,
               coalesce(round(sum(l.amount * coalesce(l.gst_rate, 0) / 100), 2), 0) as tax
        from public.purchase_order_lines l where l.purchase_order_id = v_id) t
  where po.id = v_id;

  return v_id;
end;
$$;

create or replace function public.submit_purchase_order(p_purchase_order_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v public.purchase_orders;
  v_limit numeric;
  v_bad record;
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
  -- Tags may have changed since the draft was saved.
  select i.name as item_name, ve.name as vendor_name into v_bad
  from public.purchase_order_lines l
  join public.items i on i.id = l.item_id
  join public.vendors ve on ve.id = v.vendor_id
  where l.purchase_order_id = v.id
    and not private.vendor_supplies(v.outlet_id, l.item_id, v.vendor_id)
  order by l.created_at, l.id
  limit 1;
  if found then
    raise exception '% isn''t supplied by % at this outlet', v_bad.item_name, v_bad.vendor_name using errcode = '22023';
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

create or replace function public.reorder_suggestions(p_outlet_id uuid)
returns table (
  item_id         uuid,
  on_hand         numeric,
  on_order        numeric,
  reorder_level   numeric,
  reorder_qty     numeric,
  max_level       numeric,
  suggested_base  numeric,
  vendor_id       uuid,
  pack_size_id    uuid,
  unit            text,
  rate            numeric,
  base_per_unit   numeric,
  suggested_units numeric,
  lead_time_days  integer,
  location_id     uuid)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not exists (select 1 from private.outlet_ids_with('purchase.view') as x(id) where x.id = p_outlet_id) then
    raise exception 'You do not have permission to plan purchases at this outlet' using errcode = '42501';
  end if;

  return query
  with stock as (
    select s.item_id, s.reorder_level, s.reorder_qty, s.max_level, s.lead_time_days, s.preferred_vendor_id,
           (select dl.id from public.storage_locations dl
            where dl.id = s.default_location_id and dl.is_active and dl.receives_goods) as location_id,
           coalesce((select sum(l.quantity) from public.stock_ledger l
                     join public.storage_locations sl on sl.id = l.location_id
                     where l.outlet_id = p_outlet_id and l.item_id = s.item_id and sl.receives_goods
                       and l.movement_type not in ('sale', 'prep_production', 'prep_consumption')), 0) as on_hand,
           coalesce((select sum(greatest(pol.quantity_in_base - pol.received_in_base, 0))
                     from public.purchase_order_lines pol
                     join public.purchase_orders po on po.id = pol.purchase_order_id
                     where pol.outlet_id = p_outlet_id and pol.item_id = s.item_id
                       and po.status in ('submitted', 'approved', 'partially_received')), 0) as on_order
    from public.item_outlet_settings s
    join public.items i on i.id = s.item_id and i.is_active
    where s.outlet_id = p_outlet_id and s.is_stocked and s.reorder_level is not null
  ),
  needed as (
    select st.*,
           greatest(coalesce(st.max_level - (st.on_hand + st.on_order),
                             st.reorder_qty,
                             st.reorder_level - (st.on_hand + st.on_order)), 0) as need
    from stock st
    where st.on_hand + st.on_order <= st.reorder_level
  )
  select n.item_id, n.on_hand, n.on_order, n.reorder_level, n.reorder_qty, n.max_level, n.need,
         vi.vendor_id, vi.pack_size_id, vi.price_unit, vi.rate, vi.purchase_qty_in_base,
         case when vi.purchase_qty_in_base > 0 then ceil(n.need / vi.purchase_qty_in_base) end,
         n.lead_time_days, n.location_id
  from needed n
  left join lateral (
    select v.vendor_id, v.pack_size_id, v.price_unit, v.rate, v.purchase_qty_in_base
    from public.vendor_items v
    join public.vendors ve on ve.id = v.vendor_id and ve.is_active
    where v.item_id = n.item_id and v.valid_to is null
      and private.vendor_supplies(p_outlet_id, n.item_id, v.vendor_id)
    order by (v.vendor_id = n.preferred_vendor_id) desc nulls last, v.rate_per_base, v.valid_from desc
    limit 1
  ) vi on true;
end;
$$;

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
  v_vname   text;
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

    -- A purchase without an order, or an extra item, must come from a vendor tagged for it.
    -- A line against an order line was checked when the order was saved.
    if v_pol.id is null and not private.vendor_supplies(p_outlet_id, v_item.id, p_vendor_id) then
      select v.name into v_vname from public.vendors v where v.id = p_vendor_id;
      raise exception '% isn''t supplied by % at this outlet. Add the vendor on the item''s This outlet tab.', v_item.name, v_vname
        using errcode = '22023';
    end if;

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

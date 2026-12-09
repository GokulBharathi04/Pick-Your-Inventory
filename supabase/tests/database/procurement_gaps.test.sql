-- Procurement gaps tests (pgTAP): receipt rejections, batch and expiry,
-- sign-off of purchases without an order, delivery note photos, returns to vendor,
-- auto-approve, sent and acknowledged.
-- Run with: supabase test db
-- Everything runs in one transaction and is rolled back.
begin;
create extension if not exists pgtap with schema extensions;

select plan(123);

-- ---------------------------------------------------------------------------
-- Setup (as postgres)
--   alice  owner of org A (outlet A1 Anna Nagar: Main store, Kitchen)
--   bob    owner of org B
--   sam    storekeeper of org A, outlet A1 only
-- ---------------------------------------------------------------------------
insert into auth.users (id, email, email_confirmed_at, raw_user_meta_data) values
  ('11111111-1111-1111-1111-111111111111', 'alice@example.com', now(), '{"full_name":"Alice"}'),
  ('22222222-2222-2222-2222-222222222222', 'bob@example.com',   now(), '{"full_name":"Bob"}'),
  ('33333333-3333-3333-3333-333333333333', 'sam@example.com',   now(), '{"full_name":"Sam"}');

insert into public.organisations (id, name) values
  ('aaaaaaaa-0000-0000-0000-000000000001', 'Alice Biryani House'),
  ('bbbbbbbb-0000-0000-0000-000000000001', 'Bob Cafe');

select private.create_default_roles(id) from public.organisations;

insert into public.outlets (id, organisation_id, name) values
  ('aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-0000-0000-0000-000000000001', 'Anna Nagar'),
  ('bbbbbbbb-0000-0000-0000-0000000000b1', 'bbbbbbbb-0000-0000-0000-000000000001', 'Bob Main');

insert into public.storage_locations (id, organisation_id, outlet_id, name, kind) values
  ('aaaaaaaa-0000-0000-0001-0000000000a1', 'aaaaaaaa-0000-0000-0000-000000000001', 'aaaaaaaa-0000-0000-0000-0000000000a1', 'Main store', 'store'),
  ('aaaaaaaa-0000-0000-0002-0000000000a1', 'aaaaaaaa-0000-0000-0000-000000000001', 'aaaaaaaa-0000-0000-0000-0000000000a1', 'Kitchen', 'kitchen'),
  ('bbbbbbbb-0000-0000-0001-0000000000b1', 'bbbbbbbb-0000-0000-0000-000000000001', 'bbbbbbbb-0000-0000-0000-0000000000b1', 'Store', 'store');

insert into public.memberships (organisation_id, user_id, role_id, all_outlets)
select r.organisation_id, u.id, r.id, true
from public.roles r
join (values ('aaaaaaaa-0000-0000-0000-000000000001'::uuid, '11111111-1111-1111-1111-111111111111'::uuid),
             ('bbbbbbbb-0000-0000-0000-000000000001'::uuid, '22222222-2222-2222-2222-222222222222'::uuid))
  as u(org, id) on u.org = r.organisation_id
where r.key = 'owner';

insert into public.memberships (id, organisation_id, user_id, role_id, all_outlets)
select 'cccccccc-0000-0000-0000-000000000003', r.organisation_id, '33333333-3333-3333-3333-333333333333', r.id, false
from public.roles r
where r.organisation_id = 'aaaaaaaa-0000-0000-0000-000000000001' and r.key = 'storekeeper';

insert into public.membership_outlets (organisation_id, membership_id, outlet_id) values
  ('aaaaaaaa-0000-0000-0000-000000000001', 'cccccccc-0000-0000-0000-000000000003', 'aaaaaaaa-0000-0000-0000-0000000000a1');

insert into public.items (organisation_id, name, base_unit, gst_rate) values
  ('aaaaaaaa-0000-0000-0000-000000000001', 'Rice',   'g',  5),
  ('aaaaaaaa-0000-0000-0000-000000000001', 'Oil',    'ml', 5),
  ('aaaaaaaa-0000-0000-0000-000000000001', 'Tomato', 'g',  0);

insert into public.item_pack_sizes (id, organisation_id, item_id, name, quantity_in_base)
select 'aaaaaaaa-4000-0000-0000-000000000001', organisation_id, id, 'Crate', 10000
from public.items where name = 'Tomato';

insert into public.vendors (id, organisation_id, name) values
  ('aaaaaaaa-5000-0000-0000-000000000001', 'aaaaaaaa-0000-0000-0000-000000000001', 'Koyambedu Fresh');

-- Rice at ₹80 a kg, tomatoes at ₹400 a 10 kg crate.
insert into public.vendor_items (organisation_id, vendor_id, item_id, price_unit, pack_size_id, rate)
select 'aaaaaaaa-0000-0000-0000-000000000001', 'aaaaaaaa-5000-0000-0000-000000000001', i.id,
       case when i.name = 'Rice' then 'kg' end,
       case when i.name = 'Tomato' then 'aaaaaaaa-4000-0000-0000-000000000001'::uuid end,
       case when i.name = 'Rice' then 80 else 400 end
from public.items i where i.name in ('Rice', 'Tomato');

insert into public.item_outlet_settings (organisation_id, outlet_id, item_id, preferred_vendor_id, reorder_level, reorder_qty, max_level)
select organisation_id, 'aaaaaaaa-0000-0000-0000-0000000000a1', id, 'aaaaaaaa-5000-0000-0000-000000000001',
       case when name = 'Rice' then 5000 else 10000 end,
       case when name = 'Rice' then 20000 end,
       case when name = 'Tomato' then 30000 end
from public.items where name in ('Rice', 'Tomato');

insert into public.departments (id, organisation_id, outlet_id, name) values
  ('aaaaaaaa-6000-0000-0000-000000000001', 'aaaaaaaa-0000-0000-0000-000000000001', 'aaaaaaaa-0000-0000-0000-0000000000a1', 'Tandoor'),
  ('aaaaaaaa-6000-0000-0000-000000000002', 'aaaaaaaa-0000-0000-0000-000000000001', 'aaaaaaaa-0000-0000-0000-0000000000a1', 'Chinese');

-- Test helpers
create temp table t_ids (k text primary key, id uuid not null);
grant select, insert on t_ids to authenticated;

create function pg_temp.ref(p_key text) returns uuid language sql security definer as
  $$ select id from t_ids where k = p_key $$;
create function pg_temp.item(p_name text) returns uuid language sql security definer as
  $$ select id from public.items where organisation_id = 'aaaaaaaa-0000-0000-0000-000000000001' and name = p_name $$;
create function pg_temp.on_hand(p_item text) returns numeric language sql security definer as
  $$ select coalesce(sum(l.quantity), 0) from public.stock_ledger l
     where l.location_id = 'aaaaaaaa-0000-0000-0001-0000000000a1' and l.item_id = pg_temp.item(p_item) $$;
create function pg_temp.po_line(p_po text, p_item text) returns uuid language sql security definer as
  $$ select id from public.purchase_order_lines where purchase_order_id = pg_temp.ref(p_po) and item_id = pg_temp.item(p_item) $$;
create function pg_temp.po_status(p_po text) returns text language sql security definer as
  $$ select status from public.purchase_orders where id = pg_temp.ref(p_po) $$;
create function pg_temp.kitchen_on_hand(p_item text) returns numeric language sql security definer as
  $$ select coalesce(sum(l.quantity), 0) from public.stock_ledger l
     where l.location_id = 'aaaaaaaa-0000-0000-0002-0000000000a1' and l.item_id = pg_temp.item(p_item) $$;


-- ---------------------------------------------------------------------------
-- A. Receipts: rejections, batch and expiry, sign-off, photo
-- ---------------------------------------------------------------------------
-- Not visible to signed-in users on Supabase (buckets has RLS and no select policy), so check as postgres.
select is((select count(*)::int from storage.buckets where id = 'documents'), 1, 'the documents bucket exists');

set local role authenticated;
set local request.jwt.claims to '{"sub":"11111111-1111-1111-1111-111111111111","role":"authenticated"}';

select lives_ok($$
  insert into t_ids select 'po1', public.save_purchase_order(
    null, 'aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001',
    'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object('item_id', pg_temp.item('Rice'), 'unit', 'kg', 'quantity', 20)),
    current_date + 2, 'Rice order')
$$, 'the owner raises an order for 20 kg of rice');
select lives_ok($$ select public.submit_purchase_order(pg_temp.ref('po1')) $$, 'it is submitted');
select is(public.decide_purchase_order(pg_temp.ref('po1'), true, 'OK'), 'approved', 'and approved');

set local request.jwt.claims to '{"sub":"33333333-3333-3333-3333-333333333333","role":"authenticated"}';

select throws_ok($$
  select public.post_goods_receipt('aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001',
    'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object('purchase_order_line_id', pg_temp.po_line('po1', 'Rice'),
                                         'quantity', 18, 'rejected_quantity', 1)),
    pg_temp.ref('po1'))
$$, '22023', null, 'a rejection needs a reason');

select throws_ok($$
  select public.post_goods_receipt('aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001',
    'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object('purchase_order_line_id', pg_temp.po_line('po1', 'Rice'),
                                         'quantity', 18, 'rejected_quantity', -1, 'reject_reason', 'Damaged')),
    pg_temp.ref('po1'))
$$, '22023', null, 'a rejected quantity cannot be negative');

select lives_ok($$
  insert into t_ids select 'grn1', public.post_goods_receipt(
    'aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001', 'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object('purchase_order_line_id', pg_temp.po_line('po1', 'Rice'),
                                         'quantity', 18, 'rejected_quantity', 2, 'reject_reason', 'Damaged')),
    pg_temp.ref('po1'), 'INV-301', current_date)
$$, '18 kg of the 20 kg of rice are accepted and 2 kg rejected as damaged');

select is(pg_temp.on_hand('Rice'), 18000::numeric, 'only the accepted 18 kg went into stock');
select is((select received_in_base from public.purchase_order_lines where id = pg_temp.po_line('po1', 'Rice')),
          18000::numeric, 'only the accepted quantity counts against the order');
select is((select rejected_quantity from public.goods_receipt_lines where receipt_id = pg_temp.ref('grn1')),
          2::numeric, 'the line records 2 kg rejected');
select is((select reject_reason from public.goods_receipt_lines where receipt_id = pg_temp.ref('grn1')),
          'Damaged', 'and why');
select is(pg_temp.po_status('po1'), 'closed', 'rejected goods leave the order short, so it closes short');

-- A purchase without an order: oil with batch and expiry, and a crate of tomatoes rejected whole.
select lives_ok($$
  insert into t_ids select 'grn2', public.post_goods_receipt(
    'aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001', 'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(
      jsonb_build_object('item_id', pg_temp.item('Oil'), 'unit', 'l', 'quantity', 10, 'rate', 150,
                         'batch_no', 'B-42', 'expiry_date', '2026-12-20'),
      jsonb_build_object('item_id', pg_temp.item('Tomato'), 'pack_size_id', 'aaaaaaaa-4000-0000-0000-000000000001',
                         'quantity', 0, 'rejected_quantity', 1, 'reject_reason', 'Poor quality')),
    null, 'INV-302', current_date)
$$, 'oil is bought without an order, with one crate of tomatoes rejected whole');

select is((select batch_no from public.goods_receipt_lines where receipt_id = pg_temp.ref('grn2') and item_id = pg_temp.item('Oil')),
          'B-42', 'the batch number is kept');
select is((select expiry_date from public.goods_receipt_lines where receipt_id = pg_temp.ref('grn2') and item_id = pg_temp.item('Oil')),
          '2026-12-20'::date, 'and the expiry date');
select is((select count(*)::int from public.goods_receipt_lines where receipt_id = pg_temp.ref('grn2') and item_id = pg_temp.item('Tomato')),
          1, 'a fully rejected line is recorded');
select is((select count(*)::int from public.stock_ledger where source_id = pg_temp.ref('grn2') and item_id = pg_temp.item('Tomato')),
          0, 'but moves no stock');
select is(pg_temp.on_hand('Oil'), 10000::numeric, 'the accepted oil is in stock');

-- A receipt of nothing but a rejection.
select lives_ok($$
  insert into t_ids select 'grn3', public.post_goods_receipt(
    'aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001', 'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object('item_id', pg_temp.item('Tomato'), 'pack_size_id', 'aaaaaaaa-4000-0000-0000-000000000001',
                                         'quantity', 0, 'rejected_quantity', 2, 'reject_reason', 'Wrong item')))
$$, 'a delivery rejected whole is still recorded');
select is((select total_amount from public.goods_receipts where id = pg_temp.ref('grn3')), 0::numeric,
          'and costs nothing');

select throws_ok($$
  select public.post_goods_receipt('aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001',
    'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object('item_id', pg_temp.item('Oil'), 'unit', 'l', 'quantity', 0, 'rate', 150)))
$$, '22023', null, 'a line with nothing accepted and nothing rejected still counts as not delivered');

-- Weight-varying item rejected whole needs no pieces or weight.
set local request.jwt.claims to '{"sub":"11111111-1111-1111-1111-111111111111","role":"authenticated"}';
select lives_ok($$
  insert into public.items (organisation_id, name, base_unit, alt_unit, alt_per_base, variable_weight, gst_rate)
  values ('aaaaaaaa-0000-0000-0000-000000000001', 'Whole chicken', 'g', 'pcs', 1 / 1200.0, true, 0)
$$, 'whole chicken is kept by weight');
select lives_ok($$
  insert into t_ids select 'po2', public.save_purchase_order(
    null, 'aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001',
    'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object('item_id', pg_temp.item('Whole chicken'), 'unit', 'pcs', 'quantity', 10, 'rate', 250)))
$$, 'an order for 10 chickens');
select lives_ok($$ select public.submit_purchase_order(pg_temp.ref('po2')) $$, 'is submitted');
select is(public.decide_purchase_order(pg_temp.ref('po2'), true, 'OK'), 'approved', 'and approved');

set local request.jwt.claims to '{"sub":"33333333-3333-3333-3333-333333333333","role":"authenticated"}';
select lives_ok($$
  insert into t_ids select 'grn4', public.post_goods_receipt(
    'aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001', 'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object('purchase_order_line_id', pg_temp.po_line('po2', 'Whole chicken'), 'unit', 'pcs',
                                         'rejected_quantity', 10, 'reject_reason', 'Poor quality')),
    pg_temp.ref('po2'))
$$, 'a fully rejected weight-varying line needs no pieces or weight');
select is((select base_per_unit from public.goods_receipt_lines where receipt_id = pg_temp.ref('grn4')),
          1::numeric, 'its base per unit is the unit''s factor');
select is((select count(*)::int from public.stock_ledger where source_id = pg_temp.ref('grn4')),
          0, 'it moves no stock');
select is((select received_in_base from public.purchase_order_lines where id = pg_temp.po_line('po2', 'Whole chicken')),
          0::numeric, 'and counts nothing against the order');
select is(pg_temp.po_status('po2'), 'closed', 'a delivery with everything rejected closes the order short');

-- Sign-off
select throws_ok($$ select public.sign_off_goods_receipt(pg_temp.ref('grn2'), 'Checked') $$,
  '42501', null, 'a storekeeper cannot sign off a purchase');

set local request.jwt.claims to '{"sub":"11111111-1111-1111-1111-111111111111","role":"authenticated"}';
select throws_ok($$ select public.sign_off_goods_receipt(pg_temp.ref('grn1'), 'Checked') $$,
  '22023', null, 'a receipt against an order needs no sign-off');
select lives_ok($$ select public.sign_off_goods_receipt(pg_temp.ref('grn2'), 'Bill checked') $$,
  'the owner signs off a purchase without an order');
select ok((select signed_off_at is not null and signed_off_by = '11111111-1111-1111-1111-111111111111' and sign_off_note = 'Bill checked'
           from public.goods_receipts where id = pg_temp.ref('grn2')), 'who, when and the note are kept');
select throws_ok($$ select public.sign_off_goods_receipt(pg_temp.ref('grn2')) $$,
  '55000', null, 'a receipt cannot be signed off twice');
select lives_ok($$ select public.void_goods_receipt(pg_temp.ref('grn3'), 'Entered twice') $$, 'a receipt is voided');
select throws_ok($$ select public.sign_off_goods_receipt(pg_temp.ref('grn3')) $$,
  '55000', null, 'a void receipt cannot be signed off');

-- Photo
set local request.jwt.claims to '{"sub":"33333333-3333-3333-3333-333333333333","role":"authenticated"}';
select throws_ok($$ select public.attach_goods_receipt_photo(pg_temp.ref('grn2'), 'elsewhere/x.jpg') $$,
  '22023', null, 'a photo outside the outlet''s goods-receipts folder is refused');
select throws_ok($$ select public.attach_goods_receipt_photo(pg_temp.ref('grn2'),
  'bbbbbbbb-0000-0000-0000-000000000001/bbbbbbbb-0000-0000-0000-0000000000b1/goods-receipts/x.jpg') $$,
  '22023', null, 'and so is one in another organisation''s folder');
select lives_ok($$ select public.attach_goods_receipt_photo(pg_temp.ref('grn2'),
  'aaaaaaaa-0000-0000-0000-000000000001/aaaaaaaa-0000-0000-0000-0000000000a1/goods-receipts/x.jpg') $$,
  'the storekeeper attaches the delivery note photo');
select is((select photo_path from public.goods_receipts where id = pg_temp.ref('grn2')),
          'aaaaaaaa-0000-0000-0000-000000000001/aaaaaaaa-0000-0000-0000-0000000000a1/goods-receipts/x.jpg',
          'its path is kept on the receipt');

-- File store
select lives_ok($$
  insert into storage.objects (bucket_id, name) values ('documents',
    'aaaaaaaa-0000-0000-0000-000000000001/aaaaaaaa-0000-0000-0000-0000000000a1/goods-receipts/x.jpg')
$$, 'the storekeeper uploads to their outlet''s folder');
select throws_ok($$
  insert into storage.objects (bucket_id, name) values ('documents',
    'bbbbbbbb-0000-0000-0000-000000000001/bbbbbbbb-0000-0000-0000-0000000000b1/goods-receipts/y.jpg')
$$, '42501', null, 'but not to another organisation''s');
select is((select count(*)::int from storage.objects where bucket_id = 'documents'), 1, 'and sees the file');

-- Isolation
set local request.jwt.claims to '{"sub":"22222222-2222-2222-2222-222222222222","role":"authenticated"}';
select throws_ok($$ select public.attach_goods_receipt_photo(pg_temp.ref('grn2'),
  'aaaaaaaa-0000-0000-0000-000000000001/aaaaaaaa-0000-0000-0000-0000000000a1/goods-receipts/z.jpg') $$,
  '42501', null, 'another organisation cannot attach a photo to this receipt');
select throws_ok($$ select public.sign_off_goods_receipt(pg_temp.ref('grn2')) $$,
  '42501', null, 'or sign it off');
select is((select count(*)::int from public.goods_receipt_lines), 0, 'another organisation sees none of these receipt lines');
select is((select count(*)::int from storage.objects where bucket_id = 'documents'), 0, 'and none of the files');

-- ---------------------------------------------------------------------------
-- B. Returns to vendor
-- ---------------------------------------------------------------------------
set local request.jwt.claims to '{"sub":"11111111-1111-1111-1111-111111111111","role":"authenticated"}';

create function pg_temp.rice_line() returns uuid language sql security definer as
  $$ select id from public.goods_receipt_lines where receipt_id = pg_temp.ref('grn1') $$;

select lives_ok($$
  insert into t_ids select 'rtv1', public.post_vendor_return(
    'aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001',
    'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object('goods_receipt_line_id', pg_temp.rice_line(), 'quantity', 5, 'reason', 'Stale')),
    pg_temp.ref('grn1'), 'Part of the rice goes back')
$$, 'the owner returns 5 kg of the rice to the vendor');
select ok((select return_no like 'RTV-%' from public.vendor_returns where id = pg_temp.ref('rtv1')), 'the return gets an RTV number');
select is(pg_temp.on_hand('Rice'), 13000::numeric, 'the returned rice leaves stock');
select is((select sum(quantity * unit_cost) from public.stock_ledger
           where source_type = 'vendor_return' and source_id = pg_temp.ref('rtv1')),
          -400.00::numeric, 'at the receipt rate: 5 kg at 80 a kg');
select is((select total_amount from public.vendor_returns where id = pg_temp.ref('rtv1')), 400.00::numeric,
          'the return is worth 400');

select throws_ok($$
  select public.post_vendor_return('aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001',
    'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object('goods_receipt_line_id', pg_temp.rice_line(), 'quantity', 14, 'reason', 'Stale')),
    pg_temp.ref('grn1'))
$$, '22023', null, 'cannot return more than was accepted, less what is already returned');

select throws_ok($$
  select public.post_vendor_return('aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001',
    'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object('goods_receipt_line_id', pg_temp.rice_line(), 'quantity', 1)),
    pg_temp.ref('grn1'))
$$, '22023', null, 'a reason is needed');

select throws_ok($$ select public.void_goods_receipt(pg_temp.ref('grn1'), 'Wrong vendor') $$,
  '55000', null, 'the receipt cannot be voided while a return stands');

select lives_ok($$ select public.void_vendor_return(pg_temp.ref('rtv1'), 'Taken back by mistake') $$, 'the owner voids the return');
select is(pg_temp.on_hand('Rice'), 18000::numeric, 'voiding a return puts the stock back');
select throws_ok($$ select public.void_vendor_return(pg_temp.ref('rtv1'), 'Again') $$,
  '55000', null, 'a return cannot be voided twice');

set local request.jwt.claims to '{"sub":"33333333-3333-3333-3333-333333333333","role":"authenticated"}';
select throws_ok($$ select public.void_vendor_return(pg_temp.ref('rtv1'), 'Not mine to void') $$,
  '42501', null, 'a storekeeper cannot void a return');

set local request.jwt.claims to '{"sub":"11111111-1111-1111-1111-111111111111","role":"authenticated"}';
select lives_ok($$ select public.void_goods_receipt(pg_temp.ref('grn1'), 'Wrong vendor') $$,
  'with the return void, the receipt can be voided');
select throws_ok($$
  select public.post_vendor_return('aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001',
    'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object('goods_receipt_line_id', pg_temp.rice_line(), 'quantity', 1, 'reason', 'Stale')),
    pg_temp.ref('grn1'))
$$, '22023', null, 'nothing can be returned against a void receipt');

-- Isolation
set local request.jwt.claims to '{"sub":"22222222-2222-2222-2222-222222222222","role":"authenticated"}';
select is((select count(*)::int from public.vendor_returns), 0, 'another organisation sees none of these returns');
select throws_ok($$
  select public.post_vendor_return('aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001',
    'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object('item_id', pg_temp.item('Rice'), 'unit', 'kg', 'quantity', 1, 'rate', 80, 'reason', 'Stale')))
$$, '42501', null, 'or post a return into this outlet');
set local request.jwt.claims to '{"sub":"11111111-1111-1111-1111-111111111111","role":"authenticated"}';
select throws_ok($$
  insert into public.vendor_returns (organisation_id, outlet_id, vendor_id, location_id)
  values ('aaaaaaaa-0000-0000-0000-000000000001', 'aaaaaaaa-0000-0000-0000-0000000000a1',
          'aaaaaaaa-5000-0000-0000-000000000001', 'aaaaaaaa-0000-0000-0001-0000000000a1')
$$, '42501', null, 'returns are written only by their function, even by the owner');

-- ---------------------------------------------------------------------------
-- B2. Rejected deliveries and the order status
-- ---------------------------------------------------------------------------
set local request.jwt.claims to '{"sub":"11111111-1111-1111-1111-111111111111","role":"authenticated"}';
select lives_ok($$
  insert into t_ids select k, public.save_purchase_order(
    null, 'aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001',
    'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object('item_id', pg_temp.item('Rice'), 'unit', 'kg', 'quantity', 10)))
  from (values ('po3'), ('po4')) as x(k)
$$, 'two rice orders of 10 kg are raised');
select lives_ok($$ select public.submit_purchase_order(pg_temp.ref('po3')); select public.submit_purchase_order(pg_temp.ref('po4')) $$, 'and submitted');
select is(public.decide_purchase_order(pg_temp.ref('po3'), true, 'OK'), 'approved', 'the first is approved');
select is(public.decide_purchase_order(pg_temp.ref('po4'), true, 'OK'), 'approved', 'and the second');

set local request.jwt.claims to '{"sub":"33333333-3333-3333-3333-333333333333","role":"authenticated"}';
select is(pg_temp.po_status('po3'), 'approved', 'an order with nothing delivered stays approved');

-- Everything rejected, rest kept on order: the order stays open.
select lives_ok($$
  insert into t_ids select 'grn5', public.post_goods_receipt(
    'aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001', 'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object('purchase_order_line_id', pg_temp.po_line('po3', 'Rice'),
                                         'quantity', 0, 'rejected_quantity', 10, 'reject_reason', 'Wet')),
    pg_temp.ref('po3'), p_keep_open => true)
$$, 'a delivery rejected whole is posted with the rest kept on order');
select is(pg_temp.po_status('po3'), 'approved', 'the order stays open');

-- Part accepted, part rejected, kept on order: the accepted part counts, the rest stays on order.
select lives_ok($$
  insert into t_ids select 'grn6', public.post_goods_receipt(
    'aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001', 'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object('purchase_order_line_id', pg_temp.po_line('po3', 'Rice'),
                                         'quantity', 4, 'rejected_quantity', 2, 'reject_reason', 'Wet')),
    pg_temp.ref('po3'), p_keep_open => true)
$$, 'part of a delivery is accepted and part rejected, kept on order');
select is(pg_temp.po_status('po3'), 'partially_received', 'the order is partly received');
select is((select received_in_base from public.purchase_order_lines where id = pg_temp.po_line('po3', 'Rice')),
          4000::numeric, 'only the accepted 4 kg counts against it');

-- Extra items only: no order line is touched, so the order is left as it was.
select lives_ok($$
  insert into t_ids select 'grn7', public.post_goods_receipt(
    'aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001', 'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object('item_id', pg_temp.item('Oil'), 'unit', 'l', 'quantity', 1, 'rate', 150)),
    pg_temp.ref('po4'))
$$, 'an item that is not on the order is received against it');
select is(pg_temp.po_status('po4'), 'approved', 'a receipt of extra items only leaves the order open');

-- Everything rejected, not kept on order: closed short, and voiding it opens the order again.
select lives_ok($$
  insert into t_ids select 'grn8', public.post_goods_receipt(
    'aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001', 'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object('purchase_order_line_id', pg_temp.po_line('po4', 'Rice'),
                                         'quantity', 0, 'rejected_quantity', 10, 'reject_reason', 'Wet')),
    pg_temp.ref('po4'))
$$, 'a delivery rejected whole is posted');
select is(pg_temp.po_status('po4'), 'closed', 'the order closes short');
set local request.jwt.claims to '{"sub":"11111111-1111-1111-1111-111111111111","role":"authenticated"}';
select lives_ok($$ select public.void_goods_receipt(pg_temp.ref('grn8'), 'Entered by mistake') $$, 'that receipt is voided');
select is(pg_temp.po_status('po4'), 'approved', 'and the order is open again');
select is(to_char(125000::numeric, 'FM99,99,99,99,99,990.00'), '1,25,000.00', 'amounts are grouped the Indian way');

-- ---------------------------------------------------------------------------
-- C. Orders: auto-approve, sent, acknowledged
-- ---------------------------------------------------------------------------
set local request.jwt.claims to '{"sub":"11111111-1111-1111-1111-111111111111","role":"authenticated"}';

create function pg_temp.po_col(p_po text, p_col text) returns text language sql security definer as
  $$ select to_jsonb(p)->>p_col from public.purchase_orders p where p.id = (select id from t_ids where k = p_po) $$;

select is((select po_auto_approve_limit from public.organisations where id = 'aaaaaaaa-0000-0000-0000-000000000001'),
  0::numeric, 'by default there is no auto-approve limit');

-- Rice 50 kg at 80 + 5% GST = 4,200.00
select lives_ok($$
  insert into t_ids select 'auto0', public.save_purchase_order(
    null, 'aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001',
    'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object('item_id', pg_temp.item('Rice'), 'unit', 'kg', 'quantity', 50)))
$$, 'an order of 4,200 including GST is raised');
select is((select total_amount + tax_amount from public.purchase_orders where id = pg_temp.ref('auto0')),
  4200.00::numeric, 'and it totals exactly 4,200.00');
select lives_ok($$ select public.submit_purchase_order(pg_temp.ref('auto0')) $$, 'it is submitted with no limit set');
select is(pg_temp.po_status('auto0'), 'submitted', 'no limit: submitted orders wait for approval');

select lives_ok($$ update public.organisations set po_auto_approve_limit = 5000
  where id = 'aaaaaaaa-0000-0000-0000-000000000001' $$, 'the owner sets the auto-approve limit to 5,000');
select is((select po_auto_approve_limit from public.organisations where id = 'aaaaaaaa-0000-0000-0000-000000000001'),
  5000.00::numeric, 'and it is saved');
select throws_ok($$ update public.organisations set po_auto_approve_limit = -1
  where id = 'aaaaaaaa-0000-0000-0000-000000000001' $$, '23514', null, 'a negative limit is refused');

select lives_ok($$
  insert into t_ids select 'auto1', public.save_purchase_order(
    null, 'aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001',
    'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object('item_id', pg_temp.item('Rice'), 'unit', 'kg', 'quantity', 50)))
$$, 'another order of 4,200 is raised');
select lives_ok($$ select public.submit_purchase_order(pg_temp.ref('auto1')) $$, 'and submitted');
select is(pg_temp.po_status('auto1'), 'approved', 'under the limit: approved automatically');
select ok(pg_temp.po_col('auto1', 'decision_note') ~ '^Approved automatically \(up to ₹5,000\.00\)$',
  'the note names the limit');
select ok(pg_temp.po_col('auto1', 'decided_at') is not null and pg_temp.po_col('auto1', 'decided_by') is null,
  'it is stamped as decided, by nobody');

-- Tomato 12.5 crates at 400, no GST = 5,000.00
select lives_ok($$
  insert into t_ids select 'auto2', public.save_purchase_order(
    null, 'aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001',
    'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object('item_id', pg_temp.item('Tomato'),
      'pack_size_id', 'aaaaaaaa-4000-0000-0000-000000000001', 'quantity', 12.5)))
$$, 'an order of exactly 5,000 is raised');
select is((select total_amount + tax_amount from public.purchase_orders where id = pg_temp.ref('auto2')),
  5000.00::numeric, 'and it totals exactly 5,000.00');
select lives_ok($$ select public.submit_purchase_order(pg_temp.ref('auto2')) $$, 'it is submitted');
select is(pg_temp.po_status('auto2'), 'approved', 'exactly the limit: approved automatically');

-- Tomato 15 crates = 6,000.00
select lives_ok($$
  insert into t_ids select 'auto3', public.save_purchase_order(
    null, 'aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001',
    'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object('item_id', pg_temp.item('Tomato'),
      'pack_size_id', 'aaaaaaaa-4000-0000-0000-000000000001', 'quantity', 15)))
$$, 'an order of 6,000 is raised');
select lives_ok($$ select public.submit_purchase_order(pg_temp.ref('auto3')) $$, 'and submitted');
select is(pg_temp.po_status('auto3'), 'submitted', 'over the limit: waits for approval');
select ok(pg_temp.po_col('auto3', 'decided_at') is null and pg_temp.po_col('auto3', 'decision_note') is null,
  'and carries no decision');
select is(public.decide_purchase_order(pg_temp.ref('auto3'), true, 'Festival stock'), 'approved',
  'a person can still approve it');
select ok(pg_temp.po_col('auto3', 'decided_by') = '11111111-1111-1111-1111-111111111111',
  'and is recorded as the decider');

-- Sent
select lives_ok($$
  insert into t_ids select 'auto4', public.save_purchase_order(
    null, 'aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001',
    'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object('item_id', pg_temp.item('Rice'), 'unit', 'kg', 'quantity', 100)))
$$, 'a draft order is raised for the sent tests');
select throws_ok($$ select public.mark_purchase_order_sent(pg_temp.ref('auto4'), 'whatsapp') $$,
  '55000', null, 'a draft cannot be marked sent');
select throws_ok($$ select public.mark_purchase_order_acknowledged(pg_temp.ref('auto4')) $$,
  '55000', null, 'or acknowledged');
select lives_ok($$ select public.submit_purchase_order(pg_temp.ref('auto4')) $$, 'it is submitted (over the limit)');
select throws_ok($$ select public.mark_purchase_order_sent(pg_temp.ref('auto4'), 'whatsapp') $$,
  '55000', null, 'an order awaiting approval cannot be marked sent');

select lives_ok($$ select public.mark_purchase_order_sent(pg_temp.ref('auto1'), 'whatsapp') $$,
  'an approved order is marked sent by WhatsApp');
select is(pg_temp.po_col('auto1', 'sent_via'), 'whatsapp', 'the channel is kept');
select ok(pg_temp.po_col('auto1', 'sent_at') is not null, 'and the time');
select is(pg_temp.po_col('auto1', 'sent_by'), '11111111-1111-1111-1111-111111111111', 'and who sent it');
select throws_ok($$ select public.mark_purchase_order_sent(pg_temp.ref('auto1'), 'fax') $$,
  '22023', null, 'an unknown channel is refused');

-- Acknowledged
select lives_ok($$ select public.mark_purchase_order_acknowledged(pg_temp.ref('auto1'), 'Will deliver Friday') $$,
  'the vendor acknowledgement is recorded');
select ok(pg_temp.po_col('auto1', 'acknowledged_at') is not null, 'with a time');
select is(pg_temp.po_col('auto1', 'acknowledged_by'), '11111111-1111-1111-1111-111111111111', 'and who recorded it');
select is(pg_temp.po_col('auto1', 'acknowledgement_note'), 'Will deliver Friday', 'and the note');

-- Permissions and isolation
set local request.jwt.claims to '{"sub":"33333333-3333-3333-3333-333333333333","role":"authenticated"}';
select throws_ok($$ select public.mark_purchase_order_sent(pg_temp.ref('auto2'), 'print') $$,
  '42501', null, 'a storekeeper cannot mark an order sent');
select throws_ok($$ select public.mark_purchase_order_acknowledged(pg_temp.ref('auto2')) $$,
  '42501', null, 'or acknowledged');
update public.organisations set po_auto_approve_limit = 999999 where id = 'aaaaaaaa-0000-0000-0000-000000000001';
select is((select po_auto_approve_limit from public.organisations where id = 'aaaaaaaa-0000-0000-0000-000000000001'),
  5000.00::numeric, 'a storekeeper cannot change the limit');
set local request.jwt.claims to '{"sub":"22222222-2222-2222-2222-222222222222","role":"authenticated"}';
select throws_ok($$ select public.mark_purchase_order_sent(pg_temp.ref('auto2'), 'print') $$,
  '42501', null, 'another organisation cannot mark this order sent');
set local request.jwt.claims to '{"sub":"11111111-1111-1111-1111-111111111111","role":"authenticated"}';

select * from finish();

rollback;

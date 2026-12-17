-- Vendor tags tests (pgTAP): item_outlet_vendors, set_item_vendors, the preferred-vendor
-- trigger, and the check in orders, receipts and reorder suggestions.
-- Run with: supabase test db
-- Everything runs in one transaction and is rolled back.
begin;
create extension if not exists pgtap with schema extensions;

select plan(41);

-- ---------------------------------------------------------------------------
-- Setup (as postgres)
--   alice  owner of org A (outlet A1 Anna Nagar: Main store)
--   bob    owner of org B (vendor BobVendor)
--   sam    storekeeper of org A, outlet A1 only
--   vendors V1 and V2 active, V3 inactive, V4 active and never tagged
--   items Rice, Tomato, Salt; V1 has current prices for Rice and Tomato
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
  ('aaaaaaaa-0000-0000-0000-000000000001', 'Rice',   'g', 5),
  ('aaaaaaaa-0000-0000-0000-000000000001', 'Tomato', 'g', 0),
  ('aaaaaaaa-0000-0000-0000-000000000001', 'Salt',   'g', 0);

insert into public.vendors (id, organisation_id, name, is_active) values
  ('aaaaaaaa-5000-0000-0000-000000000001', 'aaaaaaaa-0000-0000-0000-000000000001', 'V1', true),
  ('aaaaaaaa-5000-0000-0000-000000000002', 'aaaaaaaa-0000-0000-0000-000000000001', 'V2', true),
  ('aaaaaaaa-5000-0000-0000-000000000003', 'aaaaaaaa-0000-0000-0000-000000000001', 'V3', false),
  ('aaaaaaaa-5000-0000-0000-000000000004', 'aaaaaaaa-0000-0000-0000-000000000001', 'V4', true),
  ('bbbbbbbb-5000-0000-0000-000000000001', 'bbbbbbbb-0000-0000-0000-000000000001', 'BobVendor', true);

-- V1 prices rice at ₹80 a kg and tomatoes at ₹30 a kg. V2 has no prices to start with.
insert into public.vendor_items (organisation_id, vendor_id, item_id, price_unit, rate)
select 'aaaaaaaa-0000-0000-0000-000000000001', 'aaaaaaaa-5000-0000-0000-000000000001', i.id, 'kg',
       case when i.name = 'Rice' then 80 else 30 end
from public.items i where i.name in ('Rice', 'Tomato');

-- Test helpers
create temp table t_ids (k text primary key, id uuid not null);
grant select, insert on t_ids to authenticated;

create function pg_temp.ref(p_key text) returns uuid language sql security definer as
  $$ select id from t_ids where k = p_key $$;
create function pg_temp.item(p_name text) returns uuid language sql security definer as
  $$ select id from public.items where organisation_id = 'aaaaaaaa-0000-0000-0000-000000000001' and name = p_name $$;
create function pg_temp.tags(p_item text) returns bigint language sql security definer as
  $$ select count(*) from public.item_outlet_vendors
     where outlet_id = 'aaaaaaaa-0000-0000-0000-0000000000a1' and item_id = pg_temp.item(p_item) $$;
create function pg_temp.preferred(p_item text) returns uuid language sql security definer as
  $$ select preferred_vendor_id from public.item_outlet_settings
     where outlet_id = 'aaaaaaaa-0000-0000-0000-0000000000a1' and item_id = pg_temp.item(p_item) $$;
create function pg_temp.draft(p_vendor uuid, p_item text) returns jsonb language sql as
  $$ select jsonb_build_array(jsonb_build_object('item_id', pg_temp.item(p_item), 'unit', 'kg', 'quantity', 5, 'rate', 30)) $$;

-- ---------------------------------------------------------------------------
-- The table, its sync row and triggers
-- ---------------------------------------------------------------------------
select ok(exists (select 1 from information_schema.tables where table_schema = 'public' and table_name = 'item_outlet_vendors'),
          'item_outlet_vendors exists');
select is((select direction from private.sync_tables where table_name = 'item_outlet_vendors'), 'down',
          'it syncs down');
select ok(exists (select 1 from pg_trigger where tgrelid = 'public.item_outlet_vendors'::regclass and tgname = 'bump_sync_version'),
          'it has the bump_sync_version trigger');
select ok(exists (select 1 from pg_trigger where tgrelid = 'public.item_outlet_vendors'::regclass and tgname = 'record_tombstone'),
          'and the record_tombstone trigger');
select ok(exists (select 1 from pg_trigger where tgrelid = 'public.item_outlet_settings'::regclass and tgname = 'check_preferred_vendor'),
          'item_outlet_settings has the preferred vendor trigger');

-- ---------------------------------------------------------------------------
-- set_item_vendors
-- ---------------------------------------------------------------------------
set local role authenticated;
set local request.jwt.claims to '{"sub":"33333333-3333-3333-3333-333333333333","role":"authenticated"}';

select throws_ok($$
  select public.set_item_vendors('aaaaaaaa-0000-0000-0000-0000000000a1', pg_temp.item('Rice'),
    array['aaaaaaaa-5000-0000-0000-000000000001']::uuid[], 'aaaaaaaa-5000-0000-0000-000000000001')
$$, '42501', null, 'a storekeeper cannot set an item''s vendors');

set local request.jwt.claims to '{"sub":"11111111-1111-1111-1111-111111111111","role":"authenticated"}';

select lives_ok($$
  select public.set_item_vendors('aaaaaaaa-0000-0000-0000-0000000000a1', pg_temp.item('Rice'),
    array['aaaaaaaa-5000-0000-0000-000000000001', 'aaaaaaaa-5000-0000-0000-000000000002']::uuid[],
    'aaaaaaaa-5000-0000-0000-000000000001')
$$, 'the owner tags rice with V1 and V2, V1 preferred');
select is(pg_temp.tags('Rice'), 2::bigint, 'rice has two tags');
select is(pg_temp.preferred('Rice'), 'aaaaaaaa-5000-0000-0000-000000000001'::uuid, 'V1 is preferred');
update public.item_outlet_settings set reorder_level = 20000
where outlet_id = 'aaaaaaaa-0000-0000-0000-0000000000a1' and item_id = pg_temp.item('Rice');

select throws_ok($$
  select public.set_item_vendors('aaaaaaaa-0000-0000-0000-0000000000a1', pg_temp.item('Rice'),
    array['aaaaaaaa-5000-0000-0000-000000000001']::uuid[], 'aaaaaaaa-5000-0000-0000-000000000002')
$$, '22023', null, 'a preferred vendor that is not in the list is refused');
select throws_ok($$
  select public.set_item_vendors('aaaaaaaa-0000-0000-0000-0000000000a1', pg_temp.item('Rice'),
    '{}'::uuid[], 'aaaaaaaa-5000-0000-0000-000000000001')
$$, '22023', null, 'a preferred vendor with an empty list is refused');

select throws_ok($$
  select public.set_item_vendors('aaaaaaaa-0000-0000-0000-0000000000a1', pg_temp.item('Rice'),
    array['aaaaaaaa-5000-0000-0000-000000000001', 'bbbbbbbb-5000-0000-0000-000000000001']::uuid[],
    'aaaaaaaa-5000-0000-0000-000000000001')
$$, '22023', null, 'another organisation''s vendor is refused');
select throws_ok($$
  select public.set_item_vendors('aaaaaaaa-0000-0000-0000-0000000000a1', pg_temp.item('Tomato'),
    array['aaaaaaaa-5000-0000-0000-000000000003', 'aaaaaaaa-5000-0000-0000-000000000001']::uuid[],
    'aaaaaaaa-5000-0000-0000-000000000001')
$$, '22023', 'V3 is inactive; activate it before adding it', 'a vendor that is inactive and not already tagged is refused');
select throws_ok($$
  select public.set_item_vendors('aaaaaaaa-0000-0000-0000-0000000000a1', pg_temp.item('Rice'),
    array['aaaaaaaa-5000-0000-0000-000000000001']::uuid[], null)
$$, '22023', null, 'no preferred vendor while the list has an active vendor is refused');
select throws_ok($$
  select public.set_item_vendors('aaaaaaaa-0000-0000-0000-0000000000a1', '99999999-0000-0000-0000-000000000000',
    array['aaaaaaaa-5000-0000-0000-000000000001']::uuid[], 'aaaaaaaa-5000-0000-0000-000000000001')
$$, 'P0002', null, 'an unknown item is not found');

-- Review focus 1: a tagged vendor is deactivated, and the tab is saved again.
select lives_ok($$
  select public.set_item_vendors('aaaaaaaa-0000-0000-0000-0000000000a1', pg_temp.item('Tomato'),
    array['aaaaaaaa-5000-0000-0000-000000000002']::uuid[], 'aaaaaaaa-5000-0000-0000-000000000002')
$$, 'tomato is tagged with V2 alone');
reset role;
update public.vendors set is_active = false where id = 'aaaaaaaa-5000-0000-0000-000000000002';
set local role authenticated;
select throws_ok($$
  select public.save_purchase_order(null, 'aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001',
    'aaaaaaaa-0000-0000-0001-0000000000a1', pg_temp.draft(null, 'Tomato'))
$$, '22023', null, 'with its only tagged vendor deactivated, tomato still can''t be bought from V1');
select lives_ok($$
  select public.set_item_vendors('aaaaaaaa-0000-0000-0000-0000000000a1', pg_temp.item('Tomato'),
    array['aaaaaaaa-5000-0000-0000-000000000002', 'aaaaaaaa-5000-0000-0000-000000000001']::uuid[],
    'aaaaaaaa-5000-0000-0000-000000000001')
$$, 'saving again keeps the deactivated V2 and adds V1, with V1 preferred');
select is(pg_temp.tags('Tomato'), 2::bigint, 'tomato keeps both tags');
select throws_ok($$
  select public.set_item_vendors('aaaaaaaa-0000-0000-0000-0000000000a1', pg_temp.item('Tomato'),
    array['aaaaaaaa-5000-0000-0000-000000000002', 'aaaaaaaa-5000-0000-0000-000000000001']::uuid[],
    'aaaaaaaa-5000-0000-0000-000000000002')
$$, '22023', null, 'an inactive vendor can''t be preferred');
reset role;
update public.vendors set is_active = true where id = 'aaaaaaaa-5000-0000-0000-000000000002';
set local role authenticated;
set local request.jwt.claims to '{"sub":"11111111-1111-1111-1111-111111111111","role":"authenticated"}';

select throws_ok($$
  update public.item_outlet_settings set preferred_vendor_id = 'aaaaaaaa-5000-0000-0000-000000000004'
  where outlet_id = 'aaaaaaaa-0000-0000-0000-0000000000a1' and item_id = pg_temp.item('Rice')
$$, '22023', null, 'a preferred vendor that is not tagged is refused by the trigger');

-- ---------------------------------------------------------------------------
-- Orders
-- ---------------------------------------------------------------------------
select throws_ok($$
  select public.save_purchase_order(null, 'aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001',
    'aaaaaaaa-0000-0000-0001-0000000000a1', pg_temp.draft(null, 'Salt'))
$$, '22023', 'Salt isn''t supplied by V1 at this outlet', 'an untagged item can''t be ordered');

select throws_ok($$
  select public.save_purchase_order(null, 'aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000004',
    'aaaaaaaa-0000-0000-0001-0000000000a1', pg_temp.draft(null, 'Tomato'))
$$, '22023', 'Tomato isn''t supplied by V4 at this outlet', 'a tagged item can''t be ordered from another vendor');
select lives_ok($$
  insert into t_ids select 'poT', public.save_purchase_order(null, 'aaaaaaaa-0000-0000-0000-0000000000a1',
    'aaaaaaaa-5000-0000-0000-000000000001', 'aaaaaaaa-0000-0000-0001-0000000000a1', pg_temp.draft(null, 'Tomato'))
$$, 'but it can be ordered from a tagged vendor');

-- Review focus 4: a draft saved before the tags changed is refused on submit.
select lives_ok($$
  insert into t_ids select 'poR', public.save_purchase_order(null, 'aaaaaaaa-0000-0000-0000-0000000000a1',
    'aaaaaaaa-5000-0000-0000-000000000002', 'aaaaaaaa-0000-0000-0001-0000000000a1', pg_temp.draft(null, 'Rice'))
$$, 'a draft for rice from V2 is saved');
do $$ begin perform public.set_item_vendors('aaaaaaaa-0000-0000-0000-0000000000a1', pg_temp.item('Rice'),
  array['aaaaaaaa-5000-0000-0000-000000000001']::uuid[], 'aaaaaaaa-5000-0000-0000-000000000001'); end $$;
select throws_ok($$ select public.submit_purchase_order(pg_temp.ref('poR')) $$,
  '22023', 'Rice isn''t supplied by V2 at this outlet', 'submitting it after rice was retagged to V1 alone is refused');
do $$ begin perform public.set_item_vendors('aaaaaaaa-0000-0000-0000-0000000000a1', pg_temp.item('Rice'),
  array['aaaaaaaa-5000-0000-0000-000000000001', 'aaaaaaaa-5000-0000-0000-000000000002']::uuid[],
  'aaaaaaaa-5000-0000-0000-000000000001'); end $$;
select lives_ok($$ select public.submit_purchase_order(pg_temp.ref('poR')) $$,
  'once V2 is tagged again, the draft submits');

-- ---------------------------------------------------------------------------
-- Receipts
-- ---------------------------------------------------------------------------
set local request.jwt.claims to '{"sub":"11111111-1111-1111-1111-111111111111","role":"authenticated"}';

select throws_ok($$
  select public.post_goods_receipt('aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001',
    'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object('item_id', pg_temp.item('Salt'), 'unit', 'kg', 'quantity', 5, 'rate', 20)))
$$, '22023', 'Salt isn''t supplied by V1 at this outlet. Add the vendor on the item''s This outlet tab.',
  'a purchase without an order of an untagged item is refused');
select lives_ok($$
  select public.post_goods_receipt('aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001',
    'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object('item_id', pg_temp.item('Tomato'), 'unit', 'kg', 'quantity', 5, 'rate', 30)))
$$, 'and of a tagged item is accepted');

-- Extra items on an order's receipt. Rice is tagged for V1, Salt is not.
select lives_ok($$
  select public.submit_purchase_order(pg_temp.ref('poT'));
  select public.decide_purchase_order(pg_temp.ref('poT'), true, 'OK')
$$, 'an order for tomato from V1 is approved');
select lives_ok($$
  select public.post_goods_receipt('aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001',
    'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object('item_id', pg_temp.item('Rice'), 'unit', 'kg', 'quantity', 2, 'rate', 80)),
    pg_temp.ref('poT'))
$$, 'an extra item that V1 supplies is accepted on the receipt');
select throws_ok($$
  select public.post_goods_receipt('aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001',
    'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object('item_id', pg_temp.item('Salt'), 'unit', 'kg', 'quantity', 2, 'rate', 20)),
    pg_temp.ref('poT'))
$$, '22023', null, 'an extra item that V1 does not supply is refused');

-- A line against an order line is not checked again.
do $$ begin perform public.set_item_vendors('aaaaaaaa-0000-0000-0000-0000000000a1', pg_temp.item('Tomato'),
  array['aaaaaaaa-5000-0000-0000-000000000002']::uuid[], 'aaaaaaaa-5000-0000-0000-000000000002'); end $$;
select lives_ok($$
  select public.post_goods_receipt('aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000001',
    'aaaaaaaa-0000-0000-0001-0000000000a1',
    jsonb_build_array(jsonb_build_object(
      'purchase_order_line_id', (select id from public.purchase_order_lines where purchase_order_id = pg_temp.ref('poT')),
      'quantity', 5)),
    pg_temp.ref('poT'))
$$, 'after tomato is retagged to V2, the V1 order line can still be received');

-- ---------------------------------------------------------------------------
-- Reorder suggestions
-- ---------------------------------------------------------------------------
-- Rice has a reorder level of 20 kg and no stock. Only V1 has a price.
do $$ begin perform public.set_item_vendors('aaaaaaaa-0000-0000-0000-0000000000a1', pg_temp.item('Rice'),
  array['aaaaaaaa-5000-0000-0000-000000000002']::uuid[], 'aaaaaaaa-5000-0000-0000-000000000002'); end $$;
select is((select vendor_id from public.reorder_suggestions('aaaaaaaa-0000-0000-0000-0000000000a1')
           where item_id = pg_temp.item('Rice')),
          null::uuid, 'rice tagged to V2, which has no price, suggests no vendor');
reset role;
insert into public.vendor_items (organisation_id, vendor_id, item_id, price_unit, rate)
values ('aaaaaaaa-0000-0000-0000-000000000001', 'aaaaaaaa-5000-0000-0000-000000000002', pg_temp.item('Rice'), 'kg', 90);
set local role authenticated;
set local request.jwt.claims to '{"sub":"11111111-1111-1111-1111-111111111111","role":"authenticated"}';
select is((select vendor_id from public.reorder_suggestions('aaaaaaaa-0000-0000-0000-0000000000a1')
           where item_id = pg_temp.item('Rice')),
          'aaaaaaaa-5000-0000-0000-000000000002'::uuid, 'once V2 has a price, it is suggested');

-- Review focus 3: removing every vendor.
select lives_ok($$
  select public.set_item_vendors('aaaaaaaa-0000-0000-0000-0000000000a1', pg_temp.item('Rice'), '{}'::uuid[], null)
$$, 'every vendor can be removed from rice');
select is(pg_temp.tags('Rice'), 0::bigint, 'rice has no tags');
select ok(pg_temp.preferred('Rice') is null, 'and no preferred vendor');
select throws_ok($$
  select public.save_purchase_order(null, 'aaaaaaaa-0000-0000-0000-0000000000a1', 'aaaaaaaa-5000-0000-0000-000000000002',
    'aaaaaaaa-0000-0000-0001-0000000000a1', pg_temp.draft(null, 'Rice'))
$$, '22023', null, 'so rice can''t be ordered');
select is((select vendor_id from public.reorder_suggestions('aaaaaaaa-0000-0000-0000-0000000000a1')
           where item_id = pg_temp.item('Rice')),
          null::uuid, 'and reorder suggests no vendor for it');

-- ---------------------------------------------------------------------------
-- Isolation
-- ---------------------------------------------------------------------------
set local request.jwt.claims to '{"sub":"22222222-2222-2222-2222-222222222222","role":"authenticated"}';
select is((select count(*)::int from public.item_outlet_vendors), 0, 'another organisation sees no tags');

select * from finish();
rollback;

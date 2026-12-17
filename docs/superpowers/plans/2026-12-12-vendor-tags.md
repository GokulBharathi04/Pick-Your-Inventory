# Vendor tags on items Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Each item can be bought, at each outlet, only from the vendors tagged on it. An untagged item can't be bought at all.

**Architecture:**
- **Database:** a new migration adds `item_outlet_vendors`, a `set_item_vendors` function and a `private.vendor_supplies` check, and a trigger keeps the preferred vendor among the tags. The functions that save and submit orders, post receipts and suggest reorders apply the check.
- **App:** the item's This outlet tab gets a Vendors field. The order form, receipts and the Reorder screen filter by the tags through one small shared loader.

**Tech Stack:** Supabase Postgres 17 (plpgsql), pgTAP; React + TypeScript + Vite + Tailwind 4.

**Spec:** `docs/superpowers/specs/2026-12-12-vendor-tags-design.md`

## Global Constraints

- **Commits:** none without the user's approval (CLAUDE.md). Work stays uncommitted on `inventory/vendor-tags`. At the end the controller shows the changes, gets a yes, commits, opens a PR into `dev` and waits for the checks.
- **Migration:** a new file, `supabase/migrations/20261212171500_vendor_tags.sql`. Merged migrations are never edited.
- **Redefined functions:** each is copied from its latest version with only the vendor check added:
  - `save_purchase_order` and `reorder_suggestions` from `20261125124500`
  - `submit_purchase_order` from `20261209160000`
  - `post_goods_receipt` from `20261210063000`
- **Database rules:**
  - SECURITY DEFINER with `set search_path = ''`.
  - Revoke from `public` and `anon`; grant execute to `authenticated`.
  - Error codes: 42501, 22023, 55000, P0002.
  - RLS on the new table, with a sync `down` row and the `bump_sync_version` and `record_tombstone` triggers.
- **Exact copy:**
  - "Vendors"
  - "Add vendor"
  - "(inactive)"
  - "Only these vendors can supply this item here. An item with no vendors can't be ordered."
  - "Preferred: used for reorder suggestions"
  - "<vendor> doesn't supply this item here"
  - "No items are tagged for <vendor> here. Add vendors on an item's This outlet tab."
  - "<item> isn't supplied by <vendor> at this outlet"
  - "Add the vendor on the item's This outlet tab."
  - "No vendor tagged"
  - "Choose a vendor first" (added by the plan: the Item select waits for a vendor, since the list depends on it)
- **Test commands:**
  - Database: `bash /home/claude/harness/run.sh`. Every file must print `# All N tests passed`.
  - Web: `/opt/npm-tools/node_modules/.bin/tsc -p /home/claude/webcheck/tsconfig.json --noEmit`, then `cd /home/claude/webcheck && bun build.ts && bash reset.sh && node e2e.mjs && node purchasing.mjs && node menu.mjs && node procurement.mjs`. Every step must print `ok`.

## Review Focus

1. **Saving the This outlet tab while a tagged vendor is deactivated.** The save must succeed and keep the tag. The ★ can't stay on the inactive vendor. Test in Task 1.
2. **Changing the vendor on an order form after lines are filled.** Lines the new vendor doesn't supply get the hint, and Save stays blocked until they're fixed. Test in Task 2.
3. **Removing every vendor from an item.** The ★ clears, the item disappears from order forms, and Reorder says "No vendor tagged". Tests in Tasks 1 and 2.
4. **A draft saved before its tags changed.** Submitting it is refused with the item and vendor named. Test in Task 1.
5. **An order line or a receipt line from another organisation's vendor or item.** The existing cross-organisation errors (42501 or 22023) must come before the new check, so their codes don't change. Test in Task 1 (the existing tests stay green).

---

### Task 1: Database — tags, the check, and where it applies

**Files:**
- Create: `supabase/migrations/20261212171500_vendor_tags.sql`
- Create: `supabase/tests/database/vendor_tags.test.sql`
- Modify: `supabase/tests/database/supply_chain.test.sql` and `supabase/tests/database/procurement_gaps.test.sql`.
  - In each fixture block, as postgres, insert `item_outlet_vendors` rows for every outlet, item and vendor combination the file's orders and receipts use. Find them from its `save_purchase_order` and `post_goods_receipt` calls.
  - Insert the tags **before** the `item_outlet_settings` insert that sets `preferred_vendor_id`, or the new trigger refuses it.
  - Items and vendors created later in the file are tagged as the owner with `public.set_item_vendors`.
  - No assertion changes. Only `plan()` counts change, and only if tests are added.

**Interfaces:**
- **Produces table `public.item_outlet_vendors`:** columns `(organisation_id uuid, outlet_id uuid, item_id uuid, vendor_id uuid, created_at timestamptz default now(), sync_version bigint)`.
  - Primary key `(outlet_id, item_id, vendor_id)`.
  - Composite foreign keys with `organisation_id` to outlets, items and vendors.
  - Index on `(outlet_id, vendor_id)`.
  - Select policy: the same expression as `item_outlet_settings` (`outlet_ids_with('masters.view')` or `org_ids_with('masters.edit')`).
  - Grants: `select` to `authenticated` only.
- **Produces `public.set_item_vendors(p_outlet_id uuid, p_item_id uuid, p_vendor_ids uuid[], p_preferred_vendor_id uuid) returns void`.** Error codes:
  - **42501:** the caller lacks masters edit in the item's organisation.
  - **P0002:** outlet or item not found.
  - **22023:**
    - a vendor isn't in that organisation
    - a vendor isn't already tagged and is inactive
    - the preferred vendor isn't an active vendor in the list
    - the preferred vendor is null while the list has an active vendor
  - It replaces the tags and sets `item_outlet_settings.preferred_vendor_id`, creating the settings row with `is_stocked = true` if missing.
- **Produces `private.vendor_supplies(p_outlet_id uuid, p_item_id uuid, p_vendor_id uuid) returns boolean`:** true only when that tag exists. It is stable, and is not exposed through the API.
- **Produces a trigger `before insert or update of preferred_vendor_id on public.item_outlet_settings`:** it raises 22023 when `preferred_vendor_id` isn't null and isn't tagged for that outlet and item.
- **Backfill:** `insert into item_outlet_vendors select organisation_id, outlet_id, item_id, preferred_vendor_id from item_outlet_settings where preferred_vendor_id is not null`. It runs before the trigger is created.
- **The check inside the redefined functions** raises 22023 with the message `format('%s isn''t supplied by %s at this outlet', item name, vendor name)`. In `post_goods_receipt` the message ends with ` Add the vendor on the item's This outlet tab.`. It runs after every existing check on the line, just before the line is written.
  - **`save_purchase_order`:** every line.
  - **`submit_purchase_order`:** every line of the order.
  - **`post_goods_receipt`:** only lines with no `purchase_order_line_id`.
  - **`reorder_suggestions`:** adds `and private.vendor_supplies(p_outlet_id, n.item_id, v.vendor_id)` to the vendor lookup.

- [ ] **Step 1: Write the failing tests in `vendor_tags.test.sql`.**
  - **Fixture:** copy the house fixture style from `procurement_gaps.test.sql`:
    - two organisations, owner alice, storekeeper sam, outlet a1 with store a1
    - items Rice, Tomato and Salt
    - vendors V1, V2, V3 (inactive) and V4 (active, never tagged), and Bob's organisation with its own vendor BobVendor
    - V1 has current prices for Rice and Tomato. V2 has none to start with.
  - **Assertions, in order:**
    1. `select has_table('public', 'item_outlet_vendors')` style checks with `ok(exists …)`: the sync row has direction `down`, and both triggers exist.
    2. As sam: `throws_ok(set_item_vendors(a1, Rice, array[V1], V1), '42501')`.
    3. As alice:
       - `lives_ok(set_item_vendors(a1, Rice, array[V1, V2], V1))`
       - `is(count tags for Rice, 2)`
       - `is(preferred of Rice, V1)`
       - set Rice's `reorder_level` to 20000 with a plain update (used in 14)
    4. As alice: `throws_ok(set_item_vendors(a1, Rice, array[V1], V2), '22023')` (preferred not in the list) and `throws_ok(set_item_vendors(a1, Rice, '{}', V1), '22023')`.
    5. As alice:
       - `throws_ok(set_item_vendors(a1, Rice, array[V1, BobVendor], V1), '22023')`
       - `throws_ok(set_item_vendors(a1, Tomato, array[V3inactive], V3inactive), '22023')`. V3 is created inactive.
    6. **Review Focus 1:**
       - Tag Tomato with `{V2}`, preferred V2. Then deactivate V2 as postgres.
       - `throws_ok(save_purchase_order(Tomato from V1), '22023')`: a deactivated vendor's tag still limits the item.
       - As alice, `lives_ok(set_item_vendors(a1, Tomato, array[V2, V1], V1))`, then `is(count tags for Tomato, 2)`.
       - `throws_ok(set_item_vendors(a1, Tomato, array[V2, V1], V2), '22023')`: an inactive vendor can't be preferred.
       - Reactivate V2 afterwards.
    7. As alice: `throws_ok($$ update item_outlet_settings set preferred_vendor_id = <untagged vendor> … $$, '22023')`.
    8. **Untagged item:** create item Salt with no tags. `throws_ok(save_purchase_order(… Salt from V1 …), '22023', 'Salt isn''t supplied by V1 at this outlet')`.
    9. **Tagged item, wrong vendor:** Tomato is tagged `{V2, V1}`. `throws_ok(save_purchase_order(Tomato from V4), '22023')`, and `lives_ok` from V1.
    10. **Review Focus 4:**
        - Save a draft for Rice from V2, then retag Rice to `{V1}`.
        - `throws_ok(submit_purchase_order(draft), '22023')`.
        - Retag back.
    11. **Direct receipt:** `throws_ok(post_goods_receipt(no order, Salt from V1), '22023')` and `lives_ok(post_goods_receipt(no order, Tomato from V1, rate 30))`.
    12. **Extra item:**
        - Raise and approve an order for Tomato from V1.
        - A receipt against it with an extra Rice line: Rice is tagged `{V1}`, so `lives_ok`.
        - The same with an extra Salt line: `throws_ok(…, '22023')`.
    13. **Order line not re-checked:** retag Tomato to `{V2}`, then `lives_ok(post_goods_receipt(against the V1 order line))`.
    14. **Reorder:**
        - Rice has reorder_level 20000 and no stock.
        - Retag Rice to `{V2}`, with only V1 having a price.
        - `is((select vendor_id from reorder_suggestions(a1) where item_id = Rice), null)`. Then give V2 a price, and the result is V2.
    15. **Review Focus 3:**
        - `lives_ok(set_item_vendors(a1, Rice, '{}', null))`
        - `is(count tags, 0)`
        - `ok(preferred is null)`
        - `throws_ok(save_purchase_order(Rice from V2), '22023')`
    16. **Isolation:** as Bob, `is(count(*) from item_outlet_vendors, 0)`.
    17. **Backfill:** this can't run in the test, because the migration has already run. Assert instead that no settings row has a preferred vendor that isn't tagged: `is((select count(*) from item_outlet_settings s where preferred_vendor_id is not null and not exists (…)), 0)`. This holds before any test rows are added.
- [ ] **Step 2: Run** `bash /home/claude/harness/run.sh`. Expected: `vendor_tags` fails (the table doesn't exist), and the other files pass.
- [ ] **Step 3: Write the migration** to the Interfaces above.
- [ ] **Step 4: Run** the harness. Expected: `vendor_tags` passes. `supply_chain` and `procurement_gaps` now fail, because their fixtures have no tags.
- [ ] **Step 5: Add the fixture tags** described under Files.
- [ ] **Step 6: Run** the harness. Expected: every file prints `# All N tests passed`.

### Task 2: Web — Vendors field, filtered pickers, Reorder text, walkthroughs, notes

**Files:**
- Create: `apps/web/src/lib/vendorTags.ts`
- Modify:
  - `apps/web/src/lib/types.ts`
  - `apps/web/src/pages/Items.tsx` (the This outlet tab component, around line 276)
  - `apps/web/src/pages/PurchaseOrders.tsx` (the order form's `itemFilter` and line hints, around lines 140–220)
  - `apps/web/src/pages/Receipts.tsx` (the `ItemSelect` filter for "Without an order" and extra items)
  - `apps/web/src/pages/Reorder.tsx` (the Vendor column, line 88)
  - `CLAUDE.md`, in "Planning stock and departments":
    - add the line "Items are bought only from vendors tagged on them per outlet (`item_outlet_vendors`, set with `set_item_vendors`); an untagged item can't be ordered or received without an order; the preferred vendor must be one of the tags."
    - append "from a vendor tagged for them" to the "More than ordered, and items not on the order, are always accepted" line
- Modify (local rig, outside the repo):
  - `/home/claude/webcheck/e2e.mjs`: the step "items: reorder level and preferred vendor for Rice" now uses `pick(dialog(), 'Add vendor', 'Koyambedu Fresh')` in place of `'Preferred vendor'`.
  - `/home/claude/webcheck/purchasing.mjs`: straight after "vendors: codes are given automatically", add the step `items: tag vendors`. It uses a helper `tagVendor(itemCellName, vendorName)` that goes to `/items`, opens the item, opens This outlet, picks "Add vendor", clicks "Save for this outlet", waits for the toast and closes the dialog. The tags it adds:
    - Whole chicken → Royal Poultry
    - Tomato → Koyambedu Fresh
    - Onion → Koyambedu Fresh
    - Rice already has Koyambedu Fresh from e2e

**Interfaces:**
- Consumes Task 1: `set_item_vendors(p_outlet_id, p_item_id, p_vendor_ids, p_preferred_vendor_id)`, and the table `item_outlet_vendors` readable by `authenticated`.
- **Produces in `types.ts`:** `ItemOutletVendor = { organisation_id: string; outlet_id: string; item_id: string; vendor_id: string; created_at: string }`.
- **Produces in `vendorTags.ts`:** `useVendorTags(outletId: string | null): { loading: boolean; supplies(itemId: string, vendorId: string): boolean; vendorsOf(itemId: string): string[]; anyFor(vendorId: string): boolean; reload(): void }`. It is built on the existing `useLoad` and `run` helpers, with one select on `item_outlet_vendors` filtered by `outlet_id`.
- **Items → This outlet:**
  - A `<Field label="Vendors">` holding the chips. Each chip shows the vendor name, plus " (inactive)" when the vendor is inactive, in which case it is greyed.
  - Each chip has a ★ button. Its `aria-label` is `${name} is preferred` when it is the preferred vendor, otherwise `Make ${name} preferred`, and its `title` is "Preferred: used for reorder suggestions". The ★ is disabled on an inactive chip.
  - Each chip has an ✕ button with `aria-label` `Remove ${name}`.
  - A `<Field label="Add vendor">` holding a `Select` of active, untagged vendors. Picking one adds a chip at once.
  - The hint text is fixed copy.
  - **★ rules:** the first vendor added becomes preferred. Removing the preferred vendor moves the ★ to the first active chip left. With no active chip, preferred is null.
  - **Save:** call `rpc('set_item_vendors', …)` first, then write the other settings with `preferred_vendor_id` left out of the update.
- **Order form:**
  - With no vendor chosen, the Item select is disabled, with the placeholder "Choose a vendor first".
  - `itemFilter` requires `supplies(i.id, vendorId)` as well as the location test. "Show all items" lifts only the location test.
  - When `!anyFor(vendorId)`, show the fixed notice "No items are tagged for <vendor> here. Add vendors on an item's This outlet tab."
  - A line whose item fails `supplies` gets the hint "<vendor> doesn't supply this item here", and the Save buttons are disabled while any such line exists.
- **Receipts:** the same disabled-until-vendor rule and the same `supplies` filter, for "Without an order" lines and for "Add an item that wasn't ordered".
- **Reorder:** the Vendor column shows `ref.vendor(r.vendor_id)?.name`. Without a vendor it shows "No price" when `vendorsOf(r.item_id).length > 0`, otherwise "No vendor tagged".

- [ ] **Step 1: Write the browser steps (RED).**
  - **e2e:** the Rice step change above.
  - **purchasing.mjs:**
    - `items: tag vendors`, as above.
    - `items: two vendors and the star`:
      - Open Rice's This outlet tab and add Royal Poultry.
      - Click `Make Royal Poultry preferred` and save.
      - Reopen and wait for the button `Royal Poultry is preferred`.
      - Click `Make Koyambedu Fresh preferred` and save.
    - `orders: only tagged items are offered`:
      - New purchase order, vendor Royal Poultry, deliver to Main store.
      - The Item select's options include "Whole chicken" and "Rice", and not "Tomato (VEG-TOM)".
      - Tick "Show all items". The options still don't include "Tomato (VEG-TOM)".
      - Cancel.
    - `orders: changing the vendor flags lines it doesn't supply` (Review Focus 2):
      - New order from Koyambedu Fresh with Tomato 5 kg.
      - Change the vendor to Royal Poultry.
      - Wait for the hint "Royal Poultry doesn't supply this item here".
      - Check that "Save draft" is disabled, then cancel.
    - `items: no vendors means no ordering` (Review Focus 3):
      - On Onion's This outlet tab, click `Remove Koyambedu Fresh` and save.
      - On `/reorder`, a row for Onion shows "No vendor tagged". Give Onion a reorder level in the same step if the rig has none.
      - Re-add Koyambedu Fresh and save.
- [ ] **Step 2: Run** a reset, then `node e2e.mjs`. Expected: FAIL at the Rice step, because the field "Add vendor" doesn't exist yet.
- [ ] **Step 3: Implement** the interfaces above and update the CLAUDE.md lines.
- [ ] **Step 4: Run** tsc, the build, a reset, then all four walkthroughs. Expected:
  - every step `ok` and no console errors
  - the existing purchasing and procurement steps unchanged and green
  - screenshots of the Vendors field and the order-form notice checked by eye

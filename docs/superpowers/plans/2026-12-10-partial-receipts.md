# Partial receipts Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A receipt against an order leaves whatever hasn't arrived on order by default, labels itself partial or completing, and closes the order short only when the receiver ticks "Final delivery".

**Architecture:** A new migration recreates `post_goods_receipt` with `p_final_delivery` in place of `p_keep_open`. It also adds `goods_receipts.is_partial` and widens `close_purchase_order`. The receive screen swaps the tick, and the receipts list and detail show a partial or completing badge.

**Tech Stack:** Supabase Postgres 17 (plpgsql), pgTAP; React + TypeScript + Vite + Tailwind 4.

**Spec:** `docs/superpowers/specs/2026-12-10-partial-receipts-design.md`

## Global Constraints

- **Commits:** none without the user's approval (CLAUDE.md). Work stays uncommitted on `inventory/partial-receipts`. At the end the controller shows the changes, gets a yes, commits, opens a PR into `dev` and waits for the checks.
- **Migration:** a new file `supabase/migrations/20261210063000_partial_receipts.sql`. Never edit merged migrations (`20261125124500_*` and `20261209160000_*` are merged).
- **Database rules:** `security definer` with `set search_path = ''`; revoke from `public` and `anon`, grant execute to `authenticated`; error codes 42501, 22023, 55000, P0002.
- **Exact UI copy:**
  - Notice: "Less than was ordered has come. The rest stays on order for a later delivery."
  - Tick: "Final delivery — the rest won't come"
  - Toast endings: "The rest stays on order." / "The order is closed; the rest is no longer expected."
  - Badges: "Partial receipt" / "Completes the order"
- **Test commands:**
  - Database: `bash /home/claude/harness/run.sh` (every file must print `# All N tests passed`).
  - Web: `/opt/npm-tools/node_modules/.bin/tsc -p /home/claude/webcheck/tsconfig.json --noEmit`; then `cd /home/claude/webcheck && bun build.ts && bash reset.sh && node e2e.mjs && node purchasing.mjs && node menu.mjs && node procurement.mjs`.

## Review Focus

1. **Second receipt completes a partial line:** 6 of 10 kg first, then 4 kg. The order becomes `received` and the second receipt is labelled "Completes the order". Test in Task 1.
2. **Final delivery ticked when nothing is short:** the order is simply `received`, not closed, and has no close reason. Test in Task 1.
3. **Receipt of extra items only against an open order:** the order status is unchanged, and `is_partial` reflects that the order is still open (true). Test in Task 1.
4. **Voiding a partial receipt:** the order goes back to `approved` with nothing received, and nothing gets closed. Test in Task 1.
5. **An order left `approved` with only rejections:** a manager can close it short, and it can't be cancelled. Test in Task 1.

---

### Task 1: Database — rest stays open by default; final delivery closes; partial label

**Files:**
- Create: `supabase/migrations/20261210063000_partial_receipts.sql`
- Modify: `supabase/tests/database/supply_chain.test.sql`
  - `grn1` (line 188): drop `p_keep_open => true` — leaving the rest open is now the default; assertions unchanged.
  - `grn3` (the short chicken/rice delivery asserted at lines 430–444): add `p_final_delivery => true`, so the close-short, close-reason, on-order and void-reopens assertions keep their meaning.
  - Lines 224–227 follow the manager's `close_purchase_order` and stay as they are.
- Modify: `supabase/tests/database/procurement_gaps.test.sql` (fixture: Rice by kg at ₹80; Tomato by 10 kg crate at ₹400, pack size `aaaaaaaa-4000-0000-0000-000000000001`; Oil has no vendor price, so order it only as an extra item with a `rate`)
  - `grn1` (line 146): add `p_final_delivery => true`. Line 156 stays 'closed', and its description becomes 'final delivery with rejected goods closes the order short'. Downstream sections depend on this state.
  - `grn4` (line ~214, everything rejected on `po2`): no flag.
    - Line 225 becomes `is(po_status('po2'), 'approved', 'a delivery with everything rejected leaves the order open')`.
    - Add `is(is_partial grn4, true)`.
    - Then, as alice: `throws_ok(cancel_purchase_order(po2,…), '55000')`, `lives_ok(close_purchase_order(po2, 'Vendor stopped supplying'))`, `is(po_status('po2'), 'closed')` (Review Focus 5). Switch back to sam where the existing sign-off tests expect it.
  - `grn5` and `grn6` (lines 377 and 387): drop `p_keep_open => true` and reword the descriptions to say the default.
  - `grn7` (extra items only): add `is(is_partial grn7, true)` (Review Focus 3).
  - `grn8` (line ~402): add `p_final_delivery => true`. Add `ok(close_reason ~ '^Delivered short \(GRN-')` and `is(is_partial grn8, false)`. The existing void-reopens assertions stay.
  - Add section D (Step 1) before the final `finish()`, and update `plan(123)` to the new count.

**Interfaces:**
- Produces:
  - `goods_receipts.is_partial boolean` (null for receipts without an order). Comment: "Against an order: true if the order still had something open after this receipt." Add it to the `authenticated` select grant if that table's selects are column-listed.
  - `public.post_goods_receipt(p_outlet_id uuid, p_vendor_id uuid, p_location_id uuid, p_lines jsonb, p_purchase_order_id uuid default null, p_invoice_no text default null, p_invoice_date date default null, p_note text default null, p_received_at timestamptz default null, p_final_delivery boolean default false) returns uuid`
    - Drop the old signature `(uuid, uuid, uuid, jsonb, uuid, text, date, text, timestamptz, boolean)`, then create the new one and re-grant.
    - The body is copied from the latest definition in `20261209160000_procurement_gaps.sql`.
    - The close-short condition changes from "not keep_open" to "`p_final_delivery`".
    - After the status refresh (and any close), set `is_partial = (status in ('approved','partially_received'))` on the receipt when it is against an order.
  - `public.close_purchase_order(p_purchase_order_id uuid, p_reason text) returns void`, same signature. It now allows status `approved` when the order has at least one receipt that isn't void, as well as `partially_received`. Other errors are unchanged. Update the refusal text to "Only an order with something received can be closed short".

- [ ] **Step 1: Write the failing tests.** Add section D, "Partial receipts", as sam (storekeeper) unless noted. Alice raises and approves `po5`: Rice 10 kg + Tomato 2 crates. Assert on `received_in_base` and status rather than `planning_stock.on_order`, which sums every open order.
  - `missing lines stay on order`: receive only Rice 10 kg.
    - `is(po_status('po5'), 'partially_received')`
    - `is(received_in_base Tomato, 0)`
    - `is(is_partial, true)`
  - `a partial line stays open`: receive 1 crate of Tomato → `is(po_status('po5'), 'partially_received')`, `is(received_in_base Tomato, 10000)`, `is(is_partial, true)`.
  - `the next receipt completes it` (Review Focus 1): receive 1 crate of Tomato.
    - `is(po_status('po5'), 'received')`
    - `is(is_partial, false)`
    - `ok(close_reason is null)`
  - `final delivery with nothing short` (Review Focus 2): `po6` Rice 3 kg, receive 3 kg with `p_final_delivery => true` → `is(po_status,'received')`, `ok(close_reason is null)`, `is(is_partial,false)`.
  - `voiding a partial receipt` (Review Focus 4): `po7` Rice 10 kg, receive 6 kg (partial); alice voids it → `is(po_status('po7'),'approved')`, `ok(close_reason is null)`.
  - `receipts without an order have no label`: a direct receipt (Oil 1 l at rate 150, no order) → `ok(is_partial is null)`.
  - `the old parameter is gone`: `throws_ok($$ select public.post_goods_receipt(…, p_keep_open => true) $$)`. Any error code; the call must fail.
- [ ] **Step 2: Run** `bash /home/claude/harness/run.sh`. Expected: section D fails (no `is_partial`; `po5` closes on its first receipt).
- [ ] **Step 3: Implement the migration** and make the edits to the existing tests listed under Files.
- [ ] **Step 4: Run** the harness. Expected: every file prints `# All N tests passed`.

### Task 2: Web — final delivery tick, partial labels, walkthroughs, notes

**Files:**
- Modify:
  - `apps/web/src/pages/Receipts.tsx`: the receive form's short notice and tick, the RPC argument, the toast; list and detail badges.
  - `apps/web/src/lib/types.ts`: `GoodsReceipt.is_partial: boolean | null`.
  - `apps/web/src/pages/PurchaseOrders.tsx` (button at line ~303): show "Close this order short" for `partially_received`, and also for `approved` when the order has a receipt that isn't void. Use the receipts already loaded for the order, or a count query on `goods_receipts` (`purchase_order_id`, `voided_at is null`).
  - `CLAUDE.md`: the two "Planning stock and departments" lines on closing short, and the rejections line.
- Modify (local rig, outside the repo):
  - `/home/claude/webcheck/purchasing.mjs`: the step 'a short delivery closes the order' becomes 'a short delivery stays on order'. Expect the badge and toast "The rest stays on order.", and the order status "Part received".
  - `/home/claude/webcheck/procurement.mjs`: any step relying on close-by-default.
  - Add browser steps:
    - `final delivery closes the order`: tick "Final delivery — the rest won't come" → toast ends "The order is closed; the rest is no longer expected." and the order shows Closed short.
    - `missing lines stay on order`: receive one of two lines → the receipt shows "Partial receipt".

**Interfaces:**
- Consumes: Task 1's `p_final_delivery` and `goods_receipts.is_partial`.
- Receive form:
  - State `finalDelivery` (default false) replaces `keepOpen` and is passed as `p_final_delivery`.
  - When short, show an info `Notice` with the exact notice copy, then the exact tick.
  - Remove the amber warning.
- Badges:
  - In the receipts list (a column, or next to the GRN number) and the receipt detail header: `is_partial === true` → "Partial receipt" (amber or blue tone); `false` → "Completes the order" (green); `null` → nothing.
  - Shown on receipts that aren't void.

- [ ] **Step 1: Write the browser steps** above. Run `purchasing.mjs` and `procurement.mjs` after a reset. Expected: FAIL (old copy, no badge).
- [ ] **Step 2: Implement** the form, badges and types, and update the CLAUDE.md lines.
- [ ] **Step 3: Run** tsc, the build, a reset, then all four walkthroughs. Expected: every step `ok`, no console errors. Look at the screenshots of the receive form short notice and the badges.

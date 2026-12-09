# Procurement gaps Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Close the Module 4 gaps. Rejections at receipt, returns to vendor, sign-off for purchases without an order, auto-approval of small orders, sending orders (print/PDF and WhatsApp link), acknowledgement, delivery-note photos, and batch and expiry on receipt lines.

**Architecture:** One new migration adds the columns, two tables, the posting functions and a private file bucket. The web app gains a returns page, a print view and changes to the receipts, purchase orders and settings screens. Screens never write stock rows; they call posting functions.

**Tech Stack:** Supabase Postgres 17 (plpgsql, RLS, Storage), pgTAP; React + TypeScript + Vite + Tailwind 4.

**Spec:** `docs/superpowers/specs/2026-12-09-procurement-gaps-design.md`

## Global Constraints

- **Commits:** none without the user's approval (CLAUDE.md). Work stays uncommitted on `inventory/procurement-gaps`. After the final task, show the changes, get a clear yes, commit, push and open a PR into `dev`.
- **Migration:** one new file, `supabase/migrations/20261209160000_procurement_gaps.sql`. Never edit a merged migration.
- **Database rules:** RLS on every business table; column-level grants; `anon` gets nothing; posting only through `security definer` functions with `set search_path = ''`; error codes 42501 permission, 22023 validation, 55000 state, P0002 not found.
- **Synced tables** get `sync_version` plus the `bump_sync_version` trigger and a `private.sync_tables` row. Vendor returns and their lines are `up`, scope `outlet`.
- **Document number prefix** for vendor returns: `RTV` via `private.next_doc_no(outlet, 'rtv', 'RTV')`.
- **Reject reasons** (UI list, stored as text): Damaged, Poor quality, Wrong item, Expired, Short weight, Other.
- **Photos:** bucket `documents` (private); path `<organisation_id>/<outlet_id>/goods-receipts/<receipt_id>-<timestamp>.jpg`; resized to ≤1600 px on the long side, JPEG quality 0.7.
- **UI text:** sentence case, Indian number formatting (₹1,25,000), dates as DD MMM YYYY.
- **Test commands:**
  - Database: `bash /home/claude/harness/run.sh` (local PG16; prints `# All N tests passed` per file).
  - Web: `tsc -p /home/claude/webcheck/tsconfig.json --noEmit`, then `cd /home/claude/webcheck && bash reset.sh && bun build.ts && node e2e.mjs && node purchasing.mjs && node procurement.mjs`.

## Review Focus

1. **Weight-varying line fully rejected** (no pieces or weight entered, rejected > 0): it must post without error and add no stock. Test in Task 1.
2. **Return against a voided receipt:** refused. Test in Task 2.
3. **Photo upload fails after the receipt posted:** the receipt stays posted, the toast says the photo didn't attach, and the detail offers "Add photo". Test in Task 4 (simulated upload failure).
4. **Vendor with no WhatsApp number or phone:** the "Send on WhatsApp" button is disabled with the hint "Add the vendor's WhatsApp number". Test in Task 6.
5. **Order total exactly equal to the auto-approve limit:** approved, because the rule is ≤. Test in Task 3.

---

### Task 1: Receipts — rejections, batch and expiry, sign-off, photo (database)

**Files:**
- Create: `supabase/migrations/20261209160000_procurement_gaps.sql` (section 1)
- Create: `supabase/tests/database/procurement_gaps.test.sql`. Its fixture is copied from `supply_chain.test.sql` setup: alice owner A, bob owner B, sam storekeeper A1, Rice/Oil/Tomato, vendor Koyambedu Fresh with prices.
- Modify (local only, not in repo): `/home/claude/harness/supabase_stub.sql`. Add a `storage` schema stub: `storage.buckets(id text pk, name text, public bool)`, `storage.objects(id uuid, bucket_id text, name text, owner uuid)` with RLS enabled, and `storage.foldername(name text) returns text[]`.

**Interfaces:**
- Produces:
  - `goods_receipt_lines`: `rejected_quantity numeric not null default 0 check (>= 0)`, `reject_reason text`, `batch_no text`, `expiry_date date`. The `quantity` check is relaxed to `quantity >= 0`, plus `check (quantity > 0 or rejected_quantity > 0)`, plus `check (rejected_quantity = 0 or reject_reason is not null)`.
  - `goods_receipts`: `photo_path text`, `signed_off_by uuid`, `signed_off_at timestamptz`, `sign_off_note text`.
  - `post_goods_receipt`: same 10-argument signature; new line keys `rejected_quantity`, `reject_reason`, `batch_no`, `expiry_date`.
    - The skip rule becomes: skip a line only when accepted and rejected are both 0.
    - Accepted 0 means no ledger entry and no order credit.
    - For a weight-varying item with weight 0 and rejected > 0, no pieces or weight are required. Set `base_per_unit` to the unit's factor.
  - `public.sign_off_goods_receipt(p_receipt_id uuid, p_note text default null) returns void`. Needs `purchase.approve`.
  - `public.attach_goods_receipt_photo(p_receipt_id uuid, p_path text) returns void`. Needs `purchase.receive`. Refuses a path not starting `<org>/<outlet>/goods-receipts/` (22023).
  - Bucket `documents`:
    - insert into `storage.buckets` with `on conflict do nothing`.
    - Policies on `storage.objects`: `select` for folder[2] in `outlet_ids_with('purchase.view')`; `insert` for folder[2] in `outlet_ids_with('purchase.receive')`. Both also require folder[1] in `my_organisation_ids()` and `bucket_id = 'documents'`.

- [ ] **Step 1: Write the failing tests** in `procurement_gaps.test.sql`, section A:
  - `rejected part of a delivery`: against an approved PO for 20 kg Rice, sam posts `quantity 18, rejected_quantity 2, reject_reason 'Damaged'`.
    - `is(on_hand('Rice'), 18000)`
    - `is(received_in_base of the PO line, 18000)`
    - `is(rejected_quantity of the line, 2)`
  - `a rejection needs a reason`: `throws_ok(…rejected_quantity 1 without reason…, '22023')`.
  - `a fully rejected line is recorded without stock`: Tomato `quantity 0, rejected_quantity 1 (crate), reject_reason 'Poor quality'`.
    - `is(count of receipt lines for Tomato, 1)`
    - `is(count of ledger rows for that line, 0)`
  - `rejected goods leave the order short`: posted without keep-open, so `is(po_status, 'closed')`.
  - `a fully rejected weight-varying line needs no pieces or weight` (Review Focus 1).
  - `batch and expiry are kept`: `is(batch_no, 'B-42')`, `is(expiry_date, '2026-12-20')`.
  - `sign-off`:
    - sam signing → `throws_ok '42501'`
    - alice signs a receipt without an order → `isnt(signed_off_at, null)`
    - signing twice → `'55000'`
    - signing a receipt with an order → `'22023'`
  - `photo`:
    - a wrong path → `'22023'`
    - a correct path → `is(photo_path, '<org>/<outlet>/goods-receipts/x.jpg')`
    - bob attaching to A's receipt → `'42501'` or `'P0002'`
  - `isolation`: as bob, `is(count of goods_receipt_lines, 0)`.
  - `bucket exists`: `is((select count(*) from storage.buckets where id = 'documents'), 1)`.
- [ ] **Step 2: Run** `bash /home/claude/harness/run.sh`. Expected: procurement_gaps fails, on the missing columns or functions.
- [ ] **Step 3: Implement section 1 of the migration** with the interfaces above. Redefine `post_goods_receipt` from the body in `20261125124500_purchasing_changes.sql`, adding the rejection, batch and expiry handling. Grant execute on the new functions to `authenticated`, revoke from `public` and `anon`.
- [ ] **Step 4: Run** `bash /home/claude/harness/run.sh`. Expected: `# All N tests passed` for every file, the earlier supply_chain (87) and posting files included.

### Task 2: Returns to vendor (database)

**Files:**
- Modify: `supabase/migrations/20261209160000_procurement_gaps.sql` (section 2)
- Modify: `supabase/tests/database/procurement_gaps.test.sql` (section B)
- Modify: `supabase/tests/database/inventory.test.sql`, if it counts `app_tabs` rows

**Interfaces:**
- Consumes: the Task 1 receipt lines (`quantity`, `quantity_in_base`, `rate_per_base`).
- Produces:
  - `public.vendor_returns(id, organisation_id, outlet_id, vendor_id, goods_receipt_id, return_no, location_id, returned_at, note, total_amount numeric(14,2), created_by, voided_at, voided_by, void_reason, created_at, updated_at, sync_version)`. Unique `(outlet_id, return_no)`. Foreign keys use the `(id, outlet_id)` and `(id, organisation_id)` pattern.
  - `public.vendor_return_lines(id, organisation_id, outlet_id, return_id, goods_receipt_line_id, item_id, pack_size_id, unit, base_per_unit, quantity > 0, rate numeric(14,2), reason text not null, quantity_in_base generated, amount generated, created_at, updated_at, sync_version)`.
  - RLS: select where `outlet_id in outlet_ids_with('purchase.view')`. No insert or update grants for `authenticated`.
  - `public.post_vendor_return(p_outlet_id uuid, p_vendor_id uuid, p_location_id uuid, p_lines jsonb, p_goods_receipt_id uuid default null, p_note text default null, p_returned_at timestamptz default null) returns uuid`.
    - Needs `purchase.receive`. The location must receive goods. The receipt, if given, must belong to the vendor and outlet and not be void (Review Focus 2).
    - Line keys: `goods_receipt_line_id`, `item_id`, `pack_size_id`, `unit`, `quantity`, `rate`, `reason`.
    - A line from a receipt line defaults to its unit or pack and rate. It is capped at `quantity_in_base` accepted minus base already returned on returns that are not void (22023 "More than was received").
    - Each line writes a `vendor_return` ledger entry of `-quantity_in_base` at `rate / base_per_unit`.
  - `public.void_vendor_return(p_return_id uuid, p_reason text) returns void`. Needs `purchase.approve`. Calls `private.reverse_ledger_entries('vendor_return', id, …)`.
  - `void_goods_receipt` refuses (55000 "Void its returns to vendor first") while returns that are not void exist.
  - App tab: `('vendor_returns', 'Returns to vendor', '/vendor-returns', 'Purchasing', 'purchase.view', 275)`.
  - `private.sync_tables`: `('vendor_returns','up','outlet'), ('vendor_return_lines','up','outlet')`.

- [ ] **Step 1: Write the failing tests** (section B):
  - `return part of a receipt`: 5 kg Rice from the Task 1 receipt line.
    - `ok(return_no like 'RTV-%')`
    - `is(on_hand('Rice'), 13000)`
    - `is(ledger value of the return, -400.00)`
  - `can't return more than was accepted`: 14 kg more → `'22023'`.
  - `a reason is needed`: `'22023'`.
  - `not from a voided receipt`: `'22023'` (Review Focus 2).
  - `the receipt can't be voided while a return stands`: `'55000'`. After `void_vendor_return`, voiding the receipt `lives_ok`.
  - `voiding a return puts the stock back`: `is(on_hand('Rice'), 18000)`.
    - Voiding twice → `'55000'`.
    - sam voiding → `'42501'`.
  - `isolation`:
    - bob: `is(count vendor_returns, 0)`
    - bob posting into A1 → `'42501'`
    - direct `insert into vendor_returns` as alice → `'42501'`
- [ ] **Step 2: Run** the harness. Expected: section B fails.
- [ ] **Step 3: Implement section 2** with the interfaces above.
- [ ] **Step 4: Run** the harness. Expected: all files pass.

### Task 3: Orders — auto-approve, sent, acknowledged (database)

**Files:**
- Modify: `supabase/migrations/20261209160000_procurement_gaps.sql` (section 3)
- Modify: `supabase/tests/database/procurement_gaps.test.sql` (section C)

**Interfaces:**
- Produces:
  - `organisations.po_auto_approve_limit numeric(14,2) not null default 0 check (>= 0)`, plus `grant update (po_auto_approve_limit)`.
  - `purchase_orders`:
    - `sent_at timestamptz`, `sent_by uuid`, `sent_via text check (sent_via in ('whatsapp','print','phone','other'))`
    - `acknowledged_at timestamptz`, `acknowledged_by uuid`, `acknowledgement_note text`
  - `submit_purchase_order(p_purchase_order_id uuid) returns void` (unchanged signature). After submitting, if the limit is above 0 and `total_amount + tax_amount <= limit`, it sets `status 'approved'`, `decided_at now()`, `decided_by null`, `decision_note 'Approved automatically (up to ₹' || to_char(limit, 'FM99,99,99,990.00') || ')'`.
  - `public.mark_purchase_order_sent(p_purchase_order_id uuid, p_via text) returns void`. Needs `purchase.order`. Allowed statuses: approved or partially_received, else 55000. A bad `p_via` gives 22023.
  - `public.mark_purchase_order_acknowledged(p_purchase_order_id uuid, p_note text default null) returns void`. Same permission and statuses.

- [ ] **Step 1: Write the failing tests** (section C):
  - `no limit: submitted orders wait`: `is(po_status, 'submitted')`.
  - `under the limit: approved automatically`:
    - alice sets the limit to 5000; an order totalling 4,200 incl. GST is submitted → `is(status, 'approved')`.
    - `matches(decision_note, '^Approved automatically \(up to ₹5,000\.00\)$')`
  - `exactly the limit: approved` (Review Focus 5).
  - `over the limit: waits`: `is(status, 'submitted')`.
  - `sent`:
    - `mark_purchase_order_sent(…, 'whatsapp')` → `is(sent_via, 'whatsapp')`, `isnt(sent_at, null)`
    - on a draft → `'55000'`
    - via `'fax'` → `'22023'`
    - sam (no purchase.order) → `'42501'`
  - `acknowledged`: `isnt(acknowledged_at, null)`.
- [ ] **Step 2: Run** the harness. Expected: section C fails.
- [ ] **Step 3: Implement section 3.** Check the `to_char` output for 125000 is `1,25,000.00`; if Postgres can't group the Indian way, format with a helper `private.inr(numeric) returns text` and adjust the test's expected note.
- [ ] **Step 4: Run** the harness. Expected: all files pass.

### Task 4: Web — receive form, receipt detail, sign-off, photos

**Files:**
- Create: `apps/web/src/lib/photos.ts`:
  - `shrinkImage(file: File, maxSide = 1600, quality = 0.7): Promise<Blob>`
  - `uploadReceiptPhoto(orgId: string, outletId: string, receiptId: string, blob: Blob): Promise<string>`, which uploads then calls `attach_goods_receipt_photo` and returns the path
  - `photoUrl(path: string): Promise<string>`, a signed URL valid 1 hour
- Modify:
  - `apps/web/src/pages/Receipts.tsx`
  - `apps/web/src/lib/types.ts`: the new columns on `GoodsReceipt`, `GoodsReceiptLine` and `PurchaseOrder`; `Organisation.po_auto_approve_limit`; `VendorReturn`; `VendorReturnLine`
- Modify (local only): `/home/claude/webcheck/mock-supabase.ts` and `server.mjs`. Add `storage.from(bucket).upload(path, blob)` and `createSignedUrl`, backed by files on the local server, with a switch to make an upload fail (Review Focus 3).
- Create (local only): `/home/claude/webcheck/procurement.mjs`, the browser walkthrough built up in Tasks 4–6.

**Interfaces:**
- Consumes: Task 1 functions and columns.
- Receive form, per line:
  - A "Rejected" input in the line's unit.
  - A reason select (the constraint list), shown once rejected > 0.
  - Batch and expiry inputs, only when `item.track_expiry`.
  - Amount = accepted × rate.
  - The "short" check uses the accepted quantity.
- Receive form, whole receipt: a "Delivery note photo" file input (`accept="image/*" capture="environment"`). It uploads after posting. On failure the toast reads "Receipt posted. The photo didn't upload — add it from the receipt."
- Receipt list: a status filter option "Waiting for sign-off" (no order, not void, not signed).
- Receipt detail:
  - A rejected column ("2 kg rejected · Damaged").
  - Batch and expiry.
  - The photo thumbnail, opening the signed URL, or "Add photo".
  - "Sign off" (needs `purchase.approve`) for receipts without an order, shown signed as "Signed off by <name> on DD MMM YYYY".
  - "Return goods", which navigates to `/vendor-returns?receipt=<id>`.

- [ ] **Step 1: Write the browser steps** in `procurement.mjs`:
  - `receive with a rejection`: 18 accepted and 2 rejected (Damaged) against a 20 kg order. The detail shows "2 kg rejected · Damaged" and the order closes short.
  - `photo attaches`: the detail shows the photo.
  - `photo upload failure keeps the receipt`: Review Focus 3.
  - `purchase without an order waits for sign-off`: it appears under "Waiting for sign-off"; the owner signs off and it leaves the list.
- [ ] **Step 2: Run** them. Expected: FAIL (no Rejected field).
- [ ] **Step 3: Implement** the interfaces above.
- [ ] **Step 4: Run** `tsc`, then build, `e2e.mjs`, `purchasing.mjs` and `procurement.mjs`. Expected: every step `ok`.

### Task 5: Web — returns to vendor page

**Files:**
- Create: `apps/web/src/pages/VendorReturns.tsx`
- Modify: `apps/web/src/App.tsx` (route key `vendor_returns`)

**Interfaces:**
- Consumes: `post_vendor_return`, `void_vendor_return` (Task 2), `?receipt=<id>` from Task 4.
- List: return number, date, vendor, location, total, status (Posted or Void). Filters: vendor and date range, last 30 days by default.
- New return form:
  - Vendor, "Taken from" (`ReceivingSelect`), and optionally "From receipt" (the vendor's receipts that aren't void).
  - Choosing a receipt fills its lines: item, "Received" shown, quantity to return (0 to start), reason select.
  - Without a receipt, lines take an item, quantity with unit, rate and reason.
  - Total shown. Post needs `purchase.receive`.
- Detail: lines and reasons, and "Void return" (needs `purchase.approve`, asks why).

- [ ] **Step 1: Write the browser step** `return goods from a receipt`: from the Task 4 receipt detail, "Return goods" → 5 kg Rice, Damaged → posted as RTV-00001. Stock on hand drops by 5 kg. Voiding the receipt is then refused with "Void its returns to vendor first".
- [ ] **Step 2: Run it.** Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** the full web suite. Expected: every step `ok`.

### Task 6: Web — send, print, acknowledge orders; auto-approve setting

**Files:**
- Create:
  - `apps/web/src/lib/whatsapp.ts`:
    - `whatsappNumber(raw: string | null): string | null`, which keeps the digits and adds `91` to ten digits
    - `orderMessage(po, lines, orgName, outletName, deliverTo, itemName): string`
  - `apps/web/src/pages/PurchaseOrderPrint.tsx`
- Modify:
  - `apps/web/src/pages/PurchaseOrders.tsx`
  - `apps/web/src/pages/Settings.tsx`
  - `apps/web/src/App.tsx`: route `#/print/purchase-order/<id>` rendered outside the Shell, with no side menu
  - `apps/web/src/index.css`: `@media print` rules

**Interfaces:**
- Consumes: Task 3 functions and columns.
- Order detail, for approved or part-received orders:
  - "Print or save as PDF" opens the print route in a new tab and calls `mark_purchase_order_sent(id,'print')` once the user confirms "Mark as sent?".
  - "Send on WhatsApp" opens `https://wa.me/<number>?text=<encoded orderMessage>` and calls `mark_purchase_order_sent(id,'whatsapp')`. It is disabled with the hint "Add the vendor's WhatsApp number" when `whatsappNumber(vendor.whatsapp ?? vendor.phone)` is null (Review Focus 4).
  - "Mark acknowledged".
- Status badge: an approved order shows "Sent" if `sent_at`, "Acknowledged" if `acknowledged_at`; acknowledged wins.
- Print view: business name and GSTIN, outlet, "Purchase order" number and date, vendor and GSTIN, deliver-to, expected date, lines (item, quantity with unit, rate, GST %, amount), before GST, GST, total, note. It prints on A4 with no app chrome.
- Settings › Business details: "Approve purchase orders automatically up to (₹)", saved with the other business fields. Hint: "0 means every order waits for approval".

- [ ] **Step 1: Write the browser steps:**
  - `auto-approve`: with the limit set to ₹5,000, a ₹1,200 order is approved on submit and shows "Approved automatically (up to ₹5,000.00)".
  - `send on WhatsApp`: capture the popup URL; it starts `https://wa.me/91` and contains the order number. The badge then reads "Sent".
  - `vendor without a number`: the button is disabled with the hint.
  - `print view`: shows the order number and total, and no side menu.
  - `mark acknowledged`: the badge reads "Acknowledged".
- [ ] **Step 2: Run them.** Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** the full web suite and the harness. Expected: everything passes.

### Task 7: Notes, review, approval, commit

**Files:**
- Modify: `CLAUDE.md`, the planning stock and departments section. Add lines for rejections, returns (`RTV-`), sign-off, auto-approve, sent and acknowledged, photos in the `documents` bucket, and batch and expiry on receipt lines.

- [ ] **Step 1:** Re-run the harness and the full web suite. Expected: all pass.
- [ ] **Step 2:** Self-review the whole diff against the spec's goals 1–8 and the Review Focus list.
- [ ] **Step 3:** Show the user the changes and the test results, and wait for a clear yes.
- [ ] **Step 4:** Commit the spec, the plan, the migration, the tests, the web changes and CLAUDE.md. Push `inventory/procurement-gaps` and open a PR into `dev`. Wait for `Check database migrations` and `Check web app` to pass.

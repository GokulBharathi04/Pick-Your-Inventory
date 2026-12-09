# Procurement gaps (Module 4 close-out) — design

Date: 9 Dec 2026. Approved by Gokul in chat ("go ahead with the suggested build") after the feasibility matrix.

## Intent

Finish Module 4 (procurement) as the blueprint describes it before Module 5 (accounts payable) starts. Module 5's debit notes and three-way match depend on two of these gaps: rejected quantities at receipt and returns to vendor.

## Goals

1. **Reject goods at receipt.** Record the quantity delivered but rejected, with a reason. Only accepted goods go into stock, and only they count against the order.
2. **Returns to vendor.** A return note takes stock that was already accepted back out, valued at the receipt rate. It can be voided.
3. **Sign-off for purchases without an order.** Stock goes in straight away. A manager signs off afterwards, and there is a list of receipts waiting for sign-off. Module 5 will refuse to pay an unsigned one.
4. **Auto-approve small orders.** There is one limit per organisation, off by default (₹0). A submitted order whose total including GST is at or under the limit is approved automatically, and the order says so.
5. **Send the order to the vendor.** A printable order (Save as PDF from the browser). A "Send on WhatsApp" button opens WhatsApp with the order text ready to send to the vendor's number. The order records when it was sent and how.
6. **Vendor acknowledged.** A manual "Mark acknowledged" button.
7. **Delivery-note photo** on a goods receipt, taken with the phone camera or chosen from files and shrunk on the device before upload.
8. **Batch number and expiry** recorded on receipt lines for items that track expiry.

## Non-goals

- Mail with a PDF attachment. This needs a mail account and SPF/DKIM records first, and comes later as an Edge Function.
- WhatsApp Business API, vendor reply buttons and automatic acknowledgement (Module 6).
- Batch-level stock (first expiry, first out): no lot ID on stock movements.
- Debit notes and bills (Module 5).
- Changing "more than ordered is always accepted" (decided 25 Nov).

## Anti-goals

- Nothing here may make stock disagree with the ledger. Rejected goods never enter the ledger, and a return is a ledger entry like any other.
- No new outside accounts or secrets are needed for this round.
- The rules already in place for keeping the rest on order, voiding receipts and weight-varying items keep working as they do.

## Constraints

- CLAUDE.md database rules: a new migration file; RLS on every business table; column-level grants; posting only through functions; `sync_version` and `private.sync_tables` for synced tables; document numbers from `private.next_doc_no`.
- `RET-` is taken by department returns, so vendor returns use `RTV-`.
- The local test harness has no Supabase Storage. It needs a small stub of the storage schema; the real bucket and policies are confirmed on dev after merge.
- UI text: sentence case, Indian number formatting, dates as DD MMM YYYY.

## Approaches considered

| Gap | Options | Picked | Why |
|---|---|---|---|
| Rejections | (a) rejected quantity on the receipt line; (b) a separate rejection document | (a) | One place to read what was delivered, accepted and rejected; Module 5 matches bill lines against it |
| Rejected goods and the order | (a) follow the existing "more is coming" tick; (b) always keep rejected quantities open | (a) | One rule for short and rejected deliveries |
| Sign-off for purchases without an order | (a) stock in now, sign off after; (b) hold the stock until signed | (a) | The kitchen is already using the goods; holding them would make stock wrong |
| Auto-approve limit | (a) one per organisation; (b) one per outlet | (a) | Simplest; per-outlet limits can come with Module 5's approval rules |
| Sending | (a) print and a WhatsApp link now, mail later; (b) wait for mail | (a) | No outside accounts needed, and vendors already work on WhatsApp |
| Sent and acknowledged | (a) columns on the order, shown as the status; (b) new statuses | (a) | Status logic (receiving, on-order, planning stock) stays untouched |
| Batch and expiry | (a) recorded on the receipt line; (b) batch-level stock | (a) | (b) reworks every stock movement and sync; (a) is enough for expiry alerts later |

## Design

### Database (one migration, `…_procurement_gaps.sql`)

- **`goods_receipt_lines`**
  - `rejected_quantity numeric not null default 0`, in the same unit as `quantity`.
  - `reject_reason text`, required when something is rejected.
  - `batch_no text` and `expiry_date date`.
  - `quantity` may now be 0 when everything was rejected: `check (quantity >= 0)` and `check (quantity > 0 or rejected_quantity > 0)`.
- **`goods_receipts`**
  - `photo_path text`.
  - `signed_off_by uuid`, `signed_off_at timestamptz` and `sign_off_note text`, which apply to receipts without an order.
- **`purchase_orders`**
  - `sent_at timestamptz`, `sent_by uuid` and `sent_via text`, with `sent_via` one of `whatsapp`, `print`, `phone` or `other`.
  - `acknowledged_at timestamptz`, `acknowledged_by uuid` and `acknowledgement_note text`.
- **`organisations`**
  - `po_auto_approve_limit numeric(14,2) not null default 0`, updatable by those who manage the organisation.
- **New tables `vendor_returns` and `vendor_return_lines`**
  - Built on the goods receipt pattern.
  - A return is linked to a vendor, a location that receives goods, and optionally a goods receipt. Lines are optionally linked to receipt lines.
  - `return_no` comes from `RTV-`.
  - Voiding sets `voided_at`, `voided_by` and `void_reason`.
  - Sync direction `up`. RLS: reading needs `purchase.view` at the outlet, and the tables are read-only to `authenticated`.
- **Functions**
  - `post_goods_receipt`, same signature. Lines take `rejected_quantity` and `reject_reason`, plus `batch_no` and `expiry_date`.
    - A line with accepted 0 and rejected > 0 is recorded with no stock movement.
    - Only the accepted quantity counts against the order.
    - The "keep the rest on order" rule applies to the accepted totals.
  - `sign_off_goods_receipt(receipt_id, note)` needs `purchase.approve`. Only receipts without an order that are not void and not yet signed off can be signed.
  - `attach_goods_receipt_photo(receipt_id, path)` needs `purchase.receive`. The path must sit under that receipt's organisation and outlet folder.
  - `post_vendor_return(outlet, vendor, location, lines, goods_receipt_id?, note?, returned_at?)` needs `purchase.receive`.
    - Lines: `goods_receipt_line_id` or `item_id`, unit or pack, `quantity`, `rate`, `reason`.
    - A line from a receipt is capped at what that line accepted, less what was already returned on returns that are not void. Its rate defaults to the receipt line's rate.
    - Each line writes a `vendor_return` ledger entry (negative) at rate ÷ base per unit.
  - `void_vendor_return(return_id, reason)` needs `purchase.approve` and reverses the ledger entries.
  - `submit_purchase_order`: after submitting, if the limit is above 0 and total + GST ≤ limit, the order becomes `approved`. Decided at now, no approver, note "Approved automatically (up to ₹X)".
  - `mark_purchase_order_sent(order_id, via)` needs `purchase.order` and works on approved or part-received orders. Sending again overwrites the time.
  - `mark_purchase_order_acknowledged(order_id, note)` needs `purchase.order`, on the same statuses.
- **File store**
  - A private bucket `documents` with the path `<organisation_id>/<outlet_id>/goods-receipts/<file>`.
  - Policies: upload needs `purchase.receive` at that outlet; reading needs `purchase.view`.
- **Menu and permissions**
  - A new tab `vendor_returns`, "Returns to vendor", at `/vendor-returns` under Purchasing, with view permission `purchase.view`. No new permission codes.

### Web app

- **Goods receipts, receive form**
  - Each line gets "Rejected" and a reason (damaged, poor quality, wrong item, expired, other). The amount and totals use accepted quantities only.
  - Batch and expiry fields appear for items that track expiry.
  - A "Delivery note photo" field uploads after posting, then attaches.
- **Goods receipts, list and detail**
  - A "Waiting for sign-off" filter.
  - The detail shows rejections, batch and expiry, the photo (signed link), a "Sign off" button and a "Return goods" button.
- **Returns to vendor**, a new page
  - A list, a new return (vendor, location, optional receipt with its lines prefilled, quantities and reasons), the detail, and void.
- **Purchase orders**
  - The detail gets "Print or save as PDF" (a print view in a new tab), "Send on WhatsApp" (opens `wa.me` and marks the order sent), "Mark as sent" and "Mark acknowledged".
  - The status badge reads Sent or Acknowledged while the order is approved.
- **Settings, Business details**
  - "Approve purchase orders automatically up to ₹".

### Tests

- pgTAP covers every rule above, including organisation isolation for returns and the bucket path check, where the stub allows.
- A browser walkthrough runs an order out through rejection, a return, sign-off, auto-approval and send.

## Left to the builder (my calls)

- Reject reasons are a fixed list in the UI, stored as text.
- The WhatsApp number is the vendor's WhatsApp, else their phone. Ten digits get a `91` prefix.
- The print view is a bare route with its own print styles. It shows the business and outlet, vendor, order number and date, deliver-to, expected date, lines, totals and a note.
- Photos are resized to at most 1600 px on the long side, JPEG quality 0.7. One photo per receipt; a new one replaces the old reference.
- A return can only come from a location that receives goods. It is not refused for lack of stock on hand, matching wastage, which also lets stock go negative and flags it.
- Weight-varying items:
  - Rejected quantity is entered in the unit the bill is priced in.
  - A fully rejected line needs no pieces or weight.
  - Returns are entered by weight, in the item's stock unit.
- A receipt that has returns which are not void can't itself be voided: void the returns first. Otherwise its stock would be taken out twice.
- Auto-approval applies whoever submits the order. It records no approver, only the note.

# Partial receipts — design (small change)

Date: 10 Dec 2026. Approach A was picked by Gokul in chat.

## Intent

Vendors often send an order in several dispatches. A receipt must take in whatever arrived and leave the rest on order for a later delivery. That covers two cases:

- Some lines arrive and others don't come in this dispatch.
- Part of a line's quantity arrives.

This reverses the 25 Nov rule that a delivery completes the order.

## Goals

- By default, a receipt against an order leaves everything not yet received on order:
  - lines not delivered
  - the balance of lines that arrived short
  - quantities rejected at receipt

  The order shows as part-received, or stays approved if nothing was accepted.
- Each receipt against an order is labelled automatically: **Partial receipt** if anything is still open afterwards, **Completes the order** if not.
- An opt-in tick on the receive screen, "Final delivery — the rest won't come", closes the order short as today, with the reason `Delivered short (GRN-…)`.
- Managers can still close an open order short later. This now also works for an approved order that already has a receipt (for example one where everything was rejected).

## Non-goals

- Closing individual lines (approach B).
- Labels on receipts without an order.

## Constraints

- A new migration. The 25 Nov and 9 Dec migrations are merged and can't be edited.
- These existing behaviours stay as they are:
  - extra items and over-delivery
  - weight-varying items
  - rejections
  - voiding a receipt that closed an order, which reopens it
  - returns

## Approaches

- **A, picked:** rest open by default, with one order-level "final delivery" tick. The existing close-short button covers dropped items.
- **B, not picked:** per-line closing. More precise for a dropped item, but it needs line-level close state and changes to status, on-order and reorder logic. It can come later if dropped items prove common.
- Keeping today's default with a per-line tick was dropped: it contradicts the stated assumption that vendors send the rest later.

## Design

- **`post_goods_receipt`**
  - The last parameter `p_keep_open boolean default false` is replaced by `p_final_delivery boolean default false`, so the function is dropped and recreated with grants re-applied.
  - The order closes short only when `p_final_delivery` is true, the order's status after refresh is `approved` or `partially_received`, and the receipt touched an order line.
  - Otherwise the status is what `refresh_purchase_order_status` gives.
  - It sets the new `goods_receipts.is_partial boolean`:
    - true when the order is still `approved` or `partially_received` afterwards
    - false when it is `received` or `closed`
    - null for receipts without an order
- **`close_purchase_order`** also accepts an `approved` order that has a receipt that isn't void. The reason is still required.
- **Receive screen**
  - The amber warning and the "More is coming" tick go.
  - When less has come than ordered, an info notice reads "Less than was ordered has come. The rest stays on order for a later delivery." It is followed by the tick "Final delivery — the rest won't come".
  - Toasts end with "The rest stays on order." or "The order is closed; the rest is no longer expected."
- **Receipts list and detail:** a badge "Partial receipt" or "Completes the order" on receipts against an order.
- **Tests**
  - Database tests that relied on "closes unless kept open" are rewritten for the new default, with `p_final_delivery => true` where closing is expected.
  - New tests:
    - missing lines stay open
    - a partial line stays open, and the next receipt completes it
    - all rejected stays open
    - final delivery closes
    - voiding the final receipt reopens the order
    - `is_partial` true and false
    - closing short an approved order that has a receipt
  - Browser walkthroughs are updated for the new tick.
- **CLAUDE.md:** the two lines on closing short are updated.

## Left to the builder (my calls)

- An over-delivery that still leaves another line short counts as partial. The rule is simply "anything still open".
- When nothing was accepted and the order stays `approved`, the receipt is still labelled partial.

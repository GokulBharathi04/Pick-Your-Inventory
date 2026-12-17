# Vendor tags on items — design

Date: 12 Dec 2026 · Branch: `inventory/vendor-tags`
Source: the restaurant's ordering flow, saved as the "Overall flow" doc
(https://claude.ai/artifact/JiLgFhUzeE19ERbNeZLEGh), and the owner's answers on 11–12 Dec.

## Intent

The owner wants each item bought only from the vendors who supply it. Chicken should come only from
Bismillah (and later Seyon), never from the grocery vendor. An item has to be tagged with its vendors
before anyone can buy it. Today any vendor can be put on any item.

This is the first of the changes from the Overall flow. Sending orders and receipts to vendors on
WhatsApp comes after it, as its own design (see "Later").

Setup already done on dev, and not part of this build: the auto-approve limit is ₹25,000, and the roles
Kitchen Incharge and Department Head exist.

## Goals

- At each outlet, an item is tagged with one or more vendors, and only those vendors can supply it there.
- An item with no vendors tagged can't be bought from anyone.
- The rule applies on the order form, on receipts without an order, on extra items added to a receipt,
  and in reorder suggestions, and the database refuses anything else.
- One of the tagged vendors is marked preferred. Reorder suggestions already use the preferred vendor,
  and they keep doing so.

## Non-goals

- Tagging an item's vendors for all outlets in one go. Tags are set per outlet, on the outlet tab.
- Limiting price lists. A vendor can still have a price for an item it isn't tagged for.
- Stock that doesn't come from a vendor: opening stock, counts, adjustments, transfers, issues and prep.
- WhatsApp sending (see "Later").

## Anti-goals

- Any screen or function that orders or receives goods ignoring the tags.
- People being left to guess why an item isn't offered. The screens say when nothing is tagged.

## Decisions

| # | Decision | Decided by |
|---|---|---|
| 1 | The vendors are set on the item's **This outlet** tab, where the single "Preferred vendor" dropdown becomes a list of vendors. | The user, pointing at that field (11 Dec) |
| 2 | Tags are **per outlet**, like the rest of that tab. | Claude's call |
| 3 | **One tagged vendor is preferred (★).** It is stored where it is today, in `item_outlet_settings.preferred_vendor_id`, and must be one of the tagged vendors. An item with no tags has no preferred vendor. | Claude's call |
| 4 | **An item must be tagged before it can be bought.** With no tags, no vendor can supply it. | The user (12 Dec) |
| 5 | **Existing preferred vendors become the first tag** when the migration runs. On dev, every item has one, so every item starts tagged with its one vendor. | The user agreed (12 Dec) |
| 6 | **The database enforces the rule,** as well as the screens hiding what isn't allowed. | Claude's call |
| 7 | **"Show all items" on the order form lifts only the location filter.** The vendor filter always applies. | Claude's call, explained to the user on 12 Dec with no objection |
| 8 | **A receipt line against an order line isn't checked again.** The order was checked when it was saved, and goods already on their way must still be receivable if the tags change in between. | Claude's call |
| 9 | **The rule is checked when an order is saved and when it is submitted,** so a draft saved before the change can't slip through. Approving, sending and receiving an order that already passed aren't checked again. | Claude's call |
| 10 | **An extra item on a receipt from a vendor not tagged for it is refused,** like any other purchase of it. The message says to add the vendor on the item's This outlet tab. | The user agreed (12 Dec) |
| 11 | **When a tagged vendor is deactivated, its tag stays.** The item stays limited to its tagged vendors, so if they are all inactive, nothing can be ordered until the tags are updated. | The user agreed (12 Dec) |
| 12 | **The reorder screen still needs a current price.** It says "No vendor tagged" when the item has no tags, and "No price" when its tagged vendors have no current price. | Claude's call |

## Approaches considered

- **A1, chosen:** a new per-outlet list, `item_outlet_vendors`, managed on the This outlet tab. The ★ is the
  existing `preferred_vendor_id`. This is where the user looked. A vendor can be tagged before a price is
  agreed, and outlets can differ.
- **A2, use the price list:** an item's vendors would be the vendors with a current price for it. It needs
  no new table, but prices are organisation-wide, not per outlet. A vendor couldn't be tagged before a
  price exists, and an expired price would quietly untag the vendor.
- **A3, one list per item for all outlets:** on the Details tab. It's simpler, but a chain couldn't use
  local vendors at each outlet, and it isn't where the user pointed.

## Design

### Data (one new migration)

- **New table `public.item_outlet_vendors`:**
  - Columns: `organisation_id`, `outlet_id`, `item_id`, `vendor_id`, `created_at`, `sync_version`.
  - Primary key `(outlet_id, item_id, vendor_id)`.
  - Foreign keys `(outlet_id, organisation_id)` → outlets, `(item_id, organisation_id)` → items,
    `(vendor_id, organisation_id)` → vendors.
  - Index on `(outlet_id, vendor_id)`.
  - RLS: read like `item_outlet_settings` (masters view at the outlet, or masters edit in the
    organisation). `anon` gets nothing, and `authenticated` gets select only, because writes go through
    the function below.
  - Sync: a `down` row in `private.sync_tables`, plus the `bump_sync_version` and `record_tombstone`
    triggers.
- **New function `public.set_item_vendors(p_outlet_id uuid, p_item_id uuid, p_vendor_ids uuid[], p_preferred_vendor_id uuid) returns void`:**
  - Security definer, `search_path = ''`. Needs masters edit in the item's organisation (42501).
  - Every vendor must exist in that organisation (22023). A vendor not already tagged must be active
    (22023). One already tagged and since deactivated can stay, so saving the tab again doesn't fail
    (decision 11). Duplicates are ignored.
  - The preferred vendor must be an active vendor in the list. It may be null only when the list has no
    active vendor, which includes an empty list (22023).
  - In one transaction, it replaces that outlet's tags for the item and sets
    `item_outlet_settings.preferred_vendor_id`. If the settings row is missing, it creates one with
    `is_stocked = true`.
  - Granted to `authenticated` only.
- **New helper `private.vendor_supplies(p_outlet_id uuid, p_item_id uuid, p_vendor_id uuid) returns boolean`:**
  true only when that vendor is tagged for the item at that outlet.
- **Trigger on `item_outlet_settings`:** before insert, or update of `preferred_vendor_id`, refuse (22023) a
  non-null preferred vendor that isn't tagged for the item at that outlet.
- **Backfill,** run before the trigger is created: one tag `(outlet_id, item_id, preferred_vendor_id)` for
  every settings row with a preferred vendor.

### Rules (functions redefined from their latest versions, nothing else in them changed)

- **`save_purchase_order`** (latest in `20261125124500`) **and `submit_purchase_order`** (latest in
  `20261209160000`): every line's item must pass `vendor_supplies(outlet, item, the order's vendor)`.
  Otherwise refuse with 22023 and the message "<item> isn't supplied by <vendor> at this outlet".
- **`post_goods_receipt`** (latest in `20261210063000`): the same check for lines that name an item directly,
  meaning a purchase without an order or an extra item. The message adds "Add the vendor on the item's
  This outlet tab." Lines against an order line skip the check (decision 8).
- **`reorder_suggestions`** (latest in `20261125124500`): consider only vendors that pass `vendor_supplies`.
  The preferred vendor still comes first, then the cheapest current rate. An item with no tagged vendor
  that has a current price comes back with no vendor, as today.
- **The rate fallback used for costing (`stock_posting`) is unchanged.**

### Screens

- **Items → This outlet:**
  - The "Preferred vendor" select is replaced by a **Vendors** field: one chip per tagged vendor, a ★ on the
    preferred one (clicking a chip's ★ makes it preferred), an ✕ to remove a vendor, and an "Add vendor"
    select listing active vendors not yet tagged.
  - The first vendor added becomes preferred. Removing the preferred vendor moves the ★ to the first one
    left.
  - A tagged vendor that has been deactivated shows as a greyed chip marked "(inactive)". It can be
    removed, and it can't be preferred.
  - Hint: "Only these vendors can supply this item here. An item with no vendors can't be ordered."
  - "Save for this outlet" calls `set_item_vendors`, then writes the other settings as today.
- **Purchase orders → new or edit:**
  - Once a vendor is chosen, the item list shows only items tagged for that vendor at this outlet, on top
    of the existing location filter. "Show all items" lifts only the location filter.
  - If the vendor has no items tagged at this outlet, show: "No items are tagged for <vendor> here. Add
    vendors on an item's This outlet tab."
  - A line already on the order that the chosen vendor doesn't supply gets the hint
    "<vendor> doesn't supply this item here", and Save is blocked until the line is changed or removed.
- **Goods receipts:** a purchase without an order and the "Add an item that wasn't ordered" picker use the
  same vendor filter.
- **Reorder:** the Vendor column says "No vendor tagged" when the item has no tags at this outlet, and
  "No price" otherwise, as today.

## Tests

**pgTAP (a new test file, plus fixture updates in the existing ones):**
- Tags from one organisation can't be read from another.
- `set_item_vendors` refuses:
  - a user without masters edit (42501)
  - a preferred vendor that isn't in the list (22023)
  - a preferred vendor given with an empty list (22023)
  - a newly added inactive vendor (22023), while one already tagged and since deactivated is kept when the
    list is saved again
  - another organisation's vendor (22023)
- Using `set_item_vendors`:
  - it replaces an item's tags
  - it sets the preferred vendor
  - an empty list clears both
- An untagged item is refused from every vendor, by `save_purchase_order` and by a direct
  `post_goods_receipt`.
- A tagged item from an untagged vendor is refused by `save_purchase_order`, by `submit_purchase_order` (a
  draft whose tags changed after saving), by a direct `post_goods_receipt`, and as an extra item on a
  receipt against an order. It is accepted from a tagged vendor.
- A receipt line against an order line is accepted after the vendor is untagged.
- `reorder_suggestions` never suggests an untagged vendor.
- A tag whose vendor was deactivated still limits the item.
- The settings trigger refuses a preferred vendor that isn't tagged.
- The backfill creates one tag per existing preferred vendor.
- The sync row and both triggers exist for the new table.
- Existing test files that buy items get tags in their fixtures, so they keep testing what they tested.

**Browser walkthroughs (the local test rig):**
- On This outlet, add two vendors, move the ★, save, and reopen.
- On the order form, a tagged item appears only under its vendors, and "Show all items" doesn't bring in
  untagged items.
- The existing walkthroughs tag the items they buy, through the rig's seed or the This outlet tab.

## Constraints

CLAUDE.md applies:
- a new migration file only
- RLS and explicit grants
- a sync row and triggers
- pgTAP tests for every new rule
- sentence-case UI copy, ₹1,25,000, and DD MMM YYYY
- no commit without the user's approval

The CLAUDE.md notes on purchasing get a line on vendor tags. The line "More than ordered, and items not on
the order, are always accepted" gets "from a vendor tagged for them" added.

**Fixed copy:**
- "Vendors"
- "Add vendor"
- "(inactive)"
- "Only these vendors can supply this item here. An item with no vendors can't be ordered."
- the ★ tooltip "Preferred: used for reorder suggestions"
- "<vendor> doesn't supply this item here"
- "No items are tagged for <vendor> here. Add vendors on an item's This outlet tab."
- "<item> isn't supplied by <vendor> at this outlet"
- "Add the vendor on the item's This outlet tab."
- "No vendor tagged"

## Left to the builder

- How the chips are built, using the existing components.
- Where the outlet's tags are loaded (shared reference data or per screen).
- Test names and fixtures.

## Later: WhatsApp sending (Module 6, Connectivity)

This gets its own design. The owner's decisions so far (12 Dec):
- No links. When an order is placed, the app sends the items, quantities, date and restaurant name to the
  vendor's WhatsApp number by itself.
- About 5 minutes after sending, the app checks whether the message went through and shows it.
- The receipt summary to the vendor (accepted, rejected and why, still to come) goes the same way.
- Each restaurant sends from its own WhatsApp Business number.
- Known constraints:
  - It needs the WhatsApp Business Platform, with Meta approving each message template.
  - Template values can't hold line breaks.
  - WhatsApp reports when each message is sent, delivered, read or failed.

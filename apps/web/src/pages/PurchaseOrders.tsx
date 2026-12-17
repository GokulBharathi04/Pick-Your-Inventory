import { useMemo, useState } from 'react';
import { useAccess } from '../lib/access';
import { useRefData } from '../lib/refdata';
import { useAction, useLoad } from '../lib/hooks';
import { navigate, useRoute } from '../lib/router';
import { run, sb } from '../lib/supabase';
import { useVendorTags } from '../lib/vendorTags';
import { addDays, fmtDate, fmtDateTime, fmtMoney, fmtQty, isoDay, toNum } from '../lib/format';
import { stockUnit } from '../lib/units';
import { orderMessage, vendorWhatsapp } from '../lib/whatsapp';
import type { ItemOutletSettings, PurchaseOrder, PurchaseOrderLine, StorageLocation, VendorItem } from '../lib/types';
import { Badge, Button, Checkbox, DataTable, ErrorNote, Field, FormGrid, Modal, Notice, PageHeader, ReasonModal, Select, StatusBadge, Toolbar, useToast } from '../components/ui';
import { ItemSelect, NeedsOutlet, PurchaseUnitSelect, ReceivingSelect, VendorSelect, parsePurchaseUnit, purchaseUnitValue } from '../components/inputs';

// An approved order shows how far it has got with the vendor.
export function OrderStatus({ po }: { po: PurchaseOrder }) {
  if (po.status === 'approved') {
    if (po.acknowledged_at) return <Badge tone="teal">Acknowledged</Badge>;
    if (po.sent_at) return <Badge tone="blue">Sent</Badge>;
  }
  return <StatusBadge status={po.status} />;
}

// Submitting may approve the order straight away (within the organisation's limit), so read it back.
async function submitOrder(id: string): Promise<string> {
  await run(sb.rpc('submit_purchase_order', { p_purchase_order_id: id }));
  const { status } = await run<{ status: string }>(sb.from('purchase_orders').select('status').eq('id', id).single());
  return status === 'approved' ? 'Order approved automatically (within your limit)' : 'Order submitted for approval';
}

export const OPEN_PO = ['draft', 'submitted', 'approved', 'partially_received'];

// "2 Crate" or "25 kg": an order or receipt line's quantity in the pack or unit it was bought in.
export function lineQty(qty: unknown, packSizeId: string | null, unit: string | null, packName: (id: string) => string | undefined): string {
  const n = toNum(qty);
  const label = packSizeId ? packName(packSizeId) ?? 'pack' : unit ?? '';
  return `${new Intl.NumberFormat('en-IN', { maximumFractionDigits: 3 }).format(n)} ${label}`;
}

// Where an item is received: its default location at this outlet if that
// location receives goods. Items with no such location go to the stores.
export function receivedAt(defaultLocationId: string | null | undefined, receiving: StorageLocation[]): string | null {
  return defaultLocationId && receiving.some(l => l.id === defaultLocationId) ? defaultLocationId : null;
}

export function belongsAt(home: string | null, location: StorageLocation | undefined, receiving: StorageLocation[]): boolean {
  if (!location) return true;
  if (home) return home === location.id;
  return location.kind === 'store' || !receiving.some(l => l.kind === 'store');
}

export default function PurchaseOrders() {
  return <NeedsOutlet><PurchaseOrdersInner /></NeedsOutlet>;
}

function PurchaseOrdersInner() {
  const { outletId, outlet, can } = useAccess();
  const ref = useRefData();
  const route = useRoute();
  const [status, setStatus] = useState('open');
  const [vendor, setVendor] = useState('');
  const [editing, setEditing] = useState<PurchaseOrder | 'new' | null>(route.query.get('new') ? 'new' : null);
  const [openId, setOpenId] = useState<string | null>(route.query.get('open'));

  const q = useLoad(async () => {
    let query = sb.from('purchase_orders').select('*').eq('outlet_id', outletId).order('created_at', { ascending: false }).limit(300);
    if (status === 'open') query = query.in('status', OPEN_PO);
    else if (status !== 'all') query = query.eq('status', status);
    if (vendor) query = query.eq('vendor_id', vendor);
    const orders = await run<PurchaseOrder[]>(query);
    const lines = orders.length ? await run<{ purchase_order_id: string }[]>(sb.from('purchase_order_lines').select('purchase_order_id').in('purchase_order_id', orders.map(o => o.id))) : [];
    const counts = new Map<string, number>();
    lines.forEach(l => counts.set(l.purchase_order_id, (counts.get(l.purchase_order_id) ?? 0) + 1));
    return { orders, counts };
  }, [outletId, status, vendor]);

  return (
    <div>
      <PageHeader title="Purchase orders" subtitle={`${outlet?.name} · raise, approve and track orders to vendors`}
        actions={can('purchase.order') && <Button onClick={() => setEditing('new')}>New purchase order</Button>} />
      <ErrorNote error={q.error} />
      <Toolbar>
        <Select className="max-w-52" value={status} onChange={setStatus} options={[
          { value: 'open', label: 'Open orders' }, { value: 'draft', label: 'Drafts' }, { value: 'submitted', label: 'Waiting for approval' },
          { value: 'approved', label: 'Approved' }, { value: 'partially_received', label: 'Part received' }, { value: 'received', label: 'Received' },
          { value: 'closed', label: 'Closed short' }, { value: 'cancelled', label: 'Cancelled' }, { value: 'all', label: 'All' }]} />
        <Select className="max-w-52" value={vendor} onChange={setVendor} placeholder="All vendors" options={ref.vendors.map(v => ({ value: v.id, label: v.name }))} />
      </Toolbar>
      <DataTable rows={q.data?.orders ?? []} rowKey={o => o.id} onRowClick={o => setOpenId(o.id)} empty={q.loading ? 'Loading…' : 'No purchase orders here'}
        columns={[
          { label: 'Order', render: o => <span className="font-medium">{o.po_no}</span> },
          { label: 'Vendor', render: o => ref.vendor(o.vendor_id)?.name },
          { label: 'Ordered', render: o => fmtDate(o.order_date) },
          { label: 'Expected', render: o => fmtDate(o.expected_date) },
          { label: 'Items', num: true, render: o => q.data?.counts.get(o.id) ?? 0 },
          { label: 'Amount', num: true, render: o => fmtMoney(toNum(o.total_amount) + toNum(o.tax_amount)) },
          { label: 'Status', render: o => <OrderStatus po={o} /> },
        ]} />
      {editing && <OrderEditor order={editing === 'new' ? null : editing} onClose={() => setEditing(null)} onSaved={id => { q.reload(); setOpenId(id); }} />}
      {openId && <OrderDetail id={openId} onClose={() => setOpenId(null)} onChanged={q.reload} onEdit={o => { setOpenId(null); setEditing(o); }} />}
    </div>
  );
}

// ---------------------------------------------------------------------------
// Create or edit a draft
// ---------------------------------------------------------------------------
type Draft = { key: number; itemId: string; pu: string; qty: string; rate: string; gst: string };

function OrderEditor({ order, onClose, onSaved }: { order: PurchaseOrder | null; onClose: () => void; onSaved: (id: string) => void }) {
  const { outletId, can } = useAccess();
  const ref = useRefData();
  const toast = useToast();
  const { busy, error, act } = useAction();
  const [vendorId, setVendorId] = useState(order?.vendor_id ?? '');
  const [storeId, setStoreId] = useState(order?.deliver_to_location_id ?? ref.receivingLocations.find(l => l.is_active)?.id ?? '');
  const [expected, setExpected] = useState(order?.expected_date ?? addDays(isoDay(), 1));
  const [note, setNote] = useState(order?.note ?? '');
  const [lines, setLines] = useState<Draft[]>([{ key: 1, itemId: '', pu: '', qty: '', rate: '', gst: '' }]);
  const setLine = (key: number, patch: Partial<Draft>) => setLines(ls => ls.map(l => (l.key === key ? { ...l, ...patch } : l)));

  // Existing lines of a draft being edited
  useLoad(async () => {
    if (!order) return null;
    const existing = await run<PurchaseOrderLine[]>(sb.from('purchase_order_lines').select('*').eq('purchase_order_id', order.id));
    if (existing.length) {
      setLines(existing.map((l, i) => ({
        key: i + 1, itemId: l.item_id, pu: purchaseUnitValue({ packSizeId: l.pack_size_id, unit: l.unit }),
        qty: String(toNum(l.quantity)), rate: String(toNum(l.rate)), gst: l.gst_rate == null ? '' : String(toNum(l.gst_rate)),
      })));
    }
    return null;
  }, [order?.id]);

  // Each item's default location here, to offer only the items kept where the order goes.
  const homesQ = useLoad(async () => {
    const rows = await run<Pick<ItemOutletSettings, 'item_id' | 'default_location_id'>[]>(
      sb.from('item_outlet_settings').select('item_id,default_location_id').eq('outlet_id', outletId));
    return new Map(rows.map(r => [r.item_id, r.default_location_id]));
  }, [outletId]);
  const [allItems, setAllItems] = useState(false);
  const deliverTo = ref.location(storeId);
  const homeOf = (itemId: string) => receivedAt(homesQ.data?.get(itemId), ref.receivingLocations);
  const tags = useVendorTags(outletId);
  const vendorName = ref.vendor(vendorId)?.name ?? '';
  const itemFilter = (i: { id: string }) => tags.supplies(i.id, vendorId)
    && (allItems || !homesQ.data || belongsAt(homeOf(i.id), deliverTo, ref.receivingLocations));
  const unsupplied = (itemId: string) => !!vendorId && !!itemId && !tags.loading && !tags.supplies(itemId, vendorId);
  const blocked = lines.some(l => unsupplied(l.itemId));

  const pricesQ = useLoad(async () => (vendorId
    ? run<VendorItem[]>(sb.from('vendor_items').select('*').eq('vendor_id', vendorId).is('valid_to', null))
    : [] as VendorItem[]), [vendorId]);
  const prices = pricesQ.data ?? [];
  const priceFor = (itemId: string, pu: string) => {
    const p = parsePurchaseUnit(pu);
    return prices.find(v => v.item_id === itemId && (p.packSizeId ? v.pack_size_id === p.packSizeId : v.price_unit === p.unit));
  };

  const pickItem = (key: number, itemId: string) => {
    const it = ref.item(itemId);
    const vp = prices.find(v => v.item_id === itemId);
    const pu = vp ? purchaseUnitValue({ packSizeId: vp.pack_size_id, unit: vp.price_unit }) : it?.variable_weight ? 'pcs' : it ? stockUnit(it) : '';
    setLine(key, { itemId, pu, rate: vp ? String(toNum(vp.rate)) : '', gst: it?.gst_rate == null ? '' : String(toNum(it.gst_rate)) });
  };
  const pickUnit = (key: number, itemId: string, pu: string) => {
    const vp = priceFor(itemId, pu);
    setLine(key, { pu, ...(vp ? { rate: String(toNum(vp.rate)) } : {}) });
  };

  const filled = lines.filter(l => l.itemId && toNum(l.qty) > 0);
  const subtotal = filled.reduce((s, l) => s + toNum(l.qty) * toNum(l.rate), 0);
  const tax = filled.reduce((s, l) => s + (toNum(l.qty) * toNum(l.rate) * toNum(l.gst)) / 100, 0);

  const save = (submit: boolean) => act(async () => {
    if (!vendorId || !storeId) throw new Error('Choose the vendor and where to deliver');
    if (filled.length === 0) throw new Error('Add at least one item and quantity');
    const missing = filled.find(l => l.rate === '');
    if (missing) throw new Error(`Enter a rate for ${ref.item(missing.itemId)?.name}`);
    const id = await run<string>(sb.rpc('save_purchase_order', {
      p_purchase_order_id: order?.id ?? null, p_outlet_id: outletId, p_vendor_id: vendorId, p_location_id: storeId,
      p_lines: filled.map(l => {
        const p = parsePurchaseUnit(l.pu);
        return { item_id: l.itemId, pack_size_id: p.packSizeId, unit: p.unit, quantity: toNum(l.qty), rate: toNum(l.rate), gst_rate: l.gst === '' ? null : toNum(l.gst) };
      }),
      p_expected_date: expected || null, p_note: note.trim() || null,
    }));
    toast(submit ? await submitOrder(id) : 'Draft saved');
    onSaved(id);
    onClose();
  });

  return (
    <Modal open size="xl" title={order ? `Edit ${order.po_no}` : 'New purchase order'} onClose={onClose}
      footer={<>
        <span className="mr-auto self-center text-sm text-muted">Before GST {fmtMoney(subtotal)} · GST {fmtMoney(tax)} · <span className="font-semibold text-ink">Total {fmtMoney(subtotal + tax)}</span></span>
        <Button variant="secondary" onClick={onClose}>Cancel</Button>
        <Button variant="secondary" busy={busy} disabled={blocked} onClick={() => void save(false)}>Save draft</Button>
        {can('purchase.order') && <Button busy={busy} disabled={blocked} onClick={() => void save(true)}>Save and submit</Button>}
      </>}>
      <ErrorNote error={error ?? pricesQ.error ?? homesQ.error ?? tags.error} />
      {order?.decision_note && <Notice tone="warn">Sent back: {order.decision_note}</Notice>}
      {vendorId && !tags.loading && !tags.error && !tags.anyFor(vendorId) && <Notice tone="warn">No items are tagged for {vendorName} here. Add vendors on an item’s This outlet tab.</Notice>}
      <FormGrid cols={4}>
        <Field label="Vendor"><VendorSelect value={vendorId} onChange={setVendorId} /></Field>
        <Field label="Deliver to"><ReceivingSelect value={storeId} onChange={setStoreId} /></Field>
        <Field label="Expected on"><input className="input" type="date" value={expected} min={isoDay()} onChange={e => setExpected(e.target.value)} /></Field>
        <Field label="Note"><input className="input" value={note} onChange={e => setNote(e.target.value)} placeholder="Optional" /></Field>
      </FormGrid>
      <div className="mt-3 flex flex-wrap items-center gap-x-4 gap-y-1 text-sm text-muted">
        <span>{allItems ? `Showing every item ${vendorName || 'the vendor'} supplies here.` : `Showing items kept at ${deliverTo?.name ?? 'this location'}.`}</span>
        <Checkbox label="Show all items" checked={allItems} onChange={setAllItems} />
      </div>
      <div className="mt-3 flex flex-col gap-2">
        {lines.map(l => {
          const it = ref.item(l.itemId);
          const sells = !!prices.find(v => v.item_id === l.itemId);
          const home = l.itemId ? homeOf(l.itemId) : null;
          const elsewhere = it && deliverTo && !belongsAt(home, deliverTo, ref.receivingLocations);
          const typical = it?.variable_weight && toNum(it.alt_per_base) > 0 ? 1 / toNum(it.alt_per_base) : 0;
          const pieces = typical && l.pu && !l.pu.startsWith('pack:') ? toNum(l.qty) * toNum(ref.units.find(u => u.code === l.pu && u.base_code === 'pcs')?.factor_to_base) : 0;
          return (
            <div key={l.key} className="grid grid-cols-1 items-end gap-2 sm:grid-cols-[1fr_250px_120px_90px_110px_auto]">
              <Field label="Item" hint={unsupplied(l.itemId) ? `${vendorName} doesn’t supply this item here` : elsewhere ? `Usually received at ${home ? ref.location(home)?.name : 'the store'}` : l.itemId && vendorId && !sells ? 'This vendor has no price for it' : undefined}>
                <ItemSelect value={l.itemId} onChange={id => pickItem(l.key, id)} filter={itemFilter} disabled={!vendorId} placeholder={vendorId ? undefined : 'Choose a vendor first'} />
              </Field>
              <Field label="Quantity" hint={pieces > 0 ? `About ${fmtQty(pieces * typical, it?.base_unit)}; the actual weight is recorded on receipt` : undefined}>
                <div className="flex gap-1.5">
                  <input className="input min-w-0 flex-1" type="number" inputMode="decimal" min="0" step="any" value={l.qty} disabled={!it} onChange={e => setLine(l.key, { qty: e.target.value })} placeholder="0" />
                  <PurchaseUnitSelect item={it} value={l.pu} onChange={v => pickUnit(l.key, l.itemId, v)} />
                </div>
              </Field>
              <Field label="Rate (₹, before GST)"><input className="input text-right" type="number" min="0" step="any" value={l.rate} disabled={!it} onChange={e => setLine(l.key, { rate: e.target.value })} /></Field>
              <Field label="GST %"><input className="input text-right" type="number" min="0" max="100" step="any" value={l.gst} disabled={!it} onChange={e => setLine(l.key, { gst: e.target.value })} /></Field>
              <div className="pb-2 text-right text-sm tabular-nums">{fmtMoney(toNum(l.qty) * toNum(l.rate))}</div>
              <Button variant="ghost" onClick={() => setLines(ls => (ls.length > 1 ? ls.filter(x => x.key !== l.key) : ls))}>Remove</Button>
            </div>
          );
        })}
        <div><Button variant="secondary" size="sm" onClick={() => setLines(ls => [...ls, { key: Date.now(), itemId: '', pu: '', qty: '', rate: '', gst: '' }])}>Add another item</Button></div>
      </div>
    </Modal>
  );
}

// ---------------------------------------------------------------------------
// One order: lines, what has arrived, and the next step
// ---------------------------------------------------------------------------
function OrderDetail({ id, onClose, onChanged, onEdit }: { id: string; onClose: () => void; onChanged: () => void; onEdit: (o: PurchaseOrder) => void }) {
  const { can, org, outlet } = useAccess();
  const ref = useRefData();
  const toast = useToast();
  const { busy, error, act } = useAction();
  const q = useLoad(async () => {
    const [po, lines, receipts] = await Promise.all([
      run<PurchaseOrder>(sb.from('purchase_orders').select('*').eq('id', id).single()),
      run<PurchaseOrderLine[]>(sb.from('purchase_order_lines').select('*').eq('purchase_order_id', id).order('created_at')),
      run<{ id: string }[]>(sb.from('goods_receipts').select('id').eq('purchase_order_id', id).is('voided_at', null)),
    ]);
    return { po, lines, hasReceipt: receipts.length > 0 };
  }, [id]);
  const [ask, setAsk] = useState<'reject' | 'cancel' | 'close' | null>(null);
  const [askSent, setAskSent] = useState(false);
  const [askVia, setAskVia] = useState(false);
  const po = q.data?.po;
  const lines = q.data?.lines ?? [];
  // Something has come against it (even if all of it was rejected): it can be closed short, not cancelled.
  const hasReceipt = !!q.data?.hasReceipt;
  const closable = !!po && (po.status === 'partially_received' || (po.status === 'approved' && hasReceipt));
  const refresh = () => { q.reload(); onChanged(); };
  const packName = (pid: string) => ref.packSize(pid)?.name;

  const submit = () => act(async () => { toast(await submitOrder(id)); refresh(); });
  const approve = () => act(async () => { await run(sb.rpc('decide_purchase_order', { p_purchase_order_id: id, p_approve: true })); toast('Order approved. It can now be sent to the vendor and received.'); refresh(); });

  const markSent = (via: 'whatsapp' | 'print' | 'phone' | 'other') => act(async () => {
    await run(sb.rpc('mark_purchase_order_sent', { p_purchase_order_id: id, p_via: via }));
    toast('Marked as sent');
    setAskSent(false);
    setAskVia(false);
    refresh();
  });
  const acknowledge = () => act(async () => {
    await run(sb.rpc('mark_purchase_order_acknowledged', { p_purchase_order_id: id }));
    toast('Marked as acknowledged');
    refresh();
  });
  const vendor = po ? ref.vendor(po.vendor_id) : undefined;
  const number = vendorWhatsapp(vendor);
  const sendOnWhatsApp = () => {
    if (!po || !number) return;
    const text = orderMessage(po, lines, org?.organisation_name ?? '', outlet?.name ?? '', ref.location(po.deliver_to_location_id)?.name ?? '',
      itemId => ref.item(itemId)?.name ?? 'Item', l => lineQty(l.quantity, l.pack_size_id, l.unit, packName));
    window.open(`https://wa.me/${number}?text=${encodeURIComponent(text)}`, '_blank', 'noopener');
    void markSent('whatsapp');
  };
  const printOrder = () => {
    window.open(`${window.location.pathname}#/print/purchase-order/${id}`, '_blank');
    setAskSent(true);
  };
  const sendable = !!po && can('purchase.order') && ['approved', 'partially_received'].includes(po.status);

  const asks = useMemo(() => ({
    reject: { title: 'Send this order back', label: 'What needs changing?', confirm: 'Send back', rpc: 'decide_purchase_order', args: (r: string) => ({ p_purchase_order_id: id, p_approve: false, p_note: r }), done: 'Order sent back to draft' },
    cancel: { title: 'Cancel this order', label: 'Why?', confirm: 'Cancel order', rpc: 'cancel_purchase_order', args: (r: string) => ({ p_purchase_order_id: id, p_reason: r }), done: 'Order cancelled' },
    close: { title: 'Close this order short', label: 'Why won’t the rest come?', confirm: 'Close short', rpc: 'close_purchase_order', args: (r: string) => ({ p_purchase_order_id: id, p_reason: r }), done: 'Order closed. The rest is no longer on order.' },
  }), [id]);

  return (
    <Modal open size="xl" onClose={onClose}
      title={po ? <>{po.po_no} · {ref.vendor(po.vendor_id)?.name} <OrderStatus po={po} /></> : 'Purchase order'}
      footer={po && <>
        {can('purchase.order') && ['draft', 'submitted', 'approved'].includes(po.status) && !hasReceipt && <Button variant="danger" className="mr-auto" onClick={() => setAsk('cancel')}>Cancel order</Button>}
        {can('purchase.approve') && closable && <Button variant="danger" className="mr-auto" onClick={() => setAsk('close')}>Close short</Button>}
        <Button variant="secondary" onClick={onClose}>Close</Button>
        {can('purchase.order') && po.status === 'draft' && <Button variant="secondary" onClick={() => onEdit(po)}>Edit</Button>}
        {can('purchase.order') && po.status === 'draft' && <Button busy={busy} onClick={() => void submit()}>Submit for approval</Button>}
        {can('purchase.approve') && po.status === 'submitted' && <Button variant="secondary" onClick={() => setAsk('reject')}>Send back</Button>}
        {can('purchase.approve') && po.status === 'submitted' && <Button busy={busy} onClick={() => void approve()}>Approve</Button>}
        {sendable && !po.acknowledged_at && <Button variant="secondary" busy={busy} onClick={() => void acknowledge()}>Mark acknowledged</Button>}
        {sendable && <Button variant="secondary" onClick={printOrder}>Print or save as PDF</Button>}
        {sendable && !number && <span className="self-center text-xs text-muted">Add the vendor's WhatsApp number</span>}
        {sendable && <Button variant="secondary" disabled={!number} onClick={sendOnWhatsApp}>Send on WhatsApp</Button>}
        {sendable && !po.sent_at && <Button variant="secondary" onClick={() => setAskVia(true)}>Mark as sent</Button>}
        {can('purchase.receive') && ['approved', 'partially_received'].includes(po.status) && <Button onClick={() => navigate(`/receipts?po=${po.id}`)}>Receive goods</Button>}
      </>}>
      <ErrorNote error={error ?? q.error} />
      {po && (
        <>
          <p className="mb-3 text-sm text-muted">
            Ordered {fmtDate(po.order_date)}{po.expected_date && ` · expected ${fmtDate(po.expected_date)}`} · deliver to {ref.location(po.deliver_to_location_id)?.name}
            {po.submitted_at && ` · submitted ${fmtDateTime(po.submitted_at)}`}{po.decided_at && po.status !== 'draft' && ` · approved ${fmtDateTime(po.decided_at)}`}
            {po.note && ` · ${po.note}`}
          </p>
          {po.decision_note && <Notice tone={po.status === 'draft' ? 'warn' : 'info'}>{po.status === 'draft' ? 'Sent back: ' : 'Approver’s note: '}{po.decision_note}</Notice>}
          {po.sent_at && <p className="mb-3 text-sm text-muted">
            Sent {po.sent_via === 'whatsapp' ? 'on WhatsApp' : po.sent_via === 'print' ? 'by print' : po.sent_via === 'phone' ? 'by phone' : ''} {fmtDateTime(po.sent_at)}
            {po.acknowledged_at && ` · acknowledged ${fmtDateTime(po.acknowledged_at)}`}{po.acknowledgement_note && ` · ${po.acknowledgement_note}`}
          </p>}
          {po.close_reason && <Notice tone="warn">{po.status === 'cancelled' ? 'Cancelled' : 'Closed short'}: {po.close_reason}</Notice>}
          <DataTable rows={lines} rowKey={l => l.id} empty="No items"
            columns={[
              { label: 'Item', render: l => <span className="font-medium">{ref.item(l.item_id)?.name}</span> },
              { label: 'Ordered', num: true, render: l => lineQty(l.quantity, l.pack_size_id, l.unit, packName) },
              { label: 'Rate', num: true, render: l => fmtMoney(l.rate) },
              { label: 'GST', num: true, render: l => (l.gst_rate == null ? '—' : `${toNum(l.gst_rate)}%`) },
              { label: 'Amount', num: true, render: l => fmtMoney(l.amount) },
              { label: 'Received', num: true, render: l => {
                const got = toNum(l.received_in_base);
                const want = toNum(l.quantity_in_base);
                const tone = got === 0 ? 'text-muted' : got < want ? 'text-amber-700' : got > want ? 'text-sky-700' : 'text-green-700';
                const units = new Intl.NumberFormat('en-IN', { maximumFractionDigits: 3 }).format(got / (toNum(l.base_per_unit) || 1));
                return <span className={tone}>{units} of {lineQty(l.quantity, l.pack_size_id, l.unit, packName)}{got > want && ' (extra)'}</span>;
              } },
            ]}
            footer={<tr>
              <td colSpan={4} className="text-right text-muted">Before GST {fmtMoney(po.total_amount)} · GST {fmtMoney(po.tax_amount)}</td>
              <td className="num font-semibold">{fmtMoney(toNum(po.total_amount) + toNum(po.tax_amount))}</td>
              <td />
            </tr>} />
        </>
      )}
      {askSent && (
        <Modal open title="Mark as sent?" onClose={() => setAskSent(false)}
          footer={<><Button variant="secondary" onClick={() => setAskSent(false)}>Not yet</Button><Button busy={busy} onClick={() => void markSent('print')}>Mark as sent</Button></>}>
          <p className="text-sm">Once you have printed it or saved the PDF and given it to the vendor, mark the order as sent so everyone can see it has gone out.</p>
        </Modal>
      )}
      {askVia && (
        <Modal open title="How did you send it?" onClose={() => setAskVia(false)}
          footer={<><Button variant="secondary" onClick={() => setAskVia(false)}>Cancel</Button>
            <Button variant="secondary" busy={busy} onClick={() => void markSent('other')}>Other</Button>
            <Button busy={busy} onClick={() => void markSent('phone')}>By phone</Button></>}>
          <p className="text-sm">Tell everyone the order has gone out to the vendor. Use this when you called the vendor or sent it some other way.</p>
        </Modal>
      )}
      {ask && (
        <ReasonModal open title={asks[ask].title} label={asks[ask].label} confirmLabel={asks[ask].confirm} danger={ask !== 'reject'} onClose={() => setAsk(null)}
          onConfirm={async reason => { await run(sb.rpc(asks[ask].rpc, asks[ask].args(reason))); toast(asks[ask].done); refresh(); }} />
      )}
    </Modal>
  );
}

import { useEffect, useState } from 'react';
import { useAccess } from '../lib/access';
import { useRefData } from '../lib/refdata';
import { useAction, useLoad } from '../lib/hooks';
import { navigate, useRoute } from '../lib/router';
import { run, sb } from '../lib/supabase';
import { useVendorTags } from '../lib/vendorTags';
import { photoUrl, shrinkImage, uploadReceiptPhoto } from '../lib/photos';
import { addDays, dayStart, fmtDate, fmtDateTime, fmtMoney, fmtNum, fmtQty, isoDay, localDateTimeValue, toNum } from '../lib/format';
import { round6, stockUnit, unitsFor } from '../lib/units';
import type { GoodsReceipt, GoodsReceiptLine, Item, PurchaseOrder, PurchaseOrderLine, Unit, VendorItem } from '../lib/types';
import { Badge, Button, Checkbox, DataTable, ErrorNote, Field, FormGrid, Modal, Notice, PageHeader, ReasonModal, Select, Tabs, Toolbar, useToast } from '../components/ui';
import { ItemSelect, NeedsOutlet, PurchaseUnitSelect, ReceivingSelect, VendorSelect, parsePurchaseUnit, purchaseUnitValue } from '../components/inputs';
import { lineQty } from './PurchaseOrders';
import { useProfiles } from './StockCard';

export default function Receipts() {
  return <NeedsOutlet><ReceiptsInner /></NeedsOutlet>;
}

function ReceiptsInner() {
  const { outletId, outlet, can } = useAccess();
  const ref = useRefData();
  const route = useRoute();
  const toast = useToast();
  const people = useProfiles();
  const [from, setFrom] = useState(addDays(isoDay(), -29));
  const [to, setTo] = useState(isoDay());
  const [vendor, setVendor] = useState('');
  const [show, setShow] = useState('');
  const [receiving, setReceiving] = useState<string | null>(route.query.get('po') ?? (route.query.get('new') ? '' : null));
  const [openId, setOpenId] = useState<string | null>(null);
  const [voiding, setVoiding] = useState<GoodsReceipt | null>(null);

  const q = useLoad(async () => {
    let query = sb.from('goods_receipts').select('*').eq('outlet_id', outletId).order('received_at', { ascending: false }).limit(300);
    // Every purchase still waiting for sign-off shows, however old, so the dates are not used for it.
    if (show === 'unsigned') query = query.is('purchase_order_id', null).is('voided_at', null).is('signed_off_at', null);
    else query = query.gte('received_at', dayStart(from)).lt('received_at', dayStart(addDays(to, 1)));
    if (vendor) query = query.eq('vendor_id', vendor);
    const receipts = await run<GoodsReceipt[]>(query);
    const poIds = Array.from(new Set(receipts.map(r => r.purchase_order_id).filter((x): x is string => !!x)));
    const pos = poIds.length ? await run<{ id: string; po_no: string | null }[]>(sb.from('purchase_orders').select('id,po_no').in('id', poIds)) : [];
    return { receipts, poNo: new Map(pos.map(p => [p.id, p.po_no])) };
  }, [outletId, from, to, vendor, show]);

  return (
    <div>
      <PageHeader title="Goods receipts" subtitle={`${outlet?.name} · what vendors delivered, at the price on the bill`}
        actions={can('purchase.receive') && <Button onClick={() => setReceiving('')}>Receive goods</Button>} />
      <ErrorNote error={q.error} />
      <Toolbar>
        <Field label="From" hint={show === 'unsigned' ? 'Not used here' : undefined}><input className="input" type="date" value={from} disabled={show === 'unsigned'} onChange={e => setFrom(e.target.value)} /></Field>
        <Field label="To" hint={show === 'unsigned' ? 'Every date is shown' : undefined}><input className="input" type="date" value={to} disabled={show === 'unsigned'} onChange={e => setTo(e.target.value)} /></Field>
        <Field label="Vendor"><Select className="max-w-52" value={vendor} onChange={setVendor} placeholder="All vendors" options={ref.vendors.map(v => ({ value: v.id, label: v.name }))} /></Field>
        <Field label="Show"><Select className="max-w-56" value={show} onChange={setShow} options={[{ value: '', label: 'All receipts' }, { value: 'unsigned', label: 'Waiting for sign-off' }]} /></Field>
      </Toolbar>
      <DataTable rows={q.data?.receipts ?? []} rowKey={r => r.id} onRowClick={r => setOpenId(r.id)} empty={q.loading ? 'Loading…' : show === 'unsigned' ? 'Nothing is waiting for sign-off' : 'Nothing received in this period'}
        columns={[
          { label: 'Receipt', render: r => <span className="font-medium">{r.grn_no}</span> },
          { label: 'Received', render: r => <>{fmtDateTime(r.received_at)}<div className="text-xs text-muted">{people.get(r.received_by ?? '') || ''}</div></> },
          { label: 'Vendor', render: r => ref.vendor(r.vendor_id)?.name },
          { label: 'Order', render: r => (r.purchase_order_id ? <>{q.data?.poNo.get(r.purchase_order_id)}<PartialBadge r={r} block /></> : <><span className="text-muted">No order</span>{needsSignOff(r) && <div className="mt-0.5"><Badge tone="amber">Waiting for sign-off</Badge></div>}</>) },
          { label: 'Invoice', render: r => <>{r.invoice_no ?? '—'}{r.invoice_date && <div className="text-xs text-muted">{fmtDate(r.invoice_date)}</div>}</> },
          { label: 'Delivered to', render: r => ref.location(r.location_id)?.name },
          { label: 'Amount', num: true, render: r => fmtMoney(toNum(r.total_amount) + toNum(r.tax_amount)) },
          { label: '', render: r => r.voided_at
            ? <span title={r.void_reason ?? ''}><Badge tone="red">Voided</Badge></span>
            : can('purchase.approve') && <Button size="sm" variant="ghost" onClick={e => { e.stopPropagation(); setVoiding(r); }}>Void</Button> },
        ]} />
      {receiving !== null && <ReceiveGoods poId={receiving || null} onClose={() => setReceiving(null)} onSaved={id => { q.reload(); setOpenId(id); }} />}
      {openId && <ReceiptDetail id={openId} onClose={() => setOpenId(null)} onChanged={q.reload} />}
      <ReasonModal open={!!voiding} title="Void this receipt" label="Why?" confirmLabel="Void" danger onClose={() => setVoiding(null)}
        onConfirm={async reason => {
          if (!voiding) return;
          await run(sb.rpc('void_goods_receipt', { p_receipt_id: voiding.id, p_reason: reason }));
          toast('Receipt voided. Its stock is taken back out and the quantities are back on order.');
          q.reload();
        }} />
    </div>
  );
}

// Each receipt against an order says whether it left something on order or completed the order.
function PartialBadge({ r, block }: { r: GoodsReceipt; block?: boolean }) {
  if (r.voided_at || r.is_partial === null || r.is_partial === undefined) return null;
  const badge = r.is_partial ? <Badge tone="amber">Partial receipt</Badge> : <Badge tone="green">Completes the order</Badge>;
  return block ? <div className="mt-0.5">{badge}</div> : badge;
}

// A purchase made without an order waits for a manager to check it.
const needsSignOff = (r: GoodsReceipt) => !r.purchase_order_id && !r.voided_at && !r.signed_off_at;

export const REJECT_REASONS = ['Damaged', 'Poor quality', 'Wrong item', 'Expired', 'Short weight', 'Other'];

// ---------------------------------------------------------------------------
// Receive: against an approved order, or straight from a vendor
// ---------------------------------------------------------------------------
// For an item whose weight varies (whole chicken) a line has pieces and a
// weight instead of a quantity, and pu is what the bill is priced in (per
// piece or per kg).
type Line = {
  key: number; poLineId: string | null; itemId: string; pu: string; qty: string; rate: string; gst: string;
  pieces: string; weight: string; rej: string; reason: string; batch: string; expiry: string;
  remaining?: number; orderedLabel?: string; polUnit?: string | null; polBpu?: number; polRate?: string;
};
const blankLine = (): Line => ({ key: Date.now() + Math.random(), poLineId: null, itemId: '', pu: '', qty: '', rate: '', gst: '', pieces: '', weight: '', rej: '', reason: '', batch: '', expiry: '' });

// What a line adds up to, in the unit its rate is in, and in the order line's unit.
function lineAmounts(l: Line, it: Item | undefined, units: Unit[]): { billQty: number; inOrderUnit: number | null } {
  if (!it?.variable_weight) return { billQty: toNum(l.qty), inOrderUnit: toNum(l.qty) };
  const unit = (c: string | null | undefined) => units.find(u => u.code === c);
  const pu = unit(l.pu);
  const weightBase = toNum(l.weight) * toNum(unit(stockUnit(it))?.factor_to_base);
  const pieces = toNum(l.pieces);
  const billQty = !pu ? 0 : pu.base_code === it.base_unit ? weightBase / toNum(pu.factor_to_base) : pieces / toNum(pu.factor_to_base);
  if (!l.poLineId) return { billQty, inOrderUnit: null };
  const pol = unit(l.polUnit);
  const inOrderUnit = pol && pol.base_code === it.alt_unit ? pieces / toNum(pol.factor_to_base) : weightBase / (l.polBpu || 1);
  return { billQty, inOrderUnit };
}

function ReceiveGoods({ poId, onClose, onSaved }: { poId: string | null; onClose: () => void; onSaved: (id: string) => void }) {
  const { outletId, orgId } = useAccess();
  const ref = useRefData();
  const toast = useToast();
  const { busy, error, act } = useAction();
  const [mode, setMode] = useState('order');
  const [orderId, setOrderId] = useState(poId ?? '');
  const [vendorId, setVendorId] = useState('');
  const tags = useVendorTags(outletId);
  const [storeId, setStoreId] = useState(ref.receivingLocations.find(l => l.is_active)?.id ?? '');
  const [invoiceNo, setInvoiceNo] = useState('');
  const [invoiceDate, setInvoiceDate] = useState(isoDay());
  const [when, setWhen] = useState(localDateTimeValue());
  const [note, setNote] = useState('');
  const [finalDelivery, setFinalDelivery] = useState(false);
  const [lines, setLines] = useState<Line[]>([]);
  const [photo, setPhoto] = useState<File | null>(null);
  const setLine = (key: number, patch: Partial<Line>) => setLines(ls => ls.map(l => (l.key === key ? { ...l, ...patch } : l)));
  const packName = (pid: string) => ref.packSize(pid)?.name;
  const unitByCode = (c: string | null | undefined) => ref.units.find(u => u.code === c);

  const openQ = useLoad(() => run<PurchaseOrder[]>(sb.from('purchase_orders').select('*').eq('outlet_id', outletId)
    .in('status', ['approved', 'partially_received']).order('order_date')), [outletId]);
  const po = (openQ.data ?? []).find(o => o.id === orderId);

  // Lines of the chosen order, filled with what is still to come
  const poLinesQ = useLoad(async () => (orderId
    ? run<PurchaseOrderLine[]>(sb.from('purchase_order_lines').select('*').eq('purchase_order_id', orderId).order('created_at'))
    : [] as PurchaseOrderLine[]), [orderId]);
  useEffect(() => {
    if (mode !== 'order') return;
    if (po) { setVendorId(po.vendor_id); setStoreId(po.deliver_to_location_id); }
    setFinalDelivery(false);
    setLines((poLinesQ.data ?? []).map((l, i) => {
      const it = ref.item(l.item_id);
      const remaining = round6(Math.max(toNum(l.quantity_in_base) - toNum(l.received_in_base), 0) / toNum(l.base_per_unit));
      const pu = purchaseUnitValue({ packSizeId: l.pack_size_id, unit: l.unit });
      const byPiece = !!it?.variable_weight && unitByCode(l.unit)?.base_code === it.alt_unit;
      const variablePu = it?.variable_weight ? (l.unit && !l.pack_size_id ? l.unit : stockUnit(it)) : pu;
      return {
        key: i + 1, poLineId: l.id, itemId: l.item_id, pu: variablePu, rate: variablePu === l.unit ? String(toNum(l.rate)) : '',
        gst: l.gst_rate == null ? '' : String(toNum(l.gst_rate)),
        qty: !it?.variable_weight && remaining > 0 ? String(remaining) : '',
        pieces: byPiece && remaining > 0 ? String(round6(remaining * toNum(unitByCode(l.unit)?.factor_to_base))) : '',
        weight: '', rej: '', reason: '', batch: '', expiry: '',
        remaining, orderedLabel: lineQty(l.quantity, l.pack_size_id, l.unit, packName),
        polUnit: l.pack_size_id ? null : l.unit, polBpu: toNum(l.base_per_unit), polRate: String(toNum(l.rate)),
      };
    }));
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [poLinesQ.data, po?.id, mode]);

  const pricesQ = useLoad(async () => (vendorId
    ? run<VendorItem[]>(sb.from('vendor_items').select('*').eq('vendor_id', vendorId).is('valid_to', null))
    : [] as VendorItem[]), [vendorId]);
  const prices = pricesQ.data ?? [];

  const switchMode = (m: string) => {
    setMode(m);
    setFinalDelivery(false);
    if (m === 'direct') { setOrderId(''); setLines([blankLine()]); }
    else setLines([]);
  };
  const addExtra = () => setLines(ls => [...ls, blankLine()]);
  const pickItem = (key: number, itemId: string) => {
    const it = ref.item(itemId);
    const vp = prices.find(v => v.item_id === itemId && (!it?.variable_weight || !v.pack_size_id));
    setLine(key, {
      itemId, pu: vp ? purchaseUnitValue({ packSizeId: vp.pack_size_id, unit: vp.price_unit }) : it ? stockUnit(it) : '',
      rate: vp ? String(toNum(vp.rate)) : '', gst: it?.gst_rate == null ? '' : String(toNum(it.gst_rate)), qty: '', pieces: '', weight: '',
    });
  };
  const pickUnit = (l: Line, pu: string) => {
    const p = parsePurchaseUnit(pu);
    const vp = prices.find(v => v.item_id === l.itemId && (p.packSizeId ? v.pack_size_id === p.packSizeId : v.price_unit === p.unit));
    const fromOrder = l.poLineId && pu === l.polUnit ? l.polRate : undefined;
    setLine(l.key, { pu, rate: fromOrder ?? (vp ? String(toNum(vp.rate)) : l.poLineId ? '' : l.rate) });
  };

  const rows = lines.map(l => {
    const it = ref.item(l.itemId);
    const { billQty, inOrderUnit } = lineAmounts(l, it, ref.units);
    const accepted = it?.variable_weight ? toNum(l.weight) > 0 || toNum(l.pieces) > 0 : toNum(l.qty) > 0;
    const entered = accepted || toNum(l.rej) > 0;
    return { l, it, billQty, inOrderUnit, accepted, entered };
  });
  const filled = rows.filter(r => r.l.itemId && r.entered);
  const subtotal = filled.reduce((s, r) => s + r.billQty * toNum(r.l.rate), 0);
  const tax = filled.reduce((s, r) => s + (r.billQty * toNum(r.l.rate) * toNum(r.l.gst)) / 100, 0);
  const orderRows = rows.filter(r => r.l.poLineId && r.l.remaining !== undefined);
  const short = mode === 'order' && orderRows.some(r => (r.inOrderUnit ?? 0) < (r.l.remaining ?? 0) - 1e-6);
  // Final delivery closes the order only if this receipt has something against an order line
  // (the server ignores it on a receipt of extra items only), so it is offered only then.
  const closesShort = short && finalDelivery && orderRows.some(r => r.entered);
  const extra = mode === 'order' && filled.some(r => !r.l.poLineId || (r.inOrderUnit ?? 0) > (r.l.remaining ?? 0) + 1e-6);

  const save = () => act(async () => {
    if (mode === 'order' && !orderId) throw new Error('Choose the purchase order');
    if (!vendorId || !storeId) throw new Error('Choose the vendor and where the goods were delivered');
    if (filled.length === 0) throw new Error('Enter what was accepted or rejected for at least one item');
    const noReason = filled.find(r => toNum(r.l.rej) > 0 && !r.l.reason);
    if (noReason) throw new Error('Give a reason for the rejected goods');
    const partial = filled.find(r => r.it?.variable_weight && r.accepted && (toNum(r.l.pieces) <= 0 || toNum(r.l.weight) <= 0));
    if (partial) throw new Error(`${partial.it?.name}: enter how many pieces came and what they weighed`);
    const noRate = filled.find(r => r.l.rate === '' && (!r.l.poLineId || (r.it?.variable_weight && r.l.pu !== r.l.polUnit)));
    if (noRate) throw new Error(`Enter the rate on the bill for ${noRate.it?.name}`);
    const id = await run<string>(sb.rpc('post_goods_receipt', {
      p_outlet_id: outletId, p_vendor_id: vendorId, p_location_id: storeId,
      p_lines: filled.map(({ l, it }) => {
        const rate = l.rate === '' ? null : toNum(l.rate);
        const gst_rate = l.gst === '' ? null : toNum(l.gst);
        const rejected = toNum(l.rej) > 0
          ? { rejected_quantity: toNum(l.rej), reject_reason: l.reason }
          : {};
        const batch = it?.track_expiry ? { batch_no: l.batch.trim() || null, expiry_date: l.expiry || null } : {};
        if (it?.variable_weight) {
          return { purchase_order_line_id: l.poLineId, item_id: l.itemId, unit: l.pu, pieces: toNum(l.pieces), weight: toNum(l.weight), weight_unit: stockUnit(it), rate, gst_rate, ...rejected, ...batch };
        }
        const p = parsePurchaseUnit(l.pu);
        return { purchase_order_line_id: l.poLineId, item_id: l.itemId, pack_size_id: p.packSizeId, unit: p.unit, quantity: toNum(l.qty), rate, gst_rate, ...rejected, ...batch };
      }),
      p_purchase_order_id: mode === 'order' ? orderId : null, p_invoice_no: invoiceNo.trim() || null, p_invoice_date: invoiceDate || null,
      p_note: note.trim() || null, p_received_at: new Date(when).toISOString(), p_final_delivery: closesShort,
    }));
    // The photo goes up after the receipt is posted; if it fails the receipt stays.
    let photoFailed = false;
    if (photo) {
      try { await uploadReceiptPhoto(orgId, outletId, id, await shrinkImage(photo)); } catch { photoFailed = true; }
    }
    toast(photoFailed
      ? "Receipt posted. The photo didn't upload — add it from the receipt."
      : `Received ${filled.length} item${filled.length > 1 ? 's' : ''} at ${ref.location(storeId)?.name}${short ? (closesShort ? '. The order is closed; the rest is no longer expected.' : '. The rest stays on order.') : ''}`);
    onSaved(id);
    onClose();
  });

  return (
    <Modal open size="xl" title="Receive goods" onClose={onClose}
      footer={<>
        <span className="mr-auto self-center text-sm text-muted">Before GST {fmtMoney(subtotal)} · GST {fmtMoney(tax)} · <span className="font-semibold text-ink">Total {fmtMoney(subtotal + tax)}</span></span>
        <Button variant="secondary" onClick={onClose}>Cancel</Button>
        <Button busy={busy} onClick={() => void save()}>Post receipt</Button>
      </>}>
      <Tabs value={mode} onChange={switchMode} tabs={[{ key: 'order', label: 'Against a purchase order' }, { key: 'direct', label: 'Without an order' }]} />
      <ErrorNote error={error ?? openQ.error ?? poLinesQ.error} />
      <FormGrid cols={4}>
        {mode === 'order'
          ? <Field label="Purchase order"><Select value={orderId} onChange={setOrderId} placeholder={(openQ.data ?? []).length ? 'Choose an approved order' : 'No approved orders'}
              options={(openQ.data ?? []).map(o => ({ value: o.id, label: `${o.po_no} · ${ref.vendor(o.vendor_id)?.name ?? ''}` }))} /></Field>
          : <Field label="Vendor"><VendorSelect value={vendorId} onChange={setVendorId} /></Field>}
        <Field label="Delivered to"><ReceivingSelect value={storeId} onChange={setStoreId} /></Field>
        <Field label="Vendor’s invoice no."><input className="input" value={invoiceNo} onChange={e => setInvoiceNo(e.target.value)} /></Field>
        <Field label="Invoice date"><input className="input" type="date" value={invoiceDate} onChange={e => setInvoiceDate(e.target.value)} /></Field>
        <Field label="Received on"><input className="input" type="datetime-local" value={when} onChange={e => setWhen(e.target.value)} /></Field>
        <Field label="Note" className="sm:col-span-3"><input className="input" value={note} onChange={e => setNote(e.target.value)} placeholder="Optional, e.g. 2 crates damaged and sent back" /></Field>
        <Field label="Delivery note photo" hint={photo ? undefined : 'Optional. Take a photo of the bill or delivery note.'}>
          <input className="input h-auto py-1.5 text-sm file:mr-2 file:rounded file:border-0 file:bg-slate-100 file:px-2 file:py-1" type="file" accept="image/*"
            onChange={e => setPhoto(e.target.files?.[0] ?? null)} />
        </Field>
      </FormGrid>

      {mode === 'order' && orderId && <p className="mt-4 mb-2 text-sm text-muted">Accepted is filled with what is still to come. Change it to what you accept, more or less; leave 0 for anything that didn’t come. Goods turned away go under Rejected and are not added to stock.</p>}
      {mode === 'direct' && <p className="mt-4 mb-2 text-sm text-muted">Enter what you accept; rejected goods don’t go into stock.</p>}
      <div className="mt-3 flex flex-col gap-2">
        {rows.map(({ l, it, billQty }) => {
          const name = l.poLineId
            ? <Field label="Item" hint={`Ordered ${l.orderedLabel}; still to come ${fmtNum(l.remaining ?? 0, 3)}`}>
                <div className="input flex items-center bg-slate-50">{it?.name}</div>
              </Field>
            : <Field label={mode === 'order' ? 'Extra item (not on the order)' : 'Item'}><ItemSelect value={l.itemId} onChange={id => pickItem(l.key, id)} disabled={!vendorId} placeholder={vendorId ? undefined : 'Choose a vendor first'} filter={i => tags.supplies(i.id, vendorId)} /></Field>;
          const remove = !l.poLineId ? <Button variant="ghost" onClick={() => setLines(ls => ls.filter(x => x.key !== l.key))}>Remove</Button> : <span />;
          const gst = <Field label="GST %"><input className="input text-right" type="number" min="0" max="100" step="any" value={l.gst} disabled={!it} onChange={e => setLine(l.key, { gst: e.target.value })} /></Field>;
          const amount = <div className="pb-2 text-right text-sm tabular-nums">{fmtMoney(billQty * toNum(l.rate))}</div>;
          const rejUnit = it?.variable_weight ? l.pu : (() => { const p = parsePurchaseUnit(l.pu); return p.packSizeId ? packName(p.packSizeId) ?? 'pack' : p.unit ?? ''; })();
          const rejecting = toNum(l.rej) > 0;
          const extras = it && (
            <div className="grid grid-cols-1 items-start gap-2 sm:grid-cols-[130px_200px_180px_160px]">
              <Field label="Rejected" hint={rejUnit ? `in ${rejUnit}; not added to stock` : undefined}>
                <input className="input text-right" type="number" inputMode="decimal" min="0" step="any" value={l.rej} placeholder="0" onChange={e => setLine(l.key, { rej: e.target.value })} />
              </Field>
              {rejecting && <Field label="Reason"><Select value={l.reason} onChange={v => setLine(l.key, { reason: v })} placeholder="Choose a reason" options={REJECT_REASONS.map(r => ({ value: r, label: r }))} /></Field>}
              {it.track_expiry && <Field label="Batch no."><input className="input" value={l.batch} onChange={e => setLine(l.key, { batch: e.target.value })} placeholder="Optional" /></Field>}
              {it.track_expiry && <Field label="Expiry date"><input className="input" type="date" value={l.expiry} onChange={e => setLine(l.key, { expiry: e.target.value })} /></Field>}
            </div>
          );
          if (it?.variable_weight) {
            const each = toNum(l.pieces) > 0 && toNum(l.weight) > 0 ? toNum(l.weight) / toNum(l.pieces) : 0;
            return (
              <div key={l.key} className="flex flex-col gap-2 border-b border-line pb-3">
              <div className="grid grid-cols-1 items-end gap-2 sm:grid-cols-[1fr_110px_150px_200px_80px_110px_auto]">
                {name}
                <Field label="Pieces accepted"><input className="input text-right" type="number" inputMode="numeric" min="0" step="any" value={l.pieces} placeholder="0" onChange={e => setLine(l.key, { pieces: e.target.value })} /></Field>
                <Field label={`Weight accepted (${stockUnit(it)})`} hint={each ? `${fmtNum(each, 3)} ${stockUnit(it)} a piece` : undefined}>
                  <input className="input text-right" type="number" inputMode="decimal" min="0" step="any" value={l.weight} placeholder="0" onChange={e => setLine(l.key, { weight: e.target.value })} />
                </Field>
                <Field label="Rate (₹, before GST)">
                  <div className="flex gap-1.5">
                    <input className="input min-w-0 flex-1 text-right" type="number" min="0" step="any" value={l.rate} onChange={e => setLine(l.key, { rate: e.target.value })} />
                    <select className="input w-24 shrink-0" value={l.pu} onChange={e => pickUnit(l, e.target.value)} aria-label="Priced per">
                      {unitsFor(it, ref.units).map(u => <option key={u.code} value={u.code}>per {u.code}</option>)}
                    </select>
                  </div>
                </Field>
                {gst}{amount}{remove}
              </div>
              {extras}
              </div>
            );
          }
          return (
            <div key={l.key} className="flex flex-col gap-2 border-b border-line pb-3">
            <div className="grid grid-cols-1 items-end gap-2 sm:grid-cols-[1fr_250px_120px_80px_110px_auto]">
              {name}
              <Field label="Accepted">
                <div className="flex gap-1.5">
                  <input className="input min-w-0 flex-1" type="number" inputMode="decimal" min="0" step="any" value={l.qty} disabled={!it} placeholder="0"
                    onChange={e => setLine(l.key, { qty: e.target.value })} />
                  <PurchaseUnitSelect item={it} value={l.pu} onChange={v => pickUnit(l, v)} disabled={!!l.poLineId} />
                </div>
              </Field>
              <Field label="Rate (₹, before GST)"><input className="input text-right" type="number" min="0" step="any" value={l.rate} disabled={!it} onChange={e => setLine(l.key, { rate: e.target.value })} /></Field>
              {gst}{amount}{remove}
            </div>
            {extras}
            </div>
          );
        })}
        {(mode === 'direct' || orderId) && <div><Button variant="secondary" size="sm" onClick={addExtra}>{mode === 'order' ? 'Add an item that wasn’t ordered' : 'Add another item'}</Button></div>}
      </div>
      {extra && <div className="mt-3"><Notice tone="info">Some items are more than was ordered, or not on the order. They are received as extra.</Notice></div>}
      {short && (
        <div className="mt-3">
          <Notice tone="info">Less than was ordered has come. The rest stays on order for a later delivery.</Notice>
          {orderRows.some(r => r.entered) && <Checkbox label="Final delivery — the rest won’t come" checked={finalDelivery} onChange={setFinalDelivery} />}
        </div>
      )}
    </Modal>
  );
}

function ReceiptDetail({ id, onClose, onChanged }: { id: string; onClose: () => void; onChanged: () => void }) {
  const { can } = useAccess();
  const ref = useRefData();
  const toast = useToast();
  const people = useProfiles();
  const upload = useAction();
  const [signing, setSigning] = useState(false);
  const q = useLoad(async () => {
    const [r, lines] = await Promise.all([
      run<GoodsReceipt>(sb.from('goods_receipts').select('*').eq('id', id).single()),
      run<GoodsReceiptLine[]>(sb.from('goods_receipt_lines').select('*').eq('receipt_id', id).order('created_at')),
    ]);
    return { r, lines };
  }, [id]);
  const r = q.data?.r;
  const photoQ = useLoad(async () => (r?.photo_path ? photoUrl(r.photo_path) : null), [r?.photo_path]);
  const packName = (pid: string) => ref.packSize(pid)?.name;
  const lines = q.data?.lines ?? [];
  const anyRejected = lines.some(l => toNum(l.rejected_quantity) > 0);
  const anyBatch = lines.some(l => l.batch_no || l.expiry_date);
  const changed = () => { q.reload(); onChanged(); };

  const addPhoto = (file: File | undefined) => {
    if (!file || !r) return;
    void upload.act(async () => {
      await uploadReceiptPhoto(r.organisation_id, r.outlet_id, r.id, await shrinkImage(file));
      toast('Photo added');
      changed();
    });
  };
  const signedBy = r?.signed_off_by ? people.get(r.signed_off_by) : '';

  return (
    <Modal open size="lg" onClose={onClose} title={r ? <>{r.grn_no} · {ref.vendor(r.vendor_id)?.name} {r.voided_at && <Badge tone="red">Voided</Badge>}<PartialBadge r={r} /></> : 'Goods receipt'}
      footer={<>
        {r && !r.voided_at && can('purchase.receive') && <Button variant="secondary" className="mr-auto" onClick={() => { navigate(`/vendor-returns?receipt=${r.id}`); onClose(); }}>Return goods</Button>}
        {r && needsSignOff(r) && can('purchase.approve') && <Button onClick={() => setSigning(true)}>Sign off</Button>}
        <Button variant="secondary" onClick={onClose}>Close</Button>
      </>}>
      <ErrorNote error={q.error ?? upload.error} />
      {r && (
        <>
          <p className="mb-3 text-sm text-muted">
            Received {fmtDateTime(r.received_at)} at {ref.location(r.location_id)?.name}
            {r.invoice_no && ` · invoice ${r.invoice_no}`}{r.invoice_date && ` of ${fmtDate(r.invoice_date)}`}{r.note && ` · ${r.note}`}
          </p>
          {r.voided_at && <Notice tone="warn">Voided: {r.void_reason}</Notice>}
          {needsSignOff(r) && <div className="mb-3"><Badge tone="amber">Waiting for sign-off</Badge><span className="ml-2 text-xs text-muted">Bought without an order, so a manager checks it.</span></div>}
          {r.signed_off_at && (
            <p className="mb-3 text-sm">
              <Badge tone="green">{signedBy ? `Signed off by ${signedBy} on ${fmtDate(r.signed_off_at)}` : `Signed off on ${fmtDate(r.signed_off_at)}`}</Badge>
              {r.sign_off_note && <span className="ml-2 text-muted">{r.sign_off_note}</span>}
            </p>
          )}
          <DataTable rows={lines} rowKey={l => l.id}
            columns={[
              { label: 'Item', render: l => <>{ref.item(l.item_id)?.name}{!l.purchase_order_line_id && r.purchase_order_id && <span className="ml-1 text-xs text-muted">(not ordered)</span>}</> },
              { label: 'Accepted', num: true, render: l => {
                const it = ref.item(l.item_id);
                if (l.pieces == null) return lineQty(l.quantity, l.pack_size_id, l.unit, packName);
                const each = toNum(l.quantity_in_base) / toNum(l.pieces);
                return <>{fmtNum(l.pieces, 3)} pcs · {fmtQty(l.quantity_in_base, it?.base_unit)}<div className="text-xs text-muted">{fmtQty(each, it?.base_unit)} a piece</div></>;
              } },
              ...(anyRejected ? [{ label: 'Rejected', render: (l: GoodsReceiptLine) => (toNum(l.rejected_quantity) > 0
                ? <span className="text-red-700">{lineQty(l.rejected_quantity, l.pack_size_id, l.unit, packName)} rejected · {l.reject_reason}</span>
                : <span className="text-muted">—</span>) }] : []),
              ...(anyBatch ? [{ label: 'Batch and expiry', render: (l: GoodsReceiptLine) => (l.batch_no || l.expiry_date
                ? <>{l.batch_no ?? '—'}{l.expiry_date && <div className="text-xs text-muted">Expires {fmtDate(l.expiry_date)}</div>}</>
                : <span className="text-muted">—</span>) }] : []),
              { label: 'Rate', num: true, render: l => <>{fmtMoney(l.rate)}<span className="text-xs text-muted"> / {l.pack_size_id ? packName(l.pack_size_id) ?? 'pack' : l.unit}</span></> },
              { label: 'GST', num: true, render: l => (l.gst_rate == null ? '—' : `${toNum(l.gst_rate)}%`) },
              { label: 'Amount', num: true, render: l => fmtMoney(l.amount) },
            ]}
            footer={<tr><td colSpan={4 + (anyRejected ? 1 : 0) + (anyBatch ? 1 : 0)} className="text-right text-muted">Before GST {fmtMoney(r.total_amount)} · GST {fmtMoney(r.tax_amount)}</td><td className="num font-semibold">{fmtMoney(toNum(r.total_amount) + toNum(r.tax_amount))}</td></tr>} />

          <div className="mt-4">
            <div className="mb-1 text-xs font-medium text-slate-700">Delivery note photo</div>
            <div className="flex items-end gap-3">
              {r.photo_path && (photoQ.data
                ? <a href={photoQ.data} target="_blank" rel="noreferrer" title="Open the photo"><img src={photoQ.data} alt="Delivery note" className="h-24 w-24 rounded-md border border-line object-cover" /></a>
                : <div className="flex h-24 w-24 items-center justify-center rounded-md border border-line text-xs text-muted">{photoQ.loading ? 'Loading…' : 'Not available'}</div>)}
              {can('purchase.receive') && (
                <label className={`inline-flex h-8 cursor-pointer items-center rounded-md border border-line bg-white px-2.5 text-xs font-medium text-ink hover:border-slate-400 focus-within:ring-2 focus-within:ring-slate-400 focus-within:ring-offset-1 ${upload.busy ? 'opacity-60' : ''}`}>
                  {upload.busy ? 'Uploading…' : r.photo_path ? 'Replace photo' : 'Add photo'}
                  <input type="file" accept="image/*" className="sr-only" disabled={upload.busy}
                    onChange={e => { addPhoto(e.target.files?.[0]); e.target.value = ''; }} />
                </label>
              )}
              {!r.photo_path && !can('purchase.receive') && <span className="text-sm text-muted">No photo</span>}
            </div>
          </div>
        </>
      )}
      <ReasonModal open={signing} title="Sign off this purchase" label="Note (optional)" confirmLabel="Sign off" required={false} onClose={() => setSigning(false)}
        onConfirm={async note => {
          await run(sb.rpc('sign_off_goods_receipt', { p_receipt_id: id, p_note: note || null }));
          toast('Receipt signed off');
          changed();
        }} />
    </Modal>
  );
}

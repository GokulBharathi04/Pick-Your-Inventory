import { useEffect, useRef, useState } from 'react';
import { useAccess } from '../lib/access';
import { useRefData } from '../lib/refdata';
import { useAction, useLoad } from '../lib/hooks';
import { navigate, useRoute } from '../lib/router';
import { run, sb } from '../lib/supabase';
import { round6, stockUnit } from '../lib/units';
import { addDays, dayStart, fmtDate, fmtDateTime, fmtMoney, isoDay, localDateTimeValue, toNum } from '../lib/format';
import type { GoodsReceipt, GoodsReceiptLine, VendorReturn, VendorReturnLine } from '../lib/types';
import { Badge, Button, DataTable, ErrorNote, Field, FormGrid, Modal, Notice, PageHeader, ReasonModal, Select, Toolbar, useToast } from '../components/ui';
import { ItemSelect, NeedsOutlet, PurchaseUnitSelect, ReceivingSelect, VendorSelect, parsePurchaseUnit, purchaseUnitValue } from '../components/inputs';
import { lineQty } from './PurchaseOrders';
import { REJECT_REASONS } from './Receipts';
import { useProfiles } from './StockCard';

export default function VendorReturns() {
  return <NeedsOutlet><VendorReturnsInner /></NeedsOutlet>;
}

function VendorReturnsInner() {
  const { outletId, outlet, can } = useAccess();
  const ref = useRefData();
  const route = useRoute();
  const [from, setFrom] = useState(addDays(isoDay(), -29));
  const [to, setTo] = useState(isoDay());
  const [vendor, setVendor] = useState('');
  // ?receipt=<id> (from a goods receipt) opens the form for that receipt
  const [creating, setCreating] = useState<string | null>(route.query.get('receipt') ?? (route.query.get('new') ? '' : null));
  const [openId, setOpenId] = useState<string | null>(null);

  const q = useLoad(async () => {
    let query = sb.from('vendor_returns').select('*').eq('outlet_id', outletId)
      .gte('returned_at', dayStart(from)).lt('returned_at', dayStart(addDays(to, 1))).order('returned_at', { ascending: false }).limit(300);
    if (vendor) query = query.eq('vendor_id', vendor);
    return run<VendorReturn[]>(query);
  }, [outletId, from, to, vendor]);

  const closeForm = () => { setCreating(null); if (route.query.get('receipt') || route.query.get('new')) navigate('/vendor-returns'); };

  return (
    <div>
      <PageHeader title="Returns to vendor" subtitle={`${outlet?.name} · goods sent back after they were received`}
        actions={can('purchase.receive') && <Button onClick={() => setCreating('')}>New return</Button>} />
      <ErrorNote error={q.error} />
      <Toolbar>
        <Field label="From"><input className="input" type="date" value={from} onChange={e => setFrom(e.target.value)} /></Field>
        <Field label="To"><input className="input" type="date" value={to} onChange={e => setTo(e.target.value)} /></Field>
        <Field label="Vendor"><Select className="max-w-52" value={vendor} onChange={setVendor} placeholder="All vendors" options={ref.vendors.map(v => ({ value: v.id, label: v.name }))} /></Field>
      </Toolbar>
      <DataTable rows={q.data ?? []} rowKey={r => r.id} onRowClick={r => setOpenId(r.id)} empty={q.loading ? 'Loading…' : 'Nothing returned in this period'}
        columns={[
          { label: 'Return', render: r => <span className="font-medium">{r.return_no}</span> },
          { label: 'Date', render: r => fmtDateTime(r.returned_at) },
          { label: 'Vendor', render: r => ref.vendor(r.vendor_id)?.name },
          { label: 'Taken from', render: r => ref.location(r.location_id)?.name },
          { label: 'Total', num: true, render: r => fmtMoney(r.total_amount) },
          { label: 'Status', render: r => (r.voided_at ? <span title={r.void_reason ?? ''}><Badge tone="red">Void</Badge></span> : <Badge tone="green">Posted</Badge>) },
        ]} />
      {creating !== null && <NewReturn receiptId={creating || null} onClose={closeForm} onSaved={id => { q.reload(); setOpenId(id); }} />}
      {openId && <ReturnDetail id={openId} onClose={() => setOpenId(null)} onChanged={q.reload} />}
    </div>
  );
}

// One line of the form: from a receipt line (rl set) or free (item, unit, rate).
type Line = { key: number; rl: GoodsReceiptLine | null; vw?: boolean; itemId: string; pu: string; qty: string; rate: string; reason: string };
const blankLine = (): Line => ({ key: Date.now() + Math.random(), rl: null, itemId: '', pu: '', qty: '', rate: '', reason: '' });

function NewReturn({ receiptId, onClose, onSaved }: { receiptId: string | null; onClose: () => void; onSaved: (id: string) => void }) {
  const { outletId } = useAccess();
  const ref = useRefData();
  const toast = useToast();
  const { busy, error, act } = useAction();
  const [vendorId, setVendorId] = useState('');
  const [receipt, setReceipt] = useState(receiptId ?? '');
  const [locationId, setLocationId] = useState(ref.receivingLocations.find(l => l.is_active)?.id ?? '');
  const [when, setWhen] = useState(localDateTimeValue());
  const [note, setNote] = useState('');
  const [lines, setLines] = useState<Line[]>([blankLine()]);
  const setLine = (key: number, patch: Partial<Line>) => setLines(ls => ls.map(l => (l.key === key ? { ...l, ...patch } : l)));
  const packName = (pid: string) => ref.packSize(pid)?.name;

  // The vendor's receipts that stand; arriving with ?receipt= also fixes the vendor and location.
  const receiptsQ = useLoad(async () => (vendorId || receiptId
    ? run<GoodsReceipt[]>(sb.from('goods_receipts').select('*').eq('outlet_id', outletId).is('voided_at', null)
        .eq(receiptId && !vendorId ? 'id' : 'vendor_id', receiptId && !vendorId ? receiptId : vendorId).order('received_at', { ascending: false }).limit(100))
    : []), [outletId, vendorId, receiptId]);
  const grn = (receiptsQ.data ?? []).find(r => r.id === receipt);

  const chooseVendor = (v: string) => { setVendorId(v); setReceipt(''); setLines([blankLine()]); };
  const chooseReceipt = async (id: string) => {
    setReceipt(id);
    const r = (receiptsQ.data ?? []).find(x => x.id === id);
    if (!id || !r) { setLines([blankLine()]); return; }
    setVendorId(r.vendor_id);
    if (ref.location(r.location_id)?.receives_goods && ref.location(r.location_id)?.is_active) setLocationId(r.location_id);
    await fillFromReceipt(id);
  };
  const fillFromReceipt = (id: string) => act(async () => {
    const rls = await run<GoodsReceiptLine[]>(sb.from('goods_receipt_lines').select('*').eq('receipt_id', id).order('created_at'));
    // what an earlier return that still stands has already taken back
    const standing = await run<{ id: string }[]>(sb.from('vendor_returns').select('id').eq('goods_receipt_id', id).is('voided_at', null));
    const taken = standing.length
      ? await run<{ goods_receipt_line_id: string; quantity: number | string; quantity_in_base: number | string }[]>(sb.from('vendor_return_lines').select('goods_receipt_line_id,quantity,quantity_in_base').in('return_id', standing.map(x => x.id)))
      : [];
    const back = new Map<string, number>();
    const backBase = new Map<string, number>();
    taken.forEach(t => {
      back.set(t.goods_receipt_line_id, (back.get(t.goods_receipt_line_id) ?? 0) + toNum(t.quantity));
      backBase.set(t.goods_receipt_line_id, (backBase.get(t.goods_receipt_line_id) ?? 0) + toNum(t.quantity_in_base));
    });
    setLines(rls.filter(l => toNum(l.quantity) > 0).map(l => {
      const it = ref.item(l.item_id);
      let rl = { ...l, quantity: toNum(l.quantity) - (back.get(l.id) ?? 0) };
      // An item whose weight varies goes back by weight, in its stock unit, valued at the receipt's rate per weight.
      const su = it?.variable_weight ? ref.units.find(u => u.code === stockUnit(it)) : undefined;
      if (it && su) {
        const f = toNum(su.factor_to_base);
        rl = { ...rl, pack_size_id: null, unit: su.code, quantity: round6((toNum(l.quantity_in_base) - (backBase.get(l.id) ?? 0)) / f), rate: round6(toNum(l.rate_per_base) * f) };
      }
      return { ...blankLine(), rl, vw: !!su, itemId: l.item_id, qty: '0', reason: '' };
    }));
  });

  // Arriving from a receipt: fill its lines once it has loaded.
  const primed = useRef(false);
  useEffect(() => {
    if (receiptId && !primed.current && grn) { primed.current = true; void chooseReceipt(receiptId); }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [grn]);

  const rows = lines.map(l => ({ l, it: ref.item(l.itemId) }));
  const entered = rows.filter(r => toNum(r.l.qty) > 0);
  const rateOf = (l: Line) => (l.rl ? toNum(l.rl.rate) : toNum(l.rate));
  const total = entered.reduce((s, r) => s + toNum(r.l.qty) * rateOf(r.l), 0);

  const save = () => act(async () => {
    if (!vendorId || !locationId) throw new Error('Choose the vendor and where the goods are taken from');
    if (entered.length === 0) throw new Error('Enter a quantity to return for at least one item');
    if (entered.some(r => !r.l.reason)) throw new Error('Give a reason for each returned item');
    const noRate = entered.find(r => !r.l.rl && r.l.rate === '');
    if (noRate) throw new Error(`Enter the rate for ${noRate.it?.name}`);
    const id = await run<string>(sb.rpc('post_vendor_return', {
      p_outlet_id: outletId, p_vendor_id: vendorId, p_location_id: locationId,
      p_lines: entered.map(({ l }) => l.rl
        ? { goods_receipt_line_id: l.rl.id, ...(l.vw ? { unit: l.rl.unit } : {}), quantity: toNum(l.qty), reason: l.reason }
        : { item_id: l.itemId, pack_size_id: parsePurchaseUnit(l.pu).packSizeId, unit: parsePurchaseUnit(l.pu).unit, quantity: toNum(l.qty), rate: toNum(l.rate), reason: l.reason }),
      p_goods_receipt_id: receipt || null, p_note: note.trim() || null, p_returned_at: new Date(when).toISOString(),
    }));
    toast(`Returned ${entered.length} item${entered.length > 1 ? 's' : ''} to ${ref.vendor(vendorId)?.name}`);
    onSaved(id);
    onClose();
  });

  return (
    <Modal open size="xl" title="Return to vendor" onClose={onClose}
      footer={<>
        <span className="mr-auto self-center text-sm text-muted">Total <span className="font-semibold text-ink">{fmtMoney(total)}</span> before GST</span>
        <Button variant="secondary" onClick={onClose}>Cancel</Button>
        <Button busy={busy} onClick={() => void save()}>Post return</Button>
      </>}>
      <ErrorNote error={error ?? receiptsQ.error} />
      <FormGrid cols={4}>
        <Field label="Vendor"><VendorSelect value={vendorId} onChange={chooseVendor} disabled={!!receipt} /></Field>
        <Field label="Taken from"><ReceivingSelect value={locationId} onChange={setLocationId} /></Field>
        <Field label="From receipt (optional)"><Select value={receipt} onChange={id => void chooseReceipt(id)} placeholder={vendorId ? 'No receipt' : 'Choose a vendor first'} disabled={!vendorId}
          options={(receiptsQ.data ?? []).map(r => ({ value: r.id, label: `${r.grn_no} · ${fmtDate(r.received_at)}${r.invoice_no ? ` · ${r.invoice_no}` : ''}` }))} /></Field>
        <Field label="Returned on"><input className="input" type="datetime-local" value={when} onChange={e => setWhen(e.target.value)} /></Field>
      </FormGrid>
      <div className="mt-3 space-y-2">
        {receipt
          ? <DataTable rows={rows} rowKey={r => String(r.l.key)} empty="Nothing on this receipt can be returned"
              columns={[
                { label: 'Item', render: r => r.it?.name },
                { label: 'Received', num: true, render: r => (r.l.rl ? lineQty(r.l.rl.quantity, r.l.rl.pack_size_id, r.l.rl.unit, packName) : '') },
                { label: 'Return', render: r => <input className="input w-24" type="number" min="0" step="any" value={r.l.qty} onChange={e => setLine(r.l.key, { qty: e.target.value })} aria-label={`Return ${r.it?.name}`} /> },
                { label: 'Reason', render: r => (toNum(r.l.qty) > 0
                  ? <Select value={r.l.reason} onChange={v => setLine(r.l.key, { reason: v })} placeholder="Choose a reason" options={REJECT_REASONS.map(x => ({ value: x, label: x }))} />
                  : <span className="text-muted">—</span>) },
                { label: 'Rate', num: true, render: r => (r.l.rl ? fmtMoney(r.l.rl.rate) : '') },
              ]} />
          : (
            <>
              {rows.map(({ l, it }) => (
                <div key={l.key} className="flex flex-wrap items-end gap-2">
                  <Field label="Item" className="min-w-52 flex-1"><ItemSelect value={l.itemId} onChange={id => { const i = ref.item(id); setLine(l.key, { itemId: id, pu: i ? purchaseUnitValue({ packSizeId: null, unit: i.stock_unit }) : '' }); }} /></Field>
                  <Field label="Quantity">
                    <div className="flex gap-1.5"><input className="input w-24" type="number" min="0" step="any" value={l.qty} onChange={e => setLine(l.key, { qty: e.target.value })} disabled={!it} />
                      <PurchaseUnitSelect item={it} value={l.pu} onChange={pu => setLine(l.key, { pu })} /></div>
                  </Field>
                  <Field label="Rate (₹)"><input className="input w-28" type="number" min="0" step="any" value={l.rate} onChange={e => setLine(l.key, { rate: e.target.value })} disabled={!it} /></Field>
                  <Field label="Reason"><Select className="w-44" value={l.reason} onChange={v => setLine(l.key, { reason: v })} placeholder="Choose a reason" options={REJECT_REASONS.map(x => ({ value: x, label: x }))} /></Field>
                  {lines.length > 1 && <Button variant="ghost" size="sm" onClick={() => setLines(ls => ls.filter(x => x.key !== l.key))}>Remove</Button>}
                </div>
              ))}
              <Button variant="secondary" size="sm" onClick={() => setLines(ls => [...ls, blankLine()])}>Add item</Button>
            </>
          )}
      </div>
      <div className="mt-3"><Field label="Note (optional)"><input className="input" value={note} onChange={e => setNote(e.target.value)} /></Field></div>
      {receipt && <p className="mt-2 text-xs text-muted">Quantities are what is still with you from this receipt: what was accepted, less earlier returns.</p>}
    </Modal>
  );
}

function ReturnDetail({ id, onClose, onChanged }: { id: string; onClose: () => void; onChanged: () => void }) {
  const { can } = useAccess();
  const ref = useRefData();
  const toast = useToast();
  const people = useProfiles();
  const [voiding, setVoiding] = useState(false);
  const q = useLoad(async () => {
    const [r, lines] = await Promise.all([
      run<VendorReturn>(sb.from('vendor_returns').select('*').eq('id', id).single()),
      run<VendorReturnLine[]>(sb.from('vendor_return_lines').select('*').eq('return_id', id).order('created_at')),
    ]);
    const grn = r.goods_receipt_id ? await run<{ grn_no: string | null }>(sb.from('goods_receipts').select('grn_no').eq('id', r.goods_receipt_id).single()) : null;
    return { r, lines, grn: grn?.grn_no ?? null };
  }, [id]);
  const r = q.data?.r;
  const packName = (pid: string) => ref.packSize(pid)?.name;
  return (
    <Modal open size="lg" onClose={onClose} title={r ? <>{r.return_no} · {ref.vendor(r.vendor_id)?.name} {r.voided_at && <Badge tone="red">Void</Badge>}</> : 'Return to vendor'}
      footer={<>
        {r && !r.voided_at && can('purchase.approve') && <Button variant="danger" className="mr-auto" onClick={() => setVoiding(true)}>Void return</Button>}
        <Button variant="secondary" onClick={onClose}>Close</Button>
      </>}>
      <ErrorNote error={q.error} />
      {r && (
        <>
          <p className="mb-3 text-sm text-muted">
            Returned {fmtDateTime(r.returned_at)} from {ref.location(r.location_id)?.name}
            {q.data?.grn && ` · against ${q.data.grn}`}{r.created_by && people.get(r.created_by) ? ` · by ${people.get(r.created_by)}` : ''}{r.note && ` · ${r.note}`}
          </p>
          {r.voided_at && <Notice tone="warn">Void: {r.void_reason}. The stock is back.</Notice>}
          <DataTable rows={q.data?.lines ?? []} rowKey={l => l.id}
            columns={[
              { label: 'Item', render: l => ref.item(l.item_id)?.name },
              { label: 'Returned', num: true, render: l => lineQty(l.quantity, l.pack_size_id, l.unit, packName) },
              { label: 'Reason', render: l => l.reason },
              { label: 'Rate', num: true, render: l => <>{fmtMoney(l.rate)}<span className="text-xs text-muted"> / {l.pack_size_id ? packName(l.pack_size_id) ?? 'pack' : l.unit}</span></> },
              { label: 'Amount', num: true, render: l => fmtMoney(l.amount) },
            ]}
            footer={<tr><td colSpan={4} className="text-right text-muted">Total</td><td className="num font-semibold">{fmtMoney(r.total_amount)}</td></tr>} />
        </>
      )}
      <ReasonModal open={voiding} title="Void this return" label="Why?" confirmLabel="Void return" danger onClose={() => setVoiding(false)}
        onConfirm={async reason => {
          await run(sb.rpc('void_vendor_return', { p_return_id: id, p_reason: reason }));
          toast('Return voided. The stock is back.');
          q.reload();
          onChanged();
        }} />
    </Modal>
  );
}

import { useEffect } from 'react';
import { useRefData } from '../lib/refdata';
import { useLoad } from '../lib/hooks';
import { run, sb } from '../lib/supabase';
import { fmtDate, fmtMoney, toNum } from '../lib/format';
import type { Organisation, Outlet, PurchaseOrder, PurchaseOrderLine } from '../lib/types';
import { Button, ErrorNote, Loading } from '../components/ui';
import { lineQty } from './PurchaseOrders';

// A purchase order laid out for A4, opened in its own tab (#/print/purchase-order/<id>).
// It sits outside the side-menu shell and loads its own data.
export default function PurchaseOrderPrint({ id }: { id: string }) {
  const ref = useRefData();
  const q = useLoad(async () => {
    const po = await run<PurchaseOrder>(sb.from('purchase_orders').select('*').eq('id', id).single());
    const [lines, org, outlet] = await Promise.all([
      run<PurchaseOrderLine[]>(sb.from('purchase_order_lines').select('*').eq('purchase_order_id', id).order('created_at')),
      run<Organisation>(sb.from('organisations').select('*').eq('id', po.organisation_id).single()),
      run<Outlet>(sb.from('outlets').select('*').eq('id', po.outlet_id).single()),
    ]);
    return { po, lines, org, outlet };
  }, [id]);

  // "Save as PDF" suggests the page title as the file name.
  const poNo = q.data?.po.po_no;
  const vendorName = q.data ? ref.vendor(q.data.po.vendor_id)?.name : undefined;
  useEffect(() => {
    if (!poNo) return;
    const before = document.title;
    document.title = vendorName ? `${poNo} — ${vendorName}` : poNo;
    return () => { document.title = before; };
  }, [poNo, vendorName]);

  if (q.error) return <div className="p-6"><ErrorNote error={q.error} /></div>;
  if (!q.data || ref.loading) return <Loading />;
  const { po, lines, org, outlet } = q.data;
  const vendor = ref.vendor(po.vendor_id);
  const packName = (pid: string) => ref.packSize(pid)?.name;
  const place = (a: { address_line1: string | null; address_line2: string | null; city: string | null; pincode?: string | null }) =>
    [a.address_line1, a.address_line2, a.city, a.pincode].filter(Boolean).join(', ');

  return (
    <div className="print-sheet mx-auto max-w-[210mm] bg-white p-8 text-sm text-ink">
      <div className="no-print mb-4 flex justify-end gap-2">
        <Button onClick={() => window.print()}>Print</Button>
      </div>
      <div className="flex items-start justify-between gap-6 border-b border-line pb-4">
        <div>
          <div className="text-xl font-semibold">{org.legal_name || org.name}</div>
          {org.gstin && <div className="text-muted">GSTIN {org.gstin}</div>}
          <div className="text-muted">{outlet.name}</div>
          {place(org) && <div className="text-muted">{place(org)}</div>}
          {org.phone && <div className="text-muted">{org.phone}</div>}
        </div>
        <div className="text-right">
          <div className="text-xl font-semibold">Purchase order</div>
          <div className="font-medium">{po.po_no}</div>
          <div className="text-muted">Date {fmtDate(po.order_date)}</div>
          {po.expected_date && <div className="text-muted">Expected on {fmtDate(po.expected_date)}</div>}
        </div>
      </div>

      <div className="grid grid-cols-2 gap-6 py-4">
        <div>
          <div className="text-xs font-semibold tracking-wide text-muted uppercase">Vendor</div>
          <div className="font-medium">{vendor?.name}</div>
          {vendor?.gstin && <div className="text-muted">GSTIN {vendor.gstin}</div>}
          {vendor && place(vendor) && <div className="text-muted">{place(vendor)}</div>}
          {(vendor?.phone || vendor?.whatsapp) && <div className="text-muted">{vendor.whatsapp || vendor.phone}</div>}
        </div>
        <div>
          <div className="text-xs font-semibold tracking-wide text-muted uppercase">Deliver to</div>
          <div className="font-medium">{ref.location(po.deliver_to_location_id)?.name}</div>
          <div className="text-muted">{outlet.name}</div>
          {(place(outlet) || place(org)) && <div className="text-muted">{place(outlet) || place(org)}</div>}
        </div>
      </div>

      <table className="print-table w-full border-collapse">
        <thead>
          <tr>
            <th className="text-left">#</th>
            <th className="text-left">Item</th>
            <th className="num">Quantity</th>
            <th className="num">Rate</th>
            <th className="num">GST</th>
            <th className="num">Amount</th>
          </tr>
        </thead>
        <tbody>
          {lines.map((l, i) => (
            <tr key={l.id}>
              <td>{i + 1}</td>
              <td className="font-medium">{ref.item(l.item_id)?.name}</td>
              <td className="num">{lineQty(l.quantity, l.pack_size_id, l.unit, packName)}</td>
              <td className="num">{fmtMoney(l.rate)}</td>
              <td className="num">{l.gst_rate == null ? '—' : `${toNum(l.gst_rate)}%`}</td>
              <td className="num">{fmtMoney(l.amount)}</td>
            </tr>
          ))}
        </tbody>
      </table>

      <div className="mt-4 ml-auto w-64">
        <div className="flex justify-between py-0.5"><span className="text-muted">Before GST</span><span className="tabular-nums">{fmtMoney(po.total_amount)}</span></div>
        <div className="flex justify-between py-0.5"><span className="text-muted">GST</span><span className="tabular-nums">{fmtMoney(po.tax_amount)}</span></div>
        <div className="mt-1 flex justify-between border-t border-ink pt-1 font-semibold"><span>Total</span><span className="tabular-nums">{fmtMoney(toNum(po.total_amount) + toNum(po.tax_amount))}</span></div>
      </div>

      {po.note && <p className="mt-6"><span className="font-medium">Note: </span>{po.note}</p>}
      <p className="mt-10 text-xs text-muted">Please confirm this order and the delivery date.</p>
    </div>
  );
}

import { fmtDate } from './format';
import type { PurchaseOrder, PurchaseOrderLine } from './types';

// A vendor's number as wa.me wants it: digits only, one leading 0 dropped (098400 12345),
// with 91 in front of a ten-digit number. Anything that isn't ten digits or twelve and
// more is treated as missing.
export function whatsappNumber(raw: string | null | undefined): string | null {
  let digits = (raw ?? '').replace(/\D/g, '');
  if (digits.startsWith('0')) digits = digits.slice(1);
  const full = digits.length === 10 ? `91${digits}` : digits;
  return full.length >= 12 ? full : null;
}

// The vendor's WhatsApp number if it is usable, otherwise their phone.
export function vendorWhatsapp(v: { whatsapp?: string | null; phone?: string | null } | undefined): string | null {
  return whatsappNumber(v?.whatsapp) ?? whatsappNumber(v?.phone);
}

// The order as plain text for the vendor. No prices: vendors see the order,
// not the totals.
export function orderMessage(
  po: Pick<PurchaseOrder, 'po_no' | 'order_date' | 'expected_date'>,
  lines: PurchaseOrderLine[],
  orgName: string,
  outletName: string,
  deliverTo: string,
  itemName: (itemId: string) => string,
  qtyText: (line: PurchaseOrderLine) => string,
): string {
  return [
    `Purchase order ${po.po_no ?? ''} · ${fmtDate(po.order_date)}`,
    `${orgName} · ${outletName}`,
    `Deliver to: ${deliverTo}`,
    po.expected_date ? `Needed by: ${fmtDate(po.expected_date)}` : null,
    '',
    ...lines.map(l => `${itemName(l.item_id)}: ${qtyText(l)}`),
    '',
    'Please confirm this order and when you can deliver. Thank you.',
  ].filter(x => x !== null).join('\n');
}

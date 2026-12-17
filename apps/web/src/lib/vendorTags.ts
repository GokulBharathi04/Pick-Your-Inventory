import { useMemo } from 'react';
import { useLoad } from './hooks';
import { sb, selectAll } from './supabase';
import type { ItemOutletVendor } from './types';

// Which vendors may supply which items at an outlet (item_outlet_vendors).
export function useVendorTags(outletId: string | null) {
  const q = useLoad(async () => (outletId
    ? selectAll<ItemOutletVendor>((from, to) => sb.from('item_outlet_vendors').select('*').eq('outlet_id', outletId).order('item_id').order('vendor_id').range(from, to))
    : [] as ItemOutletVendor[]), [outletId]);
  return useMemo(() => {
    const rows = q.data ?? [];
    return {
      loading: q.loading,
      error: q.error,
      supplies: (itemId: string, vendorId: string) => rows.some(r => r.item_id === itemId && r.vendor_id === vendorId),
      vendorsOf: (itemId: string) => rows.filter(r => r.item_id === itemId).map(r => r.vendor_id),
      anyFor: (vendorId: string) => rows.some(r => r.vendor_id === vendorId),
      reload: q.reload,
    };
  }, [q.data, q.loading, q.error, q.reload]);
}

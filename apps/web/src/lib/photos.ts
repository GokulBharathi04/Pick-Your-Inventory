import { run, sb } from './supabase';

// Shrinks a photo on the device before it is uploaded: the long side is at most
// maxSide pixels, saved as JPEG.
export async function shrinkImage(file: File, maxSide = 1600, quality = 0.7): Promise<Blob> {
  const bitmap = await createImageBitmap(file);
  const scale = Math.min(1, maxSide / Math.max(bitmap.width, bitmap.height));
  const canvas = document.createElement('canvas');
  canvas.width = Math.max(1, Math.round(bitmap.width * scale));
  canvas.height = Math.max(1, Math.round(bitmap.height * scale));
  const ctx = canvas.getContext('2d');
  if (!ctx) throw new Error('This browser can’t prepare the photo');
  ctx.drawImage(bitmap, 0, 0, canvas.width, canvas.height);
  bitmap.close();
  return new Promise<Blob>((resolve, reject) => {
    canvas.toBlob(b => (b ? resolve(b) : reject(new Error('The photo could not be prepared'))), 'image/jpeg', quality);
  });
}

// Uploads the delivery note photo to the documents bucket, then records its path
// on the receipt. Returns the path.
export async function uploadReceiptPhoto(orgId: string, outletId: string, receiptId: string, blob: Blob): Promise<string> {
  const path = `${orgId}/${outletId}/goods-receipts/${receiptId}-${Date.now()}.jpg`;
  const up = await sb.storage.from('documents').upload(path, blob, { contentType: 'image/jpeg' });
  if (up.error) throw new Error(up.error.message);
  await run(sb.rpc('attach_goods_receipt_photo', { p_receipt_id: receiptId, p_path: path }));
  return path;
}

// A link to a stored photo, valid for one hour.
export async function photoUrl(path: string): Promise<string> {
  const r = await sb.storage.from('documents').createSignedUrl(path, 3600);
  if (r.error || !r.data) throw new Error(r.error?.message ?? 'The photo could not be opened');
  return r.data.signedUrl;
}

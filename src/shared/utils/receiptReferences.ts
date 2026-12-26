// src/shared/utils/receiptReferences.ts
import type { ReceiptList } from '@/schemas/shapes/v3/receipt';

// Use the full identifier only to order ties. Two plain-text rows may
// have the same identifier, so keep the results keyed by the rows themselves.
function compareReceipts(a: ReceiptList, b: ReceiptList) {
  if (a.identifier !== b.identifier) return a.identifier < b.identifier ? -1 : 1;
  return (
    a.created.getTime() - b.created.getTime() ||
    (a.secret_shortid ?? '').localeCompare(b.secret_shortid ?? '') ||
    Number(a.is_destroyed) - Number(b.is_destroyed)
  );
}

/** Compute references on the complete receipt list before grouping or filtering. */
export function receiptReferences(receipts: ReceiptList[]) {
  const groups = new Map<string, ReceiptList[]>();
  for (const receipt of receipts) {
    const label = receipt.shortid.slice(0, 8);
    const group = groups.get(label) ?? [];
    group.push(receipt);
    groups.set(label, group);
  }

  const references = new Map<ReceiptList, string>();
  for (const [label, rows] of groups) {
    rows.sort(compareReceipts).forEach((row, i) => {
      const reference = rows.length > 1 && label ? `${label}-${i + 1}` : label;
      references.set(row, reference || String(i + 1));
    });
  }
  return references;
}

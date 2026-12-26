// src/shared/utils/receiptReferences.ts
import type { ReceiptList } from '@/schemas/shapes/v3/receipt';

/** Display the receipt's short ID across lists, regardless of sort order or grouping. */
export function receiptReferences(receipts: Pick<ReceiptList, 'identifier' | 'shortid'>[]) {
  const groups = new Map<string, string[]>();
  for (const { identifier, shortid } of receipts) {
    const label = shortid.slice(0, 8);
    const group = groups.get(label) ?? [];
    group.push(identifier);
    groups.set(label, group);
  }

  // Short IDs can coincide. Only use the full identifiers to order ties,
  // never to extend the visible label or choose a link destination.
  const references = new Map<string, string>();
  for (const [label, ids] of groups) {
    ids.sort().forEach((id, i) => {
      const reference = ids.length > 1 && label ? `${label}-${i + 1}` : label;
      references.set(id, reference || String(i + 1));
    });
  }
  return references;
}

// src/utils/receiptIdentifier.ts

/**
 * The identifier that opens a listed receipt, or undefined when the server
 * withheld it.
 *
 * The receipt list withholds identifiers from a viewer who is not the owner
 * (another member's receipt, or any receipt while impersonating) by sending
 * the short id in place of the identifier. A short id does not open the
 * receipt page, so callers must not build a link or an API call from it.
 */
export function usableReceiptIdentifier(receipt: {
  identifier?: string | null;
  shortid?: string | null;
}): string | undefined {
  if (!receipt.identifier || receipt.identifier === receipt.shortid) return undefined;
  return receipt.identifier;
}

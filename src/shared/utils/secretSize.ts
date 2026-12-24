// The create endpoints compare the UTF-8 byte length with the configured
// maximum. HTML maxlength counts UTF-16 code units and clips pasted text.
const encoder = new TextEncoder();

export function secretSize(content: string, limit = 10000) {
  const bytes = encoder.encode(content).byteLength;
  return { bytes, limit, overLimit: bytes > limit };
}

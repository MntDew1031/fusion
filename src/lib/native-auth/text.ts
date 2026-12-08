const forbiddenText = /[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}]/u;
export function nativeTextFits(value: string, maximumBytes: number) {
  return value.length > 0 && new TextEncoder().encode(value).byteLength <= maximumBytes && !forbiddenText.test(value);
}
/** UI labels are UTF-8 byte bounded, never split inside a Unicode scalar. */
export function nativeDisplayName(names: readonly (string | null)[], fallback: string) {
  const cleaned = names.filter(Boolean).join(" ").replace(/[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}]/gu, "").trim();
  const source = cleaned || fallback.replace(/[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}]/gu, "").trim();
  let result = ""; let bytes = 0;
  for (const scalar of source) {
    const length = new TextEncoder().encode(scalar).byteLength;
    if (bytes + length > 256) break;
    result += scalar; bytes += length;
  }
  return result;
}

// Mirror NativeChatPortableConversation.sanitize, including full quoted assignments and Basic auth here.
export function sanitizeNativeShareText(value: string) {
  const patterns: [RegExp, string][] = [
    [/-----BEGIN (?:RSA |EC |OPENSSH |ENCRYPTED |PGP )?PRIVATE KEY(?: BLOCK)?-----.*?-----END (?:RSA |EC |OPENSSH |ENCRYPTED |PGP )?PRIVATE KEY(?: BLOCK)?-----/gis, "[private key omitted]"],
    [/\[(?:File|Symbol|Terminal|Web|Artifact):\s*cite_[A-Za-z0-9_-]{16,48}\/(?:file|terminal|web|artifact)_[A-Za-z0-9_-]{8,48}\|[^\]\r\n]{1,280}\]/gi, "[private citation omitted]"],
    [/\bcite_[A-Za-z0-9_-]{16,48}\/(?:file|terminal|web|artifact)_[A-Za-z0-9_-]{8,48}\b/gi, "[private citation omitted]"],
    [/\bBearer\s+[A-Za-z0-9._~+/=-]{8,}/gi, "Bearer [redacted]"],
    [/\bBasic\s+[A-Za-z0-9+/]+={0,2}/gi, "Basic [redacted]"],
    [/\b([a-z][a-z0-9+.-]{1,20}:\/\/)[^\s/@:]+:[^\s/@]+@/gi, "$1[credentials-redacted]@"],
    [/\b(api[_-]?key|access[_-]?token|refresh[_-]?token|password|passwd|client[_-]?secret|authorization|account(?:[_-]?(?:id|email))?|user[_-]?email)\b["']?\s*[:=]\s*(?:"(?:\\[\s\S]|[^"\\])*"|'(?:\\[\s\S]|[^'\\])*'|[^\s,;"']+)/gi, "$1=[redacted]"],
    [/\b(?:sk-[A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9_]{16,}|xox[baprs]-[A-Za-z0-9-]{16,}|AKIA[A-Z0-9]{16})\b/g, "[credential omitted]"],
    [/\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b/gi, "[email omitted]"],
  ];
  return patterns.reduce((text, [pattern, replacement]) => text.replace(pattern, replacement), value);
}

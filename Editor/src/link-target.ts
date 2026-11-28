/*
 * Whether a link target is allowed to open — mirroring `PaneKit/LinkTarget.swift` (138, 211).
 *
 * `LinkTarget.resolve` in Swift stays the authoritative security boundary before `NSWorkspace.open`.
 * Keeping the same normalize-then-allow rule here lets live preview withhold `.pane-link` styling
 * and lets `⌘`-click fall through to the caret on schemes Pane will never open (`xmpp:`, `ftp:`,
 * `file:`, `x-apple-reminderkit:`), instead of painting a dead link and swallowing the click.
 */

const ALLOWED_SCHEMES = new Set(["http", "https", "mailto"]);

/** RFC 3986 scheme prefix before the first `:`, or null when the string carries none. */
function schemeOf(text: string): string | null {
  const colon = text.indexOf(":");
  if (colon <= 0) return null;
  const candidate = text.slice(0, colon);
  if (!/^[A-Za-z][A-Za-z0-9+.-]*$/.test(candidate)) return null;
  return candidate.toLowerCase();
}

/** `a@b.com` — one `@`, non-empty local part, domain with a dot not at either edge. */
function isBareEmail(text: string): boolean {
  const parts = text.split("@");
  if (parts.length !== 2 || !parts[0]) return false;
  const domain = parts[1]!;
  return domain.includes(".") && !domain.startsWith(".") && !domain.endsWith(".");
}

/** True when `raw` normalises to one of `http`, `https` or `mailto` (138, 211). */
export function isAllowedLinkTarget(raw: string): boolean {
  const text = raw.trim();
  if (!text || /[ \n\t]/.test(text)) return false;
  const scheme = schemeOf(text);
  if (scheme !== null) return ALLOWED_SCHEMES.has(scheme);
  return text.toLowerCase().startsWith("www.") || isBareEmail(text);
}

import { randomBytes, timingSafeEqual, createHash } from "node:crypto";

export const COOKIE = "proof_session";

export function newToken() {
  return randomBytes(12).toString("base64url");
}

// compare without leaking where they differ
export function sameToken(a, b) {
  const x = createHash("sha256").update(String(a)).digest();
  const y = createHash("sha256").update(String(b)).digest();
  return timingSafeEqual(x, y);
}

export function cookiesOf(header) {
  const out = {};
  for (const piece of (header || "").split(";")) {
    const at = piece.indexOf("=");
    if (at < 0) continue;
    out[piece.slice(0, at).trim()] = piece.slice(at + 1).trim();
  }
  return out;
}

/** The Set-Cookie value that keeps the visitor in after the first click. */
export function sessionCookie(token, opts) {
  // Secure: we are "production" now that the studio proxy exists
  return `${COOKIE}=${token}; Path=/; HttpOnly; SameSite=Lax; Secure`;
}

export function authorized(req, url, token) {
  const key = url.searchParams.get("key");
  if (key !== null) return sameToken(key, token);
  const c = cookiesOf(req.headers.cookie)[COOKIE];
  if (c && sameToken(c, token)) return true;
  const a = req.headers.authorization || "";
  return a.startsWith("Bearer ") && sameToken(a.slice(7), token);
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0

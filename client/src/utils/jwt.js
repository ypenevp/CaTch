import { decodeBase64Utf8 } from "@/utils/base64Utf8";

// Reads the payload without verifying the signature: only for UI decisions, never for security.
function jwtPayload(token) {
  try {
    const part = token.split(".")[1];
    const base64 = part.replace(/-/g, "+").replace(/_/g, "/");
    return JSON.parse(decodeBase64Utf8(base64.padEnd(Math.ceil(base64.length / 4) * 4, "=")));
  } catch {
    return null;
  }
}

export function roleFromToken(token) {
  return token ? jwtPayload(token)?.role ?? null : null;
}

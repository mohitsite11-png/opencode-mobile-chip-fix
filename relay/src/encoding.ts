export const encoder = new TextEncoder()
export const decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: false })

export function base64url(bytes: Uint8Array): string {
  let binary = ""
  for (const byte of bytes) binary += String.fromCharCode(byte)
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "")
}

/** Returns undefined for anything that is not strict unpadded base64url. */
export function fromBase64url(value: string): Uint8Array | undefined {
  if (!/^[A-Za-z0-9_-]*$/.test(value) || value.length % 4 === 1) return undefined
  return fromBase64(value.replace(/-/g, "+").replace(/_/g, "/"))
}

export function fromBase64(value: string): Uint8Array | undefined {
  try {
    return Uint8Array.from(atob(value), (c) => c.charCodeAt(0))
  } catch {
    return undefined
  }
}

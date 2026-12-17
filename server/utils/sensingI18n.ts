import { readFileSync, statSync } from "node:fs"
import { join } from "node:path"
import process from "node:process"

const BASE = process.env.DIGEST_DIR || "/usr/app/digest-data"
const cache = new Map<string, { mtimeMs: number, items: Record<string, any> }>()

export function readSensingI18n(kind: string): Record<string, any> {
  const file = join(BASE, "sensing-i18n", `${kind}.json`)
  try {
    const stat = statSync(file)
    const hit = cache.get(file)
    if (hit && hit.mtimeMs === stat.mtimeMs)
      return hit.items
    const parsed = JSON.parse(readFileSync(file, "utf8"))
    const items = parsed?.items ?? {}
    cache.set(file, { mtimeMs: stat.mtimeMs, items })
    return items
  } catch {
    return {}
  }
}

export function applySensingI18n<T = any>(item: T, tr: any): T {
  if (!item || !tr)
    return item
  const out: any = { ...(item as any) }
  for (const [k, v] of Object.entries(tr)) {
    if (k === "_hash")
      continue
    if (typeof v === "string" && v)
      out[k] = v
  }
  return out as T
}

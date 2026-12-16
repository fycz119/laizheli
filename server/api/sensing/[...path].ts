import process from "node:process"

// Server-side proxy to the Sensing public read-only API.
// The browser talks same-origin to /api/sensing/*, the Nitro server calls
// the Sensing backend (default: https://api.sensing.laizheli.cloud).
const SENSING_API_BASE = process.env.SENSING_API_BASE || "https://api.sensing.laizheli.cloud"
const ALLOWED_PATH = /^(?:overview|briefings|events|trends|startups|opportunities|research)(?:\/[0-9a-fA-F-]{36})?$/

export default defineEventHandler(async (event) => {
  const path = String(getRouterParam(event, "path") || "")
  if (!ALLOWED_PATH.test(path))
    throw createError({ statusCode: 404, message: "not found" })

  const query = getQuery(event)
  try {
    const data = await $fetch(`${SENSING_API_BASE}/api/public/${path}`, {
      query,
      timeout: 20000,
      headers: { accept: "application/json" },
    })
    setHeader(event, "cache-control", "public, max-age=60, stale-while-revalidate=300")
    return data
  } catch (err: any) {
    throw createError({
      statusCode: err?.statusCode || 502,
      message: err?.data?.detail || err?.message || "sensing upstream error",
    })
  }
})

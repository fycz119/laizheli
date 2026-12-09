// GET /api/summary?url=... -> ready | pending | failed | none（懒汉式：只查询，不触发）
export default defineEventHandler((event) => {
  const url = String(getQuery(event).url ?? "")
  if (!isValidNewsURL(url)) throw createError({ statusCode: 400, message: "invalid url" })

  const s = readSummary(url)
  if (s?.status === "ready") return { status: "ready", summary: s }
  if (s?.status === "failed") return { status: "failed", error: s.error, created: s.created }
  if (hasPendingSummary(url)) return { status: "pending" }
  return { status: "none" }
})
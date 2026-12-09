// GET /api/summary?url=... -> ready | pending | failed | none（懒汉式：只查询，不触发）
export default defineEventHandler((event) => {
  const url = String(getQuery(event).url ?? "")
  if (!isValidNewsURL(url)) throw createError({ statusCode: 400, message: "invalid url" })

  const s = readSummary(url)
  if (isCurrentSummary(s)) return { status: "ready", summary: s }
  if (hasPendingSummary(url)) return { status: "pending" }
  if (s?.status === "failed") return { status: "failed", error: s.error, created: s.created }
  // 没有记录，或记录是旧结构版本（缺新字段）：交给前端决定是否触发生成
  return { status: "none" }
})
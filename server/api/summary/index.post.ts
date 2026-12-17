// POST /api/summary {url,title,source} -> 已有最新缓存直接返回；否则投递任务给宿主机 worker（懒汉式触发入口）
export default defineEventHandler(async (event) => {
  const body = await readBody(event).catch(() => ({}))
  const url = String(body?.url ?? "")
  const valid = await validateSummaryURL(url)
  if (!valid.ok) {
    logger.warn(`summary url rejected: reason=${valid.reason} host=${valid.host || "-"} hash=${summaryUrlLogId(url)}`)
    throw createError({ statusCode: 400, message: "invalid url" })
  }

  if (hasPendingSummary(url)) return { status: "pending" }

  const s = readSummary(url)
  if (isCurrentSummary(s)) return { status: "ready", summary: s }
  // 失败冷却 2 分钟，避免反复重试烧模型额度
  if (s?.status === "failed" && Date.now() - (s.created ?? 0) < 120000) {
    return { status: "failed", error: s.error, created: s.created }
  }

  const ip = getRequestIP(event, { xForwardedFor: true }) ?? "unknown"
  if (summaryRateLimited(ip)) throw createError({ statusCode: 429, message: "too many requests" })

  // 旧结构版本的缓存不会被删除：worker 生成完成后原位覆盖
  enqueueSummary(url, String(body?.title ?? ""), String(body?.source ?? ""))
  return { status: "pending" }
})

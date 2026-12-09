import { createHash } from "node:crypto"
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import process from "node:process"

// 总结存储：宿主机 /opt/newsnow-data 挂载目录下的按 URL 哈希键控 JSON 文件
// 写入方为宿主机 systemd worker（trafilatura + kilo），本服务只读结果、投递任务
const SUMMARY_BASE = process.env.DIGEST_DIR || "/usr/app/digest-data"
// 必须与 summary_worker.py 的 SCHEMA_VERSION 保持一致：
// 旧版本缓存缺少新字段（如重难点讲解），判定过期后由前端重新触发懒生成
const SUMMARY_VERSION = 2

export function summaryKey(url: string) {
  return createHash("sha1").update(url).digest("hex").slice(0, 20)
}

// 已生成且结构是最新版本
export function isCurrentSummary(s: any) {
  return s?.status === "ready" && Number(s?.version ?? 1) >= SUMMARY_VERSION
}

export function isValidNewsURL(url: string) {
  if (!url || url.length > 2048) return false
  try {
    const u = new URL(url)
    return u.protocol === "http:" || u.protocol === "https:"
  } catch {
    return false
  }
}

export function readSummary(url: string): any | undefined {
  try {
    return JSON.parse(readFileSync(join(SUMMARY_BASE, "summaries", `${summaryKey(url)}.json`), "utf-8"))
  } catch {
    return undefined
  }
}

export function hasPendingSummary(url: string) {
  return existsSync(join(SUMMARY_BASE, "jobs", `${summaryKey(url)}.json`))
}

export function enqueueSummary(url: string, title: string, source: string) {
  const key = summaryKey(url)
  const dir = join(SUMMARY_BASE, "jobs")
  mkdirSync(dir, { recursive: true })
  writeFileSync(join(dir, `${key}.json`), JSON.stringify({
    key,
    url,
    title: title.slice(0, 300),
    source: source.slice(0, 100),
    created: Date.now(),
  }))
}

// 简单内存限流：每 IP 10 分钟内最多触发 10 次新生成，防止刷免费模型额度
const rateMap = new Map<string, number[]>()
export function summaryRateLimited(ip: string) {
  const now = Date.now()
  const arr = (rateMap.get(ip) ?? []).filter(t => now - t < 10 * 60 * 1000)
  if (arr.length >= 10) {
    rateMap.set(ip, arr)
    return true
  }
  arr.push(now)
  rateMap.set(ip, arr)
  return false
}
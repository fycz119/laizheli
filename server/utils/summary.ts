import { createHash } from "node:crypto"
import { lookup as dnsLookup } from "node:dns/promises"
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs"
import { BlockList, isIP } from "node:net"
import { join } from "node:path"
import process from "node:process"
import { originSources } from "@shared/pre-sources"
import { sources } from "@shared/sources"

// 总结存储：宿主机 /opt/newsnow-data 挂载目录下的按 URL 哈希键控 JSON 文件
// 写入方为宿主机 systemd worker（trafilatura + kilo），本服务只读结果、投递任务
const SUMMARY_BASE = process.env.DIGEST_DIR || "/usr/app/digest-data"
// 必须与 summary_worker.py 的 SCHEMA_VERSION 保持一致：
// 旧版本缓存缺少新字段（如重难点讲解），判定过期后由前端重新触发懒生成
const SUMMARY_VERSION = 3

export function summaryKey(url: string) {
  return createHash("sha1").update(url).digest("hex").slice(0, 20)
}

// 已生成且结构是最新版本
export function isCurrentSummary(s: any) {
  return s?.status === "ready" && Number(s?.version ?? 1) >= SUMMARY_VERSION
}

function positiveInt(value: string | undefined, fallback: number) {
  const n = Number(value)
  return Number.isInteger(n) && n > 0 ? n : fallback
}

const MAX_URL_LENGTH = positiveInt(process.env.SUMMARY_MAX_URL_LENGTH, 2048)
const DEFAULT_PORTS = new Set([80, 443])
const SECOND_LEVEL_SUFFIXES = new Set([
  "ac.cn",
  "ac.uk",
  "co.in",
  "co.jp",
  "co.kr",
  "co.nz",
  "co.uk",
  "com.au",
  "com.br",
  "com.cn",
  "com.hk",
  "com.sg",
  "com.tw",
  "edu.cn",
  "gov.cn",
  "ne.jp",
  "net.au",
  "net.cn",
  "net.nz",
  "org.au",
  "org.cn",
  "org.uk",
])

// 统一拦截内网/保留地址：私有、环回、链路本地、唯一本地、多播、文档/基准/保留网段等
const blockedIpv4 = new BlockList()
;[
  "0.0.0.0/8",
  "10.0.0.0/8",
  "100.64.0.0/10",
  "127.0.0.0/8",
  "169.254.0.0/16",
  "172.16.0.0/12",
  "192.0.0.0/24",
  "192.0.2.0/24",
  "192.88.99.0/24",
  "192.168.0.0/16",
  "198.18.0.0/15",
  "198.51.100.0/24",
  "203.0.113.0/24",
  "224.0.0.0/4",
  "240.0.0.0/4",
].forEach((cidr) => {
  const [base, bits] = cidr.split("/")
  blockedIpv4.addSubnet(base, Number(bits), "ipv4")
})

const blockedIpv6 = new BlockList()
;[
  "::/128",
  "::1/128",
  "::/96",
  "::ffff:0:0/96",
  "64:ff9b:1::/48",
  "100::/64",
  "2001::/32",
  "2001:2::/48",
  "2001:10::/28",
  "2001:20::/28",
  "2001:db8::/32",
  "2002::/16",
  "fc00::/7",
  "fe80::/10",
  "fec0::/10",
  "ff00::/8",
].forEach((cidr) => {
  const [base, bits] = cidr.split("/")
  blockedIpv6.addSubnet(base, Number(bits), "ipv6")
})

const NAT64_PREFIX = [0x00, 0x64, 0xFF, 0x9B]

function parseIPv4(host: string) {
  if (isIP(host) !== 4) return undefined
  return host.split(".").map(Number)
}

function parseIPv6(host: string) {
  let addr = host.toLowerCase()
  if (addr.startsWith("[") && addr.endsWith("]")) addr = addr.slice(1, -1)
  if (addr.includes("%")) return undefined

  if (addr.includes(".")) {
    const lastColon = addr.lastIndexOf(":")
    if (lastColon === -1) return undefined
    const v4 = parseIPv4(addr.slice(lastColon + 1))
    if (!v4) return undefined
    addr = `${addr.slice(0, lastColon + 1)}${((v4[0] << 8) | v4[1]).toString(16)}:${((v4[2] << 8) | v4[3]).toString(16)}`
  }

  const halves = addr.split("::")
  if (halves.length > 2) return undefined
  const head = halves[0] ? halves[0].split(":") : []
  const tail = halves.length === 2 && halves[1] ? halves[1].split(":") : []
  const missing = 8 - head.length - tail.length
  if (halves.length === 2 ? missing < 0 : missing !== 0) return undefined
  const groups = [...head]
  for (let i = 0; i < (halves.length === 2 ? missing : 0); i++) groups.push("0")
  groups.push(...tail)
  if (groups.length !== 8) return undefined

  const bytes: number[] = []
  for (const group of groups) {
    if (!/^[0-9a-f]{1,4}$/.test(group)) return undefined
    const n = Number.parseInt(group, 16)
    bytes.push(n >> 8, n & 0xFF)
  }
  return bytes
}

export function isBlockedIp(host: string) {
  const family = isIP(host)
  if (family === 4) return blockedIpv4.check(host, "ipv4")
  if (family === 6) {
    if (blockedIpv6.check(host, "ipv6")) return true
    const bytes = parseIPv6(host)
    if (!bytes) return true
    // NAT64 64:ff9b::/96：检查内嵌的 IPv4，防止经 NAT64 访问内网/元数据
    if (NAT64_PREFIX.every((b, i) => bytes[i] === b) && bytes.slice(4, 12).every(b => b === 0)) {
      return isBlockedIp(`${bytes[12]}.${bytes[13]}.${bytes[14]}.${bytes[15]}`)
    }
    return false
  }
  return true
}

function normalizeHost(hostname: string) {
  let host = hostname.trim().toLowerCase()
  if (host.startsWith("[") && host.endsWith("]")) host = host.slice(1, -1)
  if (host.endsWith(".")) host = host.slice(0, -1)
  return host
}

function hasControlOrSpace(value: string) {
  for (let i = 0; i < value.length; i++) {
    const code = value.charCodeAt(i)
    if (code <= 0x20 || code === 0x7F) return true
  }
  return false
}

function addHostVariants(target: Set<string>, hostname: string) {
  const host = normalizeHost(hostname)
  if (!host || isIP(host)) return
  target.add(host)

  const labels = host.split(".")
  if (labels.length < 2) return
  if (labels[0] === "www" && labels.length > 2) target.add(labels.slice(1).join("."))

  const last2 = labels.slice(-2).join(".")
  if (SECOND_LEVEL_SUFFIXES.has(last2) && labels.length >= 3) target.add(labels.slice(-3).join("."))
  else target.add(last2)
}

function registryHosts() {
  const hosts = new Set<string>()
  for (const source of [...Object.values(sources), ...Object.values(originSources)]) {
    if (!source?.home) continue
    try {
      addHostVariants(hosts, new URL(source.home).hostname)
    } catch {
      // 忽略来源注册表里的异常 home
    }
  }
  return hosts
}

function envHosts() {
  const hosts = new Set<string>()
  for (const token of String(process.env.SUMMARY_ALLOWED_HOSTS || "").split(/[,\s]+/)) {
    if (!token) continue
    try {
      const value = token.includes("://") ? new URL(token).hostname : token.split("/")[0]
      addHostVariants(hosts, value)
    } catch {
      // 忽略格式错误的扩展域名
    }
  }
  return hosts
}

function allowedHosts(extra?: Iterable<string>) {
  const hosts = registryHosts()
  envHosts().forEach(host => hosts.add(host))
  if (extra) {
    for (const host of extra) addHostVariants(hosts, host)
  }
  return hosts
}

function hostAllowed(host: string, allowed: Set<string>) {
  if (allowed.has(host)) return true
  for (const base of allowed) {
    if (host.endsWith(`.${base}`)) return true
  }
  return false
}

function allowedPorts() {
  const ports = new Set<number>()
  for (const token of String(process.env.SUMMARY_ALLOWED_PORTS || "").split(/[,\s]+/)) {
    const port = Number(token)
    if (Number.isInteger(port) && port > 0 && port < 65536) ports.add(port)
  }
  return ports.size ? ports : DEFAULT_PORTS
}

function envFlag(name: string) {
  return ["1", "true", "yes", "on"].includes(String(process.env[name] || "").toLowerCase())
}

function blockedHostname(host: string) {
  return host === "localhost"
    || host.endsWith(".localhost")
    || host.endsWith(".local")
    || host.endsWith(".internal")
    || host.endsWith(".home.arpa")
    || !host.includes(".")
}

export interface SummaryUrlLookupAddress {
  address: string
  family: number
}

export type SummaryUrlLookup = (hostname: string) => Promise<SummaryUrlLookupAddress[]>

export interface SummaryUrlPolicyOptions {
  allowedHosts?: Iterable<string>
  allowAnyPublicUrl?: boolean
  lookup?: SummaryUrlLookup
  dnsTimeoutMs?: number
}

export interface SummaryUrlValidation {
  ok: boolean
  reason?: string
  host?: string
  url?: URL
  ip?: string
  addresses?: string[]
}

function rejected(reason: string, host?: string, url?: URL): SummaryUrlValidation {
  return { ok: false, reason, host, url }
}

function checkSummaryUrl(url: string, options: SummaryUrlPolicyOptions = {}): SummaryUrlValidation {
  if (typeof url !== "string" || !url) return rejected("empty")
  if (url.length > MAX_URL_LENGTH) return rejected("too_long")

  let parsed: URL
  try {
    parsed = new URL(url)
  } catch {
    return rejected("parse")
  }

  const host = normalizeHost(parsed.hostname)
  const authority = url.slice(url.indexOf("://") + 3).split(/[/?#]/, 1)[0]
  if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return rejected("scheme", host, parsed)
  if (parsed.username || parsed.password || authority.includes("@")) return rejected("userinfo", host, parsed)
  if (!host || host.length > 253 || hasControlOrSpace(host) || host.includes("%") || host.startsWith(".") || host.includes(".."))
    return rejected("invalid_host", host, parsed)

  const port = parsed.port ? Number(parsed.port) : (parsed.protocol === "https:" ? 443 : 80)
  if (!Number.isInteger(port) || !allowedPorts().has(port)) return rejected("port", host, parsed)

  const allowAny = options.allowAnyPublicUrl ?? envFlag("SUMMARY_ALLOW_ANY_PUBLIC_URL")
  const allowed = allowedHosts(options.allowedHosts)
  const family = isIP(host)

  if (family) {
    if (isBlockedIp(host)) return rejected("blocked_ip", host, parsed)
    if (!allowAny && !hostAllowed(host, allowed)) return rejected("host_not_allowed", host, parsed)
    return { ok: true, host, url: parsed, ip: host }
  }

  if (!allowAny && !hostAllowed(host, allowed)) return rejected("host_not_allowed", host, parsed)
  if (blockedHostname(host)) return rejected("blocked_host", host, parsed)
  return { ok: true, host, url: parsed }
}

const defaultLookup: SummaryUrlLookup = host => dnsLookup(host, { all: true, verbatim: true })

async function lookupWithTimeout(lookup: SummaryUrlLookup, host: string, timeoutMs: number) {
  let timer: ReturnType<typeof setTimeout> | undefined
  try {
    return await Promise.race([
      lookup(host),
      new Promise<never>((_, reject) => {
        timer = setTimeout(() => reject(new Error("dns timeout")), timeoutMs)
      }),
    ])
  } finally {
    if (timer) clearTimeout(timer)
  }
}

export async function validateSummaryURL(url: string, options: SummaryUrlPolicyOptions = {}): Promise<SummaryUrlValidation> {
  const checked = checkSummaryUrl(url, options)
  if (!checked.ok || checked.ip || !checked.host) return checked

  let addresses: SummaryUrlLookupAddress[]
  try {
    addresses = await lookupWithTimeout(options.lookup ?? defaultLookup, checked.host, options.dnsTimeoutMs ?? 3000)
  } catch {
    return rejected("dns_lookup_failed", checked.host, checked.url)
  }
  if (!addresses?.length) return rejected("dns_lookup_failed", checked.host, checked.url)

  for (const { address } of addresses) {
    if (isBlockedIp(address)) return rejected("blocked_ip", checked.host, checked.url)
  }

  return { ...checked, addresses: addresses.map(item => item.address) }
}

// 同步版本只做协议/长度/userinfo/端口/域名与 IP 字面量校验；API 使用上面的异步版本做 DNS 校验
export function isValidNewsURL(url: string, options: SummaryUrlPolicyOptions = {}) {
  return checkSummaryUrl(url, options).ok
}

export function summaryUrlLogId(url: string) {
  return createHash("sha1").update(String(url)).digest("hex").slice(0, 12)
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

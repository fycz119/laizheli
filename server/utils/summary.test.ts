import { afterEach, describe, expect, it, vi } from "vitest"
import { isBlockedIp, isValidNewsURL, validateSummaryURL } from "./summary"

const publicLookup = async () => [{ address: "93.184.216.34", family: 4 }]
const lookupTo = (...addresses: string[]) => async () => addresses.map(address => ({ address, family: address.includes(":") ? 6 : 4 }))

afterEach(() => {
  vi.unstubAllEnvs()
})

describe("summary URL policy", () => {
  it.each([
    "https://techcrunch.com/2025/01/01/ai-news/",
    "https://www.theverge.com/ai-artificial-intelligence/123",
    "https://www.qbitai.com/2025/01/123.html",
    "http://36kr.com/p/123",
    "https://www.reddit.com/r/LocalLLaMA/comments/abc/test/",
    "https://news.ycombinator.com/item?id=123",
    "https://www.technologyreview.com/2025/01/01/ai/",
    "https://huggingface.co/blog/test",
  ])("allows known source URL %s", async (url) => {
    const r = await validateSummaryURL(url, { lookup: publicLookup })
    expect(r).toMatchObject({ ok: true })
  })

  it("rejects unknown domains by default", async () => {
    const lookup = vi.fn(publicLookup)
    const r = await validateSummaryURL("https://example.com/a", { lookup })
    expect(r).toMatchObject({ ok: false, reason: "host_not_allowed" })
    expect(lookup).not.toHaveBeenCalled()
  })

  it("allows configured extra hosts", async () => {
    vi.stubEnv("SUMMARY_ALLOWED_HOSTS", "example.com,news.example.org")
    const r = await validateSummaryURL("https://sub.example.com/a", { lookup: publicLookup })
    expect(r).toMatchObject({ ok: true })
    const r2 = await validateSummaryURL("https://news.example.org/a", { lookup: publicLookup })
    expect(r2).toMatchObject({ ok: true })
  })

  it.each([
    "file:///etc/passwd",
    "gopher://techcrunch.com/_test",
    "ftp://techcrunch.com/file",
    "javascript:alert(1)",
  ])("rejects non-http(s) scheme %s", async (url) => {
    const r = await validateSummaryURL(url, { lookup: publicLookup })
    expect(r).toMatchObject({ ok: false, reason: "scheme" })
  })

  it.each([
    "https://user:pass@techcrunch.com/a",
    "https://user@techcrunch.com/a",
    "https://techcrunch.com@evil.com/a",
  ])("rejects userinfo %s", async (url) => {
    const r = await validateSummaryURL(url, { lookup: publicLookup })
    expect(r).toMatchObject({ ok: false, reason: "userinfo" })
  })

  it("rejects overlong URLs", async () => {
    const r = await validateSummaryURL(`https://techcrunch.com/${"a".repeat(2100)}`, { lookup: publicLookup })
    expect(r).toMatchObject({ ok: false, reason: "too_long" })
  })

  it("rejects non-standard ports", async () => {
    const r = await validateSummaryURL("https://techcrunch.com:8443/a", { lookup: publicLookup })
    expect(r).toMatchObject({ ok: false, reason: "port" })
    const ok = await validateSummaryURL("https://techcrunch.com:443/a", { lookup: publicLookup })
    expect(ok).toMatchObject({ ok: true })
  })

  it.each([
    "http://127.0.0.1/",
    "http://10.0.0.1/",
    "http://172.16.0.1/",
    "http://172.31.255.255/",
    "http://192.168.1.1/",
    "http://169.254.169.254/latest/meta-data/",
    "http://0.0.0.0/",
    "http://100.64.0.1/",
    "http://224.0.0.1/",
    "http://[::1]/",
    "http://[fc00::1]/",
    "http://[fe80::1]/",
    "http://[::ffff:127.0.0.1]/",
  ])("rejects blocked IP literal %s even when allow-any is on", async (url) => {
    const r = await validateSummaryURL(url, { allowAnyPublicUrl: true, lookup: publicLookup })
    expect(r).toMatchObject({ ok: false, reason: "blocked_ip" })
  })

  it("allows public IP literal only when allow-any is explicitly on", async () => {
    const denied = await validateSummaryURL("http://8.8.8.8/")
    expect(denied).toMatchObject({ ok: false, reason: "host_not_allowed" })
    const allowed = await validateSummaryURL("http://8.8.8.8/", { allowAnyPublicUrl: true })
    expect(allowed).toMatchObject({ ok: true })
  })

  it("blocks IPv4-mapped and NAT64 private addresses", () => {
    expect(isBlockedIp("::ffff:127.0.0.1")).toBe(true)
    expect(isBlockedIp("64:ff9b::7f00:1")).toBe(true)
    expect(isBlockedIp("64:ff9b::a9fe:a9fe")).toBe(true)
    expect(isBlockedIp("64:ff9b::808:808")).toBe(false)
  })

  it("resolves allowed hostname and rejects if any address is private", async () => {
    const r = await validateSummaryURL("https://techcrunch.com/a", {
      lookup: lookupTo("93.184.216.34", "127.0.0.1"),
    })
    expect(r).toMatchObject({ ok: false, reason: "blocked_ip" })
  })

  it("rejects hostname resolving to private IP even with allow-any", async () => {
    const r = await validateSummaryURL("https://news.example.com/a", {
      allowAnyPublicUrl: true,
      lookup: lookupTo("10.1.2.3"),
    })
    expect(r).toMatchObject({ ok: false, reason: "blocked_ip" })
  })

  it("rejects hostname resolving to IPv6 loopback/ULA/link-local", async () => {
    for (const addr of ["::1", "fc00::1", "fe80::1"]) {
      const r = await validateSummaryURL("https://news.example.com/a", {
        allowAnyPublicUrl: true,
        lookup: lookupTo(addr),
      })
      expect(r).toMatchObject({ ok: false, reason: "blocked_ip" })
    }
  })

  it("rejects localhost/internal hostnames", async () => {
    for (const url of ["http://localhost/", "http://foo.localhost/", "http://service.internal/", "http://redis/"]) {
      const r = await validateSummaryURL(url, { allowAnyPublicUrl: true, lookup: publicLookup })
      expect(r.ok).toBe(false)
    }
  })

  it("rejects DNS failures and empty answers", async () => {
    const failed = await validateSummaryURL("https://news.example.com/a", {
      allowAnyPublicUrl: true,
      lookup: async () => {
        throw new Error("dns error")
      },
    })
    expect(failed).toMatchObject({ ok: false, reason: "dns_lookup_failed" })
    const empty = await validateSummaryURL("https://news.example.com/a", {
      allowAnyPublicUrl: true,
      lookup: async () => [],
    })
    expect(empty).toMatchObject({ ok: false, reason: "dns_lookup_failed" })
  })

  it("sync isValidNewsURL checks protocol/allowlist/literal IP", () => {
    expect(isValidNewsURL("https://techcrunch.com/a")).toBe(true)
    expect(isValidNewsURL("file:///etc/passwd")).toBe(false)
    expect(isValidNewsURL("http://127.0.0.1/")).toBe(false)
    expect(isValidNewsURL("https://example.com/a")).toBe(false)
    expect(isValidNewsURL("https://user@techcrunch.com/a")).toBe(false)
  })
})

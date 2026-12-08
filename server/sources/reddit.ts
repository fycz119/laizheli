import * as cheerio from "cheerio"
import type { NewsItem } from "@shared/types"

// Reddit 官方接口对机房 IP 封锁严格，这里通过公共 Redlib 镜像抓取，
// 多个镜像按顺序回退，任一成功即返回。
const mirrors = [
  "https://redlib.tiekoetter.com",
  "https://redlib.catsarch.com",
  "https://redlib.nadeko.net",
]

async function fetchSub(sub: string): Promise<NewsItem[]> {
  let lastError: unknown
  for (const base of mirrors) {
    try {
      const html: any = await myFetch(`${base}/r/${sub}/hot`, {
        timeout: 12000,
        retry: 0,
        headers: { "User-Agent": "newsnow-ai-rss/1.0" },
      })
      const $ = cheerio.load(html)
      const news: NewsItem[] = []
      $("div.post").each((_, el) => {
        const $el = $(el)
        const a = $el.find("h2.post_title a").filter((_, x) => ($(x).attr("href") || "").includes("/comments/")).first()
        const href = a.attr("href")
        const title = a.text().trim()
        if (!href || !title) return
        const score = $el.find(".post_score").attr("title") || ""
        const comments = ($el.find(".post_comments").attr("title") || "").replace(" comments", "")
        const created = $el.find(".created").attr("title")
        const ts = created ? Date.parse(created) : NaN
        news.push({
          id: $el.attr("id") || href,
          title,
          url: `https://www.reddit.com${href}`,
          pubDate: Number.isNaN(ts) ? undefined : ts,
          extra: {
            info: `▲ ${score}${comments ? ` · 💬 ${comments}` : ""}`,
            hover: `${$el.find(".post_author").text().trim()} · ${created ?? ""}`,
          },
        })
      })
      if (news.length) return news.slice(0, 25)
      lastError = new Error(`no posts parsed from ${base}`)
    } catch (e) {
      lastError = e
    }
  }
  throw lastError ?? new Error("all reddit mirrors unavailable")
}

export default defineSource({
  "reddit": () => fetchSub("LocalLLaMA"),
  "reddit-localllama": () => fetchSub("LocalLLaMA"),
  "reddit-machinelearning": () => fetchSub("MachineLearning"),
  "reddit-artificial": () => fetchSub("artificial"),
  "reddit-openai": () => fetchSub("OpenAI"),
  "reddit-singularity": () => fetchSub("singularity"),
  "reddit-stablediffusion": () => fetchSub("StableDiffusion"),
})
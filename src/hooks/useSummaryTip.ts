import type { NewsItem } from "@shared/types"

export interface TipPos { x: number, y: number, above: boolean }

// 会话级缓存：url -> 总结（null 表示查过但没有），避免重复请求
const summaryCache = new Map<string, any>()
const fetching = new Set<string>()

export function useSummaryTip(item: NewsItem) {
  const ref = useRef<HTMLAnchorElement | null>(null)
  const [pos, setPos] = useState<TipPos | null>(null)
  const [ai, setAi] = useState<any>(() => summaryCache.get(item.url) ?? null)

  const show = useCallback(() => {
    const el = ref.current
    if (!el) return
    const r = el.getBoundingClientRect()
    const above = r.bottom + 200 > window.innerHeight
    setPos({
      x: Math.max(8, Math.min(r.left, window.innerWidth - 376)),
      y: above ? r.top - 6 : r.bottom + 6,
      above,
    })
    // 懒查询：只在悬停/聚焦时查一次该条是否已有 AI 总结
    if (!summaryCache.has(item.url) && !fetching.has(item.url)) {
      fetching.add(item.url)
      myFetch("/summary", { params: { url: item.url } })
        .then((res: any) => {
          const s = res?.status === "ready" ? res.summary : null
          summaryCache.set(item.url, s)
          setAi(s)
        })
        .catch(() => {})
        .finally(() => {
          fetching.delete(item.url)
        })
    }
  }, [item.url])

  const hide = useCallback(() => setPos(null), [])

  return { ref, pos, ai, show, hide }
}
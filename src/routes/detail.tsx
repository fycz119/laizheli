import { createFileRoute, Link } from "@tanstack/react-router"
import { useTitle } from "react-use"

interface DeepDiveItem {
  point: string
  detail: string
}

interface SummaryData {
  status?: string
  tldr?: string
  points?: string[]
  impact?: string
  deepdive?: DeepDiveItem[]
  based_on?: string
  article?: string
  created?: number
  model?: string
  error?: string
}

export const Route = createFileRoute("/detail")({
  validateSearch: (search: Record<string, unknown>) => ({
    url: String(search.url ?? ""),
    title: String(search.title ?? ""),
    source: String(search.source ?? ""),
  }),
  component: DetailComponent,
})

function DetailComponent() {
  const { url, title, source } = Route.useSearch()
  useTitle(`AI雷达 | ${title || "资讯详情"}`)
  const [state, setState] = useState<"loading" | "pending" | "ready" | "failed">("loading")
  const [data, setData] = useState<SummaryData | null>(null)
  const [errMsg, setErrMsg] = useState("")
  const [retry, setRetry] = useState(0)

  useEffect(() => {
    if (!url) return
    let stop = false
    let timer: any
    let posted = false
    let polls = 0
    setState("loading")
    setData(null)
    setErrMsg("")

    async function tick() {
      if (stop) return
      try {
        let r: any = await myFetch("/summary", { params: { url } })
        if (stop) return
        // 懒汉式：没有任何数据时，进入详情页才触发生成
        if (r.status === "none" && !posted) {
          posted = true
          r = await myFetch("/summary", { method: "POST", body: { url, title, source } })
          if (stop) return
        }
        if (r.status === "ready") {
          setData(r.summary)
          setState("ready")
          return
        }
        if (r.status === "failed") {
          setData(r)
          setState("failed")
          return
        }
        if (++polls > 60) {
          setErrMsg("生成超时，请重试")
          setState("failed")
          return
        }
        setState("pending")
        timer = setTimeout(tick, 3000)
      } catch (e: any) {
        if (stop) return
        setErrMsg(e?.data?.message || e?.message || "网络错误")
        setState("failed")
      }
    }
    tick()
    return () => {
      stop = true
      clearTimeout(timer)
    }
  }, [url, retry])

  const sourceName = source ? (sources as any)[source]?.name ?? source : ""

  return (
    <div className="max-w-3xl mx-auto px-4 pb-10 flex flex-col gap-4">
      <div className="flex items-center justify-between">
        <Link
          to="/"
          className="flex items-center gap-1 text-sm op-70 hover:op-100 cursor-pointer transition-opacity"
        >
          <span className="i-ph:arrow-left" />
          返回
        </Link>
        <a
          href={url}
          target="_blank"
          rel="noopener noreferrer"
          className={$(
            "flex items-center gap-1 px-3 py-1.5 rounded-xl text-sm cursor-pointer",
            "bg-primary/10 color-primary hover:bg-primary/20 transition-colors",
          )}
        >
          阅读原文
          <span className="i-ph:arrow-square-out" />
        </a>
      </div>

      <div>
        {sourceName && (
          <span className="text-xs px-2 py-0.5 rounded-md bg-neutral-400/10 op-80">{sourceName}</span>
        )}
        <h1 className="text-2xl font-bold mt-2 break-words">{title || "资讯详情"}</h1>
      </div>

      <div className="rounded-2xl bg-primary/5 border border-primary/15 p-5">
        <div className="flex items-center gap-2 mb-3">
          <span className="i-ph:sparkle-duotone color-primary text-lg" />
          <span className="font-bold">AI 总结</span>
          {data?.model && state === "ready" && (
            <span className="text-xs op-50">由 {data.model} 生成</span>
          )}
        </div>

        {(state === "loading" || state === "pending") && (
          <div className="flex items-center gap-2 op-70 text-sm py-4">
            <span className="i-ph:circle-dashed-duotone animate-spin text-lg" />
            {state === "loading" ? "查询中…" : "AI 正在阅读原文并生成总结，约需 30～90 秒…"}
          </div>
        )}

        {state === "ready" && data && (
          <div>
            {data.based_on === "title" && (
              <p className="text-xs text-amber-600 dark:text-amber-400 mb-2">
                ⚠ 原文抓取失败，本总结仅基于标题生成，仅供参考
              </p>
            )}
            <p className="font-bold text-lg">{data.tldr}</p>
            {!!data.points?.length && (
              <ul className="list-disc pl-5 mt-3 flex flex-col gap-1 text-sm op-90">
                {data.points.map((p, i) => <li key={i}>{p}</li>)}
              </ul>
            )}
            {data.impact && (
              <p className="mt-3 text-sm op-80">
                <span className="font-bold">为什么重要：</span>
                {data.impact}
              </p>
            )}

            {!!data.deepdive?.length && (
              <div className="mt-5">
                <p className="flex items-center gap-1.5 font-bold text-sm mb-2">
                  <span className="i-ph:books-duotone color-primary" />
                  重难点讲解
                </p>
                <div className="flex flex-col gap-2">
                  {data.deepdive.map((d, i) => (
                    <div key={i} className="rounded-xl border border-neutral-400/20 bg-base/60 p-3">
                      <p className="text-sm font-bold">
                        <span className="op-40 mr-1">{i + 1}.</span>
                        {d.point}
                      </p>
                      <p className="text-sm op-75 mt-1 leading-relaxed">{d.detail}</p>
                    </div>
                  ))}
                </div>
              </div>
            )}
          </div>
        )}

        {state === "failed" && (
          <div className="flex flex-col gap-2 items-start">
            <p className="text-sm text-red-500">{data?.error || errMsg || "生成失败"}</p>
            <button
              type="button"
              className="px-3 py-1 rounded-lg text-sm bg-primary/10 color-primary hover:bg-primary/20 cursor-pointer transition-colors"
              onClick={() => setRetry(x => x + 1)}
            >
              重试
            </button>
          </div>
        )}
      </div>

      {state === "ready" && !!data?.article && (
        <details className="rounded-2xl border border-neutral-400/20 p-5">
          <summary className="cursor-pointer font-bold text-sm op-80">原文摘录（自动提取，节选）</summary>
          <div className="whitespace-pre-wrap text-sm op-75 mt-3 max-h-96 overflow-y-auto">
            {data.article}
          </div>
        </details>
      )}

      {state === "ready" && !!data?.created && (
        <p className="text-xs op-50">
          总结生成于
          {" "}
          {new Date(data.created).toLocaleString("zh-CN")}
        </p>
      )}
    </div>
  )
}
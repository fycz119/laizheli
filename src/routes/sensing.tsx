import { createFileRoute } from "@tanstack/react-router"
import { useTitle } from "react-use"

export const Route = createFileRoute("/sensing")({
  component: SensingComponent,
})

type TabID = "briefings" | "events" | "trends" | "startups" | "opportunities" | "research"

const TABS: { id: TabID, name: string, icon: string }[] = [
  { id: "briefings", name: "每日简报", icon: "i-ph:newspaper-clipping-duotone" },
  { id: "events", name: "事件流", icon: "i-ph:lightning-duotone" },
  { id: "trends", name: "趋势", icon: "i-ph:chart-line-up-duotone" },
  { id: "startups", name: "创业信号", icon: "i-ph:rocket-launch-duotone" },
  { id: "opportunities", name: "机会", icon: "i-ph:lightbulb-duotone" },
  { id: "research", name: "深度研究", icon: "i-ph:books-duotone" },
]

const KIND_LABEL: Record<string, string> = {
  daily_global: "全球科技日报",
  daily_ai: "AI 研究日报",
  daily_startup: "创业情报日报",
  weekly_trends: "趋势周报",
  weekly_opportunities: "机会周报",
}

const EVENT_TYPE_LABEL: Record<string, string> = {
  research: "研究",
  development: "开发",
  open_source_release: "开源发布",
  funding: "融资",
  launch: "发布",
  acquisition: "收购",
}

const CLASS_LABEL: Record<string, string> = {
  emerging: "新兴",
  growing: "增长",
  established: "成熟",
  declining: "下降",
  spike: "爆发",
  stable: "稳定",
  insufficient_data: "数据不足",
}

const SIGNAL_LABEL: Record<string, string> = {
  funding: "融资",
  launch: "发布",
  acquisition: "收购",
}

const OPP_TYPE_LABEL: Record<string, string> = {
  technology_gap: "技术缺口",
  market_gap: "市场缺口",
  evidence_backed: "证据支持",
}

function zh(obj: any, key: string) {
  return obj?.[`${key}_zh`] || obj?.[key] || ""
}

function hasZh(obj: any) {
  return !!obj && Object.keys(obj).some(k => k.endsWith("_zh") && obj[k])
}

interface Overview {
  counts: Record<string, number>
  latest: Record<string, string | null>
}

function fmtDate(value?: string | null) {
  if (!value) return "—"
  const d = new Date(value)
  if (Number.isNaN(d.getTime())) return "—"
  return d.toLocaleString("zh-CN", { month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit" })
}

function fmtDay(value?: string | null) {
  if (!value) return "—"
  const d = new Date(value)
  if (Number.isNaN(d.getTime())) return "—"
  return d.toLocaleDateString("zh-CN")
}

function escapeHtml(value: string) {
  return value.replace(/[&<>"']/g, c => ({
    "&": "&amp;",
    "<": "&lt;",
    ">": "&gt;",
    "\"": "&quot;",
    "'": "&#39;",
  }[c] as string))
}

function inlineMarkdown(value: string) {
  return escapeHtml(value)
    .replace(/\*\*(.+?)\*\*/g, "<strong>$1</strong>")
    .replace(/`([^`]+)`/g, "<code>$1</code>")
    .replace(/\[([^\]]+)\]\((https?:\/\/[^\s)]+)\)/g, "<a href=\"$2\" target=\"_blank\" rel=\"noopener noreferrer\">$1</a>")
}

function markdownToHtml(markdown: string) {
  const html: string[] = []
  let list: string[] = []
  const flushList = () => {
    if (list.length) {
      html.push(`<ul>${list.join("")}</ul>`)
      list = []
    }
  }
  for (const raw of markdown.split(/\r?\n/)) {
    const line = raw.trimEnd()
    if (!line.trim()) {
      flushList()
      continue
    }
    const heading = /^(#{1,3})/.exec(line)
    if (heading && /[ \t]/.test(line.charAt(heading[1].length))) {
      flushList()
      const level = heading[1].length + 1
      html.push(`<h${level}>${inlineMarkdown(line.slice(heading[1].length).trimStart())}</h${level}>`)
      continue
    }
    const trimmed = line.trimStart()
    if (trimmed.startsWith("- ") || trimmed.startsWith("* ")) {
      list.push(`<li>${inlineMarkdown(trimmed.slice(2))}</li>`)
      continue
    }
    flushList()
    html.push(`<p>${inlineMarkdown(line)}</p>`)
  }
  flushList()
  return html.join("")
}

function textValue(value: any): string {
  if (value == null || value === "") return ""
  if (typeof value === "string") return value
  if (typeof value === "number" || typeof value === "boolean") return String(value)
  if (Array.isArray(value)) return value.map(textValue).filter(Boolean).join("；")
  if (typeof value === "object") {
    return Object.entries(value).map(([k, v]) => `${k}：${textValue(v)}`).join("；")
  }
  return String(value)
}

function Badge({ children }: { children: any }) {
  return <span className="text-xs px-2 py-0.5 rounded-md bg-primary/10 color-primary">{children}</span>
}

function SectionCard({ children, className = "" }: { children: any, className?: string }) {
  return <div className={`rounded-2xl border border-primary/15 bg-primary/5 p-4 ${className}`}>{children}</div>
}

function SensingComponent() {
  useTitle("AI雷达 | Sensing 全球科技情报")
  const [tab, setTab] = useState<TabID>("briefings")
  const [overview, setOverview] = useState<Overview | null>(null)
  const [list, setList] = useState<any[]>([])
  const [detail, setDetail] = useState<any | null>(null)
  const [loading, setLoading] = useState(false)
  const [error, setError] = useState("")

  useEffect(() => {
    myFetch<Overview>("/sensing/overview").then(setOverview).catch(() => {})
  }, [])

  useEffect(() => {
    let stopped = false
    setLoading(true)
    setError("")
    setDetail(null)
    myFetch<any[]>(`/sensing/${tab}`, { params: { limit: 30 } })
      .then((data) => {
        if (!stopped) setList(Array.isArray(data) ? data : [])
      })
      .catch((err) => {
        if (!stopped) {
          setList([])
          setError(err?.data?.message || err?.message || "加载失败")
        }
      })
      .finally(() => {
        if (!stopped) setLoading(false)
      })
    return () => {
      stopped = true
    }
  }, [tab])

  const openDetail = async (item: any) => {
    const id = item?.id
    if (!id) return
    if (tab !== "briefings" && tab !== "events" && tab !== "research") return
    setLoading(true)
    setError("")
    try {
      const data = await myFetch(`/sensing/${tab}/${id}`)
      setDetail(data)
    } catch (err: any) {
      setError(err?.data?.message || err?.message || "加载详情失败")
    } finally {
      setLoading(false)
    }
  }

  const stats = [
    { label: "文章", value: overview?.counts.articles },
    { label: "事件", value: overview?.counts.events },
    { label: "简报", value: overview?.counts.briefings },
    { label: "趋势", value: overview?.counts.trends },
    { label: "创业信号", value: overview?.counts.startups },
    { label: "机会", value: overview?.counts.opportunities },
  ]

  return (
    <div className="max-w-5xl mx-auto px-4 pb-10 flex flex-col gap-5">
      <SectionCard className="relative overflow-hidden">
        <div className="absolute right-[-30px] top-[-40px] text-9xl op-10 i-ph:radar-duotone" />
        <div className="flex flex-wrap items-center gap-2">
          <span className="i-ph:radar-duotone text-2xl color-primary" />
          <h1 className="text-2xl font-bold">Sensing 全球科技情报</h1>
          <Badge>只读数据</Badge>
        </div>
        <p className="text-sm op-70 mt-2">
          来自 Sensing-agent 的持续采集、聚类与研判结果：每日简报、事件流、趋势、创业信号、机会与深度研究。
        </p>
        <div className="grid grid-cols-3 md:grid-cols-6 gap-2 mt-4">
          {stats.map(s => (
            <div key={s.label} className="rounded-xl bg-base/60 border border-neutral-400/15 px-3 py-2">
              <p className="text-xs op-60">{s.label}</p>
              <p className="text-lg font-bold font-mono">{s.value ?? "—"}</p>
            </div>
          ))}
        </div>
        <p className="text-xs op-50 mt-3">
          数据更新：
          {" "}
          {fmtDate(overview?.latest.article_collected_at)}
          {" "}
          · 来源：
          {" "}
          {overview?.counts.sources ?? "—"}
        </p>
      </SectionCard>

      <div className="flex flex-wrap gap-2">
        {TABS.map(t => (
          <button
            key={t.id}
            type="button"
            onClick={() => setTab(t.id)}
            className={$(
              "flex items-center gap-1.5 px-3 py-1.5 rounded-xl text-sm cursor-pointer transition-colors",
              tab === t.id
                ? "bg-primary/20 color-primary font-bold"
                : "bg-primary/5 op-70 hover:bg-primary/10",
            )}
          >
            <span className={t.icon} />
            {t.name}
          </button>
        ))}
      </div>

      {error && (
        <div className="rounded-xl border border-red-400/30 bg-red-400/10 px-4 py-3 text-sm text-red-500">
          {error}
        </div>
      )}

      {loading && (
        <div className="flex items-center gap-2 op-60 text-sm py-6 justify-center">
          <span className="i-ph:circle-dashed-duotone animate-spin text-lg" />
          加载中…
        </div>
      )}

      {!loading && detail && (
        <DetailView tab={tab} detail={detail} onBack={() => setDetail(null)} />
      )}

      {!loading && !detail && (
        <ListView tab={tab} list={list} onOpen={openDetail} />
      )}
    </div>
  )
}

function DetailView({ tab, detail, onBack }: { tab: TabID, detail: any, onBack: () => void }) {
  if (tab === "events") {
    const event = detail.event ?? {}
    return (
      <div className="flex flex-col gap-4">
        <BackButton onBack={onBack} />
        <SectionCard>
          <div className="flex flex-wrap items-center gap-2">
            <Badge>{event.category || "event"}</Badge>
            <Badge>{EVENT_TYPE_LABEL[event.event_type] || event.event_type || "—"}</Badge>
            <span className="text-xs op-60">
              重要度
              {Math.round(event.importance_score ?? 0)}
            </span>
          </div>
          <h2 className="text-xl font-bold mt-2">{zh(event, "title")}</h2>
          <p className="text-sm op-75 mt-2 whitespace-pre-wrap">{zh(event, "summary") || "暂无摘要"}</p>
          <p className="text-xs op-50 mt-3">
            首次发现
            {" "}
            {fmtDate(event.first_detected_at)}
            {" "}
            · 最近更新
            {" "}
            {fmtDate(event.last_updated_at)}
          </p>
        </SectionCard>
        <SectionCard>
          <h3 className="font-bold mb-2">相关报道</h3>
          <div className="flex flex-col gap-2">
            {(detail.articles ?? []).map((a: any) => (
              <a
                key={a.id}
                href={a.canonical_url}
                target="_blank"
                rel="noopener noreferrer"
                className="rounded-xl border border-neutral-400/15 bg-base/50 px-3 py-2 hover:border-primary/30 transition-colors"
              >
                <p className="text-sm font-bold">{a.title}</p>
                <p className="text-xs op-60 mt-1">
                  {a.source?.name || a.source?.domain || "来源"}
                  {" "}
                  ·
                  {" "}
                  {fmtDate(a.published_at)}
                </p>
              </a>
            ))}
            {!(detail.articles ?? []).length && <p className="text-sm op-60">暂无关联报道</p>}
          </div>
        </SectionCard>
        {!!(detail.entities ?? []).length && (
          <SectionCard>
            <h3 className="font-bold mb-2">相关实体</h3>
            <div className="flex flex-wrap gap-2">
              {detail.entities.map((e: any) => (
                <Badge key={e.id}>{e.canonical_name}</Badge>
              ))}
            </div>
          </SectionCard>
        )}
      </div>
    )
  }

  const title = zh(detail, "title") || zh(detail, "question") || "详情"
  const question = zh(detail, "question")
  const markdown = zh(detail, "markdown") || ""
  return (
    <div className="flex flex-col gap-4">
      <BackButton onBack={onBack} />
      <SectionCard>
        <div className="flex flex-wrap items-center gap-2">
          <Badge>{tab === "briefings" ? (KIND_LABEL[detail.kind] || detail.kind || "简报") : (detail.mode || "研究")}</Badge>
          {hasZh(detail) && <Badge>AI 中文</Badge>}
          <span className="text-xs op-60">{fmtDate(detail.created_at || detail.finished_at)}</span>
        </div>
        <h2 className="text-xl font-bold mt-2">{title}</h2>
        {question && question !== title && (
          <p className="text-sm op-70 mt-2">{question}</p>
        )}
        {detail.reference_count != null && (
          <p className="text-xs op-50 mt-2">
            引用来源
            {detail.reference_count}
            {" "}
            条
          </p>
        )}
      </SectionCard>
      <SectionCard>
        {markdown
          ? (
              <div
                className="sensing-markdown text-sm leading-relaxed"
                dangerouslySetInnerHTML={{ __html: markdownToHtml(markdown) }}
              />
            )
          : <p className="text-sm op-60">暂无正文</p>}
      </SectionCard>
      {Array.isArray(detail.references) && detail.references.length > 0 && (
        <SectionCard>
          <h3 className="font-bold mb-2">参考资料</h3>
          <div className="flex flex-col gap-1 text-sm">
            {detail.references.map((r: any, i: number) => {
              const url = r?.url || r?.canonical_url
              const label = r?.title || r?.id || url || `参考 ${i + 1}`
              return url
                ? (
                    <a key={i} href={url} target="_blank" rel="noopener noreferrer" className="color-primary hover:underline break-all">
                      {label}
                    </a>
                  )
                : <span key={i} className="op-70 break-all">{textValue(label)}</span>
            })}
          </div>
        </SectionCard>
      )}
    </div>
  )
}

function ListView({ tab, list, onOpen }: { tab: TabID, list: any[], onOpen: (item: any) => void }) {
  if (!list.length) {
    return <SectionCard><p className="text-sm op-60 text-center py-6">暂无数据</p></SectionCard>
  }

  if (tab === "briefings") {
    return (
      <div className="grid gap-3 md:grid-cols-2">
        {list.map(item => (
          <button
            key={item.id}
            type="button"
            onClick={() => onOpen(item)}
            className="text-left rounded-2xl border border-primary/15 bg-primary/5 p-4 hover:border-primary/40 transition-colors cursor-pointer"
          >
            <div className="flex flex-wrap items-center gap-2">
              <Badge>{KIND_LABEL[item.kind] || item.kind}</Badge>
              {hasZh(item) && <Badge>AI 中文</Badge>}
              <span className="text-xs op-50">{item.generation_method}</span>
            </div>
            <p className="font-bold mt-2">{zh(item, "title")}</p>
            <p className="text-xs op-60 mt-2">
              {fmtDay(item.period_start)}
              {" "}
              →
              {fmtDay(item.period_end)}
              {" "}
              · 截止
              {" "}
              {fmtDate(item.data_cutoff_at)}
            </p>
          </button>
        ))}
      </div>
    )
  }

  if (tab === "events") {
    return (
      <div className="flex flex-col gap-2">
        {list.map(item => (
          <button
            key={item.id}
            type="button"
            onClick={() => onOpen(item)}
            className="text-left rounded-2xl border border-primary/15 bg-primary/5 p-4 hover:border-primary/40 transition-colors cursor-pointer"
          >
            <div className="flex flex-wrap items-center gap-2">
              <Badge>{item.category}</Badge>
              <Badge>{EVENT_TYPE_LABEL[item.event_type] || item.event_type}</Badge>
              <span className="text-xs op-50">
                重要度
                {Math.round(item.importance_score ?? 0)}
              </span>
            </div>
            <p className="font-bold mt-2">{zh(item, "title")}</p>
            {zh(item, "summary") && <p className="text-sm op-70 mt-1 line-clamp-3">{zh(item, "summary")}</p>}
            <p className="text-xs op-50 mt-2">{fmtDate(item.last_updated_at)}</p>
          </button>
        ))}
      </div>
    )
  }

  if (tab === "trends") {
    return (
      <div className="flex flex-col gap-2">
        {list.map(item => (
          <SectionCard key={item.id} className="flex flex-wrap items-center justify-between gap-2">
            <div>
              <p className="font-bold">{zh(item, "topic")}</p>
              <p className="text-xs op-60 mt-1">
                {CLASS_LABEL[item.classification] || item.classification}
                {" "}
                · z=
                {Number(item.z_score ?? 0).toFixed(2)}
                {" "}
                · 文章
                {item.article_count}
                {" "}
                · 事件
                {item.event_count}
              </p>
              {(zh(item, "rationale_text") || textValue(item.rationale)) && (
                <p className="text-xs op-60 mt-1">{zh(item, "rationale_text") || textValue(item.rationale)}</p>
              )}
            </div>
            <Badge>{fmtDay(item.snapshot_date)}</Badge>
          </SectionCard>
        ))}
      </div>
    )
  }

  if (tab === "startups") {
    return (
      <div className="grid gap-3 md:grid-cols-2">
        {list.map(item => (
          <SectionCard key={item.id}>
            <div className="flex flex-wrap items-center gap-2">
              <Badge>{SIGNAL_LABEL[item.signal_type] || item.signal_type}</Badge>
              {item.confidence != null && (
                <span className="text-xs op-50">
                  置信度
                  {Number(item.confidence).toFixed(2)}
                </span>
              )}
            </div>
            <p className="font-bold mt-2">{item.company || zh(item, "product") || "未命名"}</p>
            {item.product && item.company && <p className="text-sm op-70">{zh(item, "product")}</p>}
            <p className="text-sm op-75 mt-2 line-clamp-4">{zh(item, "detail_text") || textValue(item.detail) || zh(item, "market") || item.market || ""}</p>
            {item.funding_amount_usd != null && (
              <p className="text-xs op-60 mt-2">
                融资：$
                {Number(item.funding_amount_usd).toLocaleString()}
              </p>
            )}
            {item.announced_at && <p className="text-xs op-50 mt-1">{fmtDay(item.announced_at)}</p>}
          </SectionCard>
        ))}
      </div>
    )
  }

  if (tab === "opportunities") {
    return (
      <div className="flex flex-col gap-3">
        {list.map(item => (
          <SectionCard key={item.id}>
            <div className="flex flex-wrap items-center gap-2">
              <Badge>{OPP_TYPE_LABEL[item.opportunity_type] || item.opportunity_type}</Badge>
              <span className="text-xs op-50">{item.generation_method}</span>
            </div>
            <p className="font-bold mt-2">{zh(item, "title")}</p>
            <p className="text-sm op-75 mt-2 whitespace-pre-wrap">{zh(item, "description") || textValue(item.description)}</p>
            {(zh(item, "risks_text") || textValue(item.risks)) && (
              <p className="text-xs op-60 mt-2">
                风险：
                {zh(item, "risks_text") || textValue(item.risks)}
              </p>
            )}
            {(zh(item, "validation_text")) && (
              <p className="text-xs op-60 mt-1">
                验证实验：
                {zh(item, "validation_text")}
              </p>
            )}
          </SectionCard>
        ))}
      </div>
    )
  }

  return (
    <div className="flex flex-col gap-2">
      {list.map(item => (
        <button
          key={item.id}
          type="button"
          onClick={() => onOpen(item)}
          className="text-left rounded-2xl border border-primary/15 bg-primary/5 p-4 hover:border-primary/40 transition-colors cursor-pointer"
        >
          <div className="flex flex-wrap items-center gap-2">
            <Badge>{item.mode || "research"}</Badge>
            <span className="text-xs op-50">
              {item.reference_count ?? 0}
              {" "}
              条引用
            </span>
          </div>
          <p className="font-bold mt-2">{zh(item, "title")}</p>
          <p className="text-sm op-70 mt-1">{zh(item, "question")}</p>
          <p className="text-xs op-50 mt-2">{fmtDate(item.finished_at || item.created_at)}</p>
        </button>
      ))}
    </div>
  )
}

function BackButton({ onBack }: { onBack: () => void }) {
  return (
    <button
      type="button"
      onClick={onBack}
      className="flex items-center gap-1 text-sm op-70 hover:op-100 cursor-pointer transition-opacity self-start"
    >
      <span className="i-ph:arrow-left" />
      返回列表
    </button>
  )
}

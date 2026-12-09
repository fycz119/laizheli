import process from "node:process"
import { Interval } from "./consts"
import { typeSafeObjectFromEntries } from "./type.util"
import type { OriginSource, Source, SourceID } from "./types"

const Time = {
  Test: 1,
  Realtime: 2 * 60 * 1000,
  Fast: 5 * 60 * 1000,
  Default: Interval, // 10min
  Common: 30 * 60 * 1000,
  Slow: 60 * 60 * 1000,
}

export const originSources = {
  "digest": {
    name: "今日精选",
    title: "AI 评分榜",
    type: "hottest",
    column: "digest",
    color: "amber",
    interval: Time.Fast,
    home: "https://laizheli.cloud",
    desc: "每小时 AI 从当日全部资讯中挑选 Top10，按加权总分排序：影响力35% · 新颖20% · 热度20% · 可信15% · 实用10%",
  },
  "kr36": {
    name: "36氪",
    title: "快讯",
    type: "realtime",
    column: "ainews",
    color: "blue",
    interval: Time.Common,
    home: "https://36kr.com",
    desc: "科技公司与创投快讯，来自 RSSHub",
  },
  "qbitai": {
    name: "量子位",
    type: "realtime",
    column: "ainews",
    color: "purple",
    interval: Time.Common,
    home: "https://www.qbitai.com",
  },
  "techcrunch": {
    name: "TechCrunch",
    title: "AI",
    type: "realtime",
    column: "ainews",
    color: "green",
    interval: Time.Common,
    home: "https://techcrunch.com",
  },
  "verge": {
    name: "The Verge",
    title: "AI",
    type: "realtime",
    column: "ainews",
    color: "purple",
    interval: Time.Common,
    home: "https://www.theverge.com",
  },
  "openai": {
    name: "OpenAI",
    title: "官方动态",
    type: "realtime",
    column: "ainews",
    color: "slate",
    interval: Time.Slow,
    home: "https://openai.com",
  },
  "googleai": {
    name: "Google AI",
    title: "官方博客",
    type: "realtime",
    column: "ainews",
    color: "blue",
    interval: Time.Slow,
    home: "https://blog.google",
  },
  "huggingface": {
    name: "Hugging Face",
    title: "博客",
    type: "realtime",
    column: "ainews",
    color: "yellow",
    interval: Time.Slow,
    home: "https://huggingface.co",
  },
  "mittr": {
    name: "MIT科技评论",
    title: "AI",
    type: "realtime",
    column: "ainews",
    color: "red",
    interval: Time.Slow,
    home: "https://www.technologyreview.com",
  },
  "reddit": {
    name: "Reddit",
    column: "community",
    color: "orange",
    interval: Time.Common,
    home: "https://www.reddit.com",
    desc: "AI 相关社区热门讨论，经公共镜像抓取",
    sub: {
      localllama: {
        title: "r/LocalLLaMA",
        type: "hottest",
      },
      machinelearning: {
        title: "r/MachineLearning",
        type: "hottest",
      },
      artificial: {
        title: "r/artificial",
        type: "hottest",
      },
      openai: {
        title: "r/OpenAI",
        type: "hottest",
      },
      singularity: {
        title: "r/singularity",
        type: "hottest",
      },
      stablediffusion: {
        title: "r/StableDiffusion",
        type: "hottest",
      },
    },
  },
  "hackernews": {
    name: "Hacker News",
    color: "orange",
    column: "community",
    type: "hottest",
    home: "https://news.ycombinator.com/",
  },
  "producthunt": {
    name: "Product Hunt",
    color: "red",
    column: "indie",
    type: "hottest",
    home: "https://www.producthunt.com/",
  },
  "github": {
    name: "Github",
    color: "gray",
    home: "https://github.com/",
    column: "indie",
    sub: {
      "trending-today": {
        title: "Today",
        type: "hottest",
      },
    },
  },
} as const satisfies Record<string, OriginSource>

export function genSources() {
  const _: [SourceID, Source][] = []

  Object.entries(originSources).forEach(([id, source]: [any, OriginSource]) => {
    const parent = {
      name: source.name,
      type: source.type,
      disable: source.disable,
      desc: source.desc,
      column: source.column,
      home: source.home,
      color: source.color ?? "primary",
      interval: source.interval ?? Time.Default,
    }
    if (source.sub && Object.keys(source.sub).length) {
      Object.entries(source.sub).forEach(([subId, subSource], i) => {
        if (i === 0) {
          _.push([
            id,
            {
              redirect: `${id}-${subId}`,
              ...parent,
              ...subSource,
            },
          ] as [any, Source])
        }
        _.push([`${id}-${subId}`, { ...parent, ...subSource }] as [
          any,
          Source,
        ])
      })
    } else {
      _.push([
        id,
        {
          title: source.title,
          ...parent,
        },
      ])
    }
  })

  return typeSafeObjectFromEntries(
    _.filter(([_, v]) => {
      if (v.disable === "cf" && process.env.CF_PAGES) {
        return false
      } else {
        return v.disable !== true
      }
    }),
  )
}
import { readFileSync } from "node:fs"
import process from "node:process"

// 「今日精选」：读取每小时由 Kilo CLI 生成、按加权总分排序的 Top10
// 文件由宿主机 /opt/newsnow-data 只读挂载进容器
export default defineSource(async () => {
  const file = process.env.DIGEST_FILE || "/usr/app/digest-data/digest.json"
  const data = JSON.parse(readFileSync(file, "utf-8"))
  if (!Array.isArray(data.items) || !data.items.length) throw new Error("digest not ready")
  return data.items
})
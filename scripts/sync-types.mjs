// 把生成的数据库类型同步给前端（唯一事实来源：supabase/migrations）
import { copyFile, mkdir } from 'node:fs/promises'
import { dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))

const source = resolve(here, '..', 'types', 'database.ts')
const target = resolve(here, '..', '..', 'sitedemo-web', 'src', 'types', 'database.ts')

await mkdir(dirname(target), { recursive: true })
await copyFile(source, target)
console.log(`synced ${source} -> ${target}`)

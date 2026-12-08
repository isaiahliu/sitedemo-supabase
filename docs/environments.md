# 开发 / 生产环境隔离（Cloudflare + Supabase）

> 两边的“环境”不是同一个概念：Supabase 的隔离单位是 **project**，Cloudflare 的隔离单位是
> **Worker（或 Pages project）**。把它们对齐，才不会出现“预览环境写进了生产库”。

## 四条原则

1. **一个环境一个后端项目**：不要在同一个 Supabase 项目里用 schema 区分环境（`dev.` schema 不是环境）。
2. **数据只向下流动**：生产数据不回灌开发；需要样本就脱敏导出。
3. **凭据按环境注入**：前端只拿 publishable/anon key，且构建期注入，仓库里永不留真值。
4. **迁移单向**：local → dev → prod，只增不改；生产永远不手改 schema。

## Supabase 侧

### 三个层级

| 层级 | 形态 | 用途 |
| --- | --- | --- |
| 本地 | `supabase start`（Docker） | 改 schema、跑 `db reset` + seed、`npm run test:db` |
| dev | 云端独立项目（`sitedemo-dev`） | 预览部署联调、给同事试、跑迁移演练 |
| prod | 云端独立项目（`sitedemo-prod`） | 真实用户与数据 |

项目之间是硬隔离：独立数据库、独立 Auth 用户池、独立密钥、独立 URL、独立备份。
这也意味着 **Auth 配置要按项目各配一遍**（Site URL、Redirect URLs、SMTP）。

### 迁移流水线

```bash
# 1) 本地
npx supabase db reset                 # 重建 + 跑 migrations + seed
npm run test:db                       # PGlite 断言（不用 Docker 也能跑）

# 2) 推到 dev（--remote 可以直接指定 ref，不必先 link 到它）
npx supabase db push --remote=<dev-ref> --dry-run
npx supabase db push --remote=<dev-ref>

# 3) 验证后再推 prod
npx supabase db push --remote=<prod-ref> --dry-run
npx supabase db push --remote=<prod-ref>
```

* `--remote=<ref>` 让你在一条命令里切换目标，不需要反复 `link`；
* 本地 `link` 只记录“默认项目”，`supabase/.temp/` 已 gitignore；
* **seed 只属于本地**：`db push` 不会带 seed；云端示例数据用 `supabase/demo_data.sql` 手工灌。

### 配置文件的边界

`supabase/config.jsonc` 描述的是**本地栈**。它不会随 `db push` 生效，但 `supabase config push`
会把这些值（包括 `auth.site_url`）推到云端项目——本项目文件里写的是 localhost，推之前必须改。

### 分支环境（可选）

Supabase Branching 能为 PR 建临时数据库分支（付费 + GitHub 集成）。没有它就用一个共享的 dev 项目，
约定“同一时间只有一个人在 dev 上跑迁移”。

### 密钥放在哪

| 密钥 | 位置 | 绝不 |
| --- | --- | --- |
| `SUPABASE_ACCESS_TOKEN`（CLI） | 本地环境变量 / CI secret | 提交到仓库 |
| `SUPABASE_DB_PASSWORD` | 同上 | 写进前端 |
| publishable / anon key | Cloudflare 构建期变量 | 当作权限边界（权限在 RLS） |
| `service_role` | 仅服务端（Edge Function / 脚本） | 出现在任何前端产物 |

## Cloudflare 侧

### 隔离单位

* **Worker** 是最小隔离单元：每个 Worker 有独立域名、独立版本历史、独立变量。
* 做真正的 staging：建**两个 Worker**（`sitedemo-web` / `sitedemo-web-dev`），或一个 Worker 用
  `wrangler.jsonc` 的 `env` 块部署两个环境（`wrangler deploy --env dev`）。
* 关键点：`VITE_SUPABASE_URL` / `VITE_SUPABASE_PUBLISHABLE_KEY` 是**构建期**变量，
  它们决定这份产物连哪个 Supabase 项目——所以“环境”本质上由**构建变量**决定。

### 预览部署的坑

分支/PR 的预览部署通常**复用生产 Worker 的构建变量**，于是预览站点会连到生产库。
两个稳的做法：

1. 给预览单独准备一个 Worker（推荐，简单可控）；
2. 若平台支持按 environment 配置构建变量，就 Preview 一套指向 dev 项目。

### 域名与 Auth 回调

| 环境 | 域名 | Supabase Redirect URLs |
| --- | --- | --- |
| 生产 | `https://sitedemo-web.<account>.workers.dev` 或自定义域 | 精确匹配 + `/orders` |
| 预览 | `https://<version>-sitedemo-web.<account>.workers.dev` | `https://*-sitedemo-web.<account>.workers.dev/**` |
| 本地 | `http://localhost:5173` | 精确匹配 |

### 回滚

Cloudflare：Workers → Deployments/Versions 可以直接回滚到任意历史版本（秒级）。
Supabase：**没有 schema 回滚**，只有备份/PITR 与补偿迁移——所以 `db push --dry-run` 必看，
破坏性变更（删列/改类型）单独一次发布，并且先在生产验证过。

## 推荐组合

| 场景 | 前端 | 后端 |
| --- | --- | --- |
| 本地开发 | `npm run dev`（5173） | 本地 Supabase 栈 |
| PR / 预览 | 预览部署（或 dev Worker） | dev 项目 |
| 生产 | 生产 Worker | prod 项目 |

## 红线清单

- [ ] 预览、开发环境**永远不连** prod 项目
- [ ] prod 的 `service_role` 不在任何前端产物里（构建后 `grep` 一遍）
- [ ] 迁移只增不改；生产不在 SQL Editor 手改 schema（紧急改动也要补迁移）
- [ ] Auth 的 Site URL / Redirect URLs 按环境分别配置
- [ ] 每次 `db push` 前先 `--dry-run`
- [ ] 生产库开启备份/PITR（按套餐能力），并演练过一次恢复

## 成本与运维

* Supabase 免费层两个项目够用，但**闲置约一周会 pause**，演示环境要定期唤醒；
* Cloudflare Workers 免费额度（10 万请求/天）对 demo 足够，静态资源请求不计费；
* dev 项目可以设成更小的实例，prod 按数据量选规格。

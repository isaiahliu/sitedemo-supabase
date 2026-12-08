# sitedemo-supabase · 后端（Supabase）

采购单演示项目的服务端，完全构建在 Supabase 之上：**Postgres + Auth + PostgREST + RLS**。
没有自建 API 层——前端用 `@supabase/supabase-js` 直连 PostgREST，权限由数据库的行级安全（RLS）判定。

## 目录

```
sitedemo-supabase/
├─ supabase/
│  ├─ config.jsonc                                  # 本地栈配置（端口、Auth 回调、seed）
│  ├─ migrations/
│  │  ├─ 20261208120000_init_schema.sql             # 枚举 / 表 / 约束 / 业务触发器
│  │  ├─ 20261208120100_auth_and_rls.sql            # 资料镜像触发器、RLS 策略、GRANT
│  │  └─ 20261208120200_purchase_order_rpc.sql      # save_purchase_order / 统计 RPC
│  ├─ seed.sql                                      # 仅本地：演示账号 + 示例采购单
│  └─ demo_data.sql                                 # 云端用：给已有账号灌 4 张示例采购单
├─ scripts/sync-types.mjs                           # 生成的类型同步给前端
└─ package.json                                     # db:* / gen:types 脚本
```

## 设计文档

* [docs/deploy.md](docs/deploy.md) —— 部署到 Supabase Cloud 的完整步骤
* [docs/environments.md](docs/environments.md) —— 开发 / 生产环境隔离（Cloudflare + Supabase）
* [docs/ktorpure-parity.md](docs/ktorpure-parity.md) —— 与 ktorpure 后端的接口约定对齐（信封 / 分页 / lookup / CRUD）
* [examples/envelope_rpc.sql](examples/envelope_rpc.sql) —— 信封方案的参考实现（可直接复制到新项目）

## 数据模型

```
auth.users ──(trigger: handle_new_user)──> public.profiles
                                               ▲ created_by / updated_by
                                               │
                                    public.purchase_orders
                                      · po_number  PO-YYYYMM-1001（序列生成）
                                      · status     draft → submitted → approved → received
                                      · total_amount / item_count 由明细触发器回写
                                               │ 1:N (on delete cascade)
                                    public.purchase_order_items
                                      · line_total 生成列 = round(quantity * unit_price, 2)
```

业务规则全部下沉到数据库，API 层不需要重复实现：

| 规则 | 实现 |
| --- | --- |
| 编号自动生成 | `assign_purchase_order_number()` BEFORE INSERT |
| 金额自动汇总 | `refresh_purchase_order_totals()` AFTER INSERT/UPDATE/DELETE（明细） |
| 行金额不可伪造 | `line_total` 生成列 |
| 状态机 | `guard_purchase_order_update()`：draft→submitted→approved→received，非终态可 cancelled |
| 无明细不能提交 | 同上，`item_count = 0` 时抛 `check_violation` |
| 离开草稿即锁定 | 头内容与明细的 BEFORE 触发器都会拒绝修改 |
| 审计字段 | `updated_by := auth.uid()`，`updated_at` 触发器 |

## 权限（RLS）

| 表 | 读 | 写 |
| --- | --- | --- |
| `profiles` | 登录用户可读（用于展示创建人） | 只能改自己那行 |
| `purchase_orders` | 本人 `created_by = auth.uid()`；manager/admin 可读全部 | 只能以自己的身份创建、只能更新自己的行、只能删除自己的**草稿** |
| `purchase_order_items` | 父单可见即可见 | 父单属于自己且为 `draft` 时可增删改 |

要点：

* 客户端只拿 `anon`/`publishable` key，`service_role` 永远不出现在前端。
* 策略里用 `(select auth.uid())` 而不是裸 `auth.uid()`，让 Postgres 把函数调用提到 InitPlan，避免逐行重复求值。
* 明细策略里的 `exists (select 1 from purchase_orders ...)` 本身也受父表 RLS 约束，"能读哪些明细"与"能读哪些头"自动一致。
* `GRANT` 给 `authenticated` 而不是 `anon`，匿名用户碰不到业务表。

## RPC 接口

`save_purchase_order(p_id uuid default null, p_header jsonb default '{}', p_items jsonb default '[]')`
→ 返回 `uuid`。一个事务内完成「头 + 明细全量替换」，新建时强制 `draft`、编号由服务端生成。
`security invoker`，所以 RLS 照常生效。

`purchase_order_stats()` → `table(status, order_count, total_amount)`，给工作台卡片做聚合。

## 本地开发

前置：Docker（Supabase 本地栈是容器化的），Node 20+。

```bash
cd sitedemo
npm install
npx supabase start        # 首次会拉镜像，几分钟
npx supabase db reset     # 应用 migrations + seed
```

输出里会给出：

* API URL `http://127.0.0.1:54321`
* `anon key` / `service_role key`（**只把 anon key 填到前端**）
* Studio `http://127.0.0.1:54323`
* Mailpit（收测试邮件）`http://127.0.0.1:54324`

演示账号（seed 写入）：`demo@sitedemo.dev` / `demo1234!`

把类型同步给前端（数据库结构变更后重跑）：

```bash
npm run gen:types:web
```

> 没有 Docker 时可以在面板（Dashboard）SQL Editor 里按顺序手工执行三个 migration 文件；
> `types/database.ts` 也就无需重新生成（前端仓库里已经放了一份与 migration 对齐的版本）。

常用脚本：

| 命令 | 作用 |
| --- | --- |
| `npm run db:start` / `db:stop` | 启停本地栈 |
| `npm run db:reset` | 重建本地库并跑 migrations + seed |
| `npm run db:push` | 把迁移推到云端（= `supabase db push --remote`） |
| `npm run db:migrations` | 对比本地迁移文件与云端历史（`--remote`） |
| `npm run db:diff -- my_change` | 生成本地增量迁移 |
| `npm run db:lint` | 检查本地 schema 与函数告警 |
| `npm run gen:types` | 从**本地**库生成类型到 `types/database.ts` |
| `npm run gen:types:remote` | 从**云端**库生成类型 |
| `npm run gen:types:web` | 生成（本地）并复制到兄弟目录 `../sitedemo-web/src/types/database.ts` |

## 部署到 Supabase Cloud

完整步骤（建项目、校验 SQL、迁移冲突、Auth 配置、上线自检、限额与备份）见
**[docs/deploy.md](docs/deploy.md)**。最小流程：

```bash
npx supabase login
npx supabase link --project-ref <project-ref>

npx supabase db push --remote --dry-run   # 先干跑，只打印将要执行的迁移
npx supabase db push --remote             # 只推 migrations，不执行 seed
npx supabase migration list --remote      # 核对本地文件与云端历史
```

> **CLI v3 起 `db push` / `gen types` 默认指向本地**，操作云端必须显式加 `--remote`。
> v2 时代的教程里 `supabase db push` 直接打生产，现在照抄只会打本地库（没装 Docker 会直接报错）。
> 也不要加 `--include-seed`：那会把 demo 账号和示例采购单写进生产。

之后在 Dashboard 做三件事：

1. **Authentication → URL Configuration**：Site URL 填前端地址
   （Workers 项目是 `https://sitedemo-web.<account>.workers.dev`，Pages 是 `.pages.dev`），
   Redirect URLs 再加上同一个域名下的 `/orders`。
2. **Authentication → Sign In / Providers → Email**：演示期可以关 *Confirm email*，
   上线建议开启，并配置自建 SMTP（内置邮件服务有速率限制）。
3. **Project Settings → API**：把 Project URL 与 publishable/anon key 填进前端**构建期**变量
   （Workers Builds → Settings → Build → Variables and Secrets）。

## 安全清单

* `supabase/migrations` 是 schema 的唯一事实来源，改结构一律新增迁移文件，不要手改线上库。
* 每张表都 `enable row level security`，新增表时同步写策略（没有策略 = 默认拒绝）。
* 任何 `security definer` 函数都固定 `search_path = ''` 并 schema 限定引用（见 `handle_new_user`, `is_manager`）。
* 需要跨用户/跨表的特权逻辑才用 `security definer`；`save_purchase_order` 用 invoker，避免绕过 RLS。
* 金额、编号、状态流转一律数据库侧校验，前端校验只是为了体验。

## 常见问题

**`db reset` 提示 seed 跳过？** `seed.sql` 整个包在 `do $$ ... exception when others ...` 里。
本地 GoTrue 版本偶尔会要求 `auth.users`/`auth.identities` 的额外列，此时只打印 notice，不影响迁移。
直接在前端注册账号即可，示例数据可以手工建。

**登录成功但列表是空的？** RLS 只返回 `created_by = auth.uid()` 的行。seed 数据属于 demo 账号，
用自己的账号注册后需要自己建单；想看到别人的单，把 `profiles.role` 改成 `manager`。

**`new row violates row-level security policy`？** 检查 `created_by` 是否被前端伪造，
以及是否在非草稿状态下动明细。

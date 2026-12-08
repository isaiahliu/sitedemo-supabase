# 后端部署指南（Supabase Cloud）

> 目标：把 `sitedemo-supabase` 部署成一个真实的云端 Supabase 项目，让 Cloudflare 上的前端能登录、能读写采购单。
> 迁移文件是唯一事实来源；**前端不需要改任何代码**，只需要拿到 URL 与 publishable key。

## 0. 部署的真正内容

Supabase 项目不是"上传代码"，而是三件事：

| 组成 | 内容 | 谁负责 |
| --- | --- | --- |
| 数据库 schema | `supabase/migrations/*.sql`（表、枚举、触发器、RLS、RPC） | 用 CLI 推上去 |
| Auth 配置 | Site URL、回调白名单、邮件模板/SMTP、是否强制邮箱确认 | Dashboard 设置 |
| API 凭据 | Project URL + publishable/anon key | 填进前端构建变量 |

代码（GoTrue / PostgREST / Studio）由 Supabase 托管，我们只交付 schema 和配置。
`seed.sql` **只在本地** `db reset` 时执行，永远不会进生产。

## 1. 创建项目

Dashboard → **New project**：

* **Name**：`sitedemo`
* **Database Password**：生成强密码并**存好**（后面 `db push` 要用；丢了只能在 Dashboard 里重置）
* **Region**：选离用户最近的（前端在 Cloudflare 边缘，数据库是单区域的，
  亚太用户可选 `Southeast Asia (Singapore)` / `Northeast Asia (Tokyo)`）
* **Plan**：先用 Free；注意免费项目**闲置约一周会被自动 pause**，需要手动恢复

创建后记下 **Project ref**（形如 `abcdefghijklmnopqrst`，在 Project Settings → General 里，
也出现在 API URL `https://<ref>.supabase.co` 里）。

## 2. 登录并关联

```bash
cd sitedemo-supabase
npx supabase login                      # 浏览器授权，或：$env:SUPABASE_ACCESS_TOKEN="sbp_..."
npx supabase link --project-ref <ref>   # 关联本地仓库与云端项目
```

> **CLI v3 的重要变化**：`db push` / `db diff` / `db lint` / `gen types` 现在**默认指向本地**，
> 要操作云端必须显式加 `--remote`。v2 时代的教程里这些命令直接打生产，照抄会打空。

`link` 会把项目引用写到 `supabase/.temp/`（已 gitignore），不会写入版本库。

## 3. 推 schema（先干跑）

```bash
# 先看会执行哪些迁移，不做任何改动
npx supabase db push --remote --dry-run

# 真正执行（没存密码时会交互式询问）
npx supabase db push --remote
# 或非交互：npx supabase db push --remote --password '<database-password>'
```

三个迁移按文件名顺序执行：

1. `20261208120000_init_schema.sql` —— 枚举、两张表、生成列、编号/合计/状态机/锁单触发器
2. `20261208120100_auth_and_rls.sql` —— `handle_new_user`、RLS 策略、GRANT
3. `20261208120200_purchase_order_rpc.sql` —— `save_purchase_order`、`purchase_order_stats`

**不要加 `--include-seed`**：那会把 demo 账号和 4 张示例单写进生产。

### 确认结果

```bash
npx supabase migration list --remote    # 本地文件与云端历史是否一一对应
```

或在 Dashboard → SQL Editor 里抽查：

```sql
select tablename, rowsecurity from pg_tables where schemaname = 'public';
-- 三张表都应 rowsecurity = true

select schemaname, tablename, policyname from pg_policies where schemaname = 'public';
-- 应有 11 条策略（profiles 3 + purchase_orders 4 + purchase_order_items 4）

select proname from pg_proc where pronamespace = 'public'::regnamespace;
-- set_updated_at / handle_new_user / assign_purchase_order_number / guard_purchase_order_update
-- guard_purchase_order_items / refresh_purchase_order_totals / is_manager
-- save_purchase_order / purchase_order_stats
```

## 4. 配置 Auth

Dashboard → **Authentication**：

| 项 | 建议值 | 说明 |
| --- | --- | --- |
| **Site URL** | `https://sitedemo-web.<account>.workers.dev` | 邮件链接的默认跳转目标；不改的话确认链接会指向 `http://localhost:3000` |
| **Redirect URLs** | 上面同一个域名，外加 `https://sitedemo-web.<account>.workers.dev/orders` | 前端 `signUp` 里的 `emailRedirectTo` 必须命中白名单，否则被回退到 Site URL |
| **Email → Confirm email** | 演示期可关闭；上线建议开启 | 关闭后注册即登录；开启后需要点击确认邮件 |
| **Email SMTP** | 配自建 SMTP（Resend/SendGrid/SES…） | 内置邮件服务有严格速率限制，只适合测试 |
| **Password minimum length** | ≥ 8（默认 6） | 与前端 `minLength=6` 对齐调整 |

本项目的角色模型：新用户默认 `role = 'buyer'`（见 `profiles` 默认值），
`manager`/`admin` 可以跨用户**只读**全部采购单。把自己升级成 manager：

```sql
update public.profiles set role = 'manager' where email = 'you@example.com';
```

## 4.5 演示账号与示例数据（生产）

`seed.sql` 只在本地 `supabase db reset` 时执行，`db push` **不会**把 seed 带到云端——
所以刚部署的项目里没有 `demo@sitedemo.dev`，也没有示例采购单。这是有意的：生产库不该预置弱口令账号。

需要演示数据时，两步：

1. **Dashboard → Authentication → Users → Add user**
   * Email：`demo@sitedemo.dev`（或任意）
   * Password：自己定，建议 12 位以上
   * 勾选 **Auto Confirm User**（跳过邮箱确认，也就绕开了 Site URL 那个坑）
2. 打开 `supabase/demo_data.sql`，确认顶部 `v_email` 指向该账号，整段贴进 **SQL Editor** 执行。

执行结果是 4 张不同状态的采购单（draft / submitted / approved / received），
金额与行数由触发器算好。脚本是幂等的：该账号已有单据会跳过；账号不存在会报错提示先建用户。

> 这是**公开站点上的公共演示账号**，任何拿到地址的人都能登录甚至建单。
> 不想被乱写就定期轮换密码，或把演示账号租的角色限制成只读（RLS 里按 `profiles.role` 加一条策略）。
> 只想自己用，可以直接在前端注册一个账号，然后手工建单——不需要这个脚本。

## 5. 取凭据，填进前端

Dashboard → **Project Settings → API**：

* **Project URL**：`https://<ref>.supabase.co`
* **Publishable key**（新项目，`sb_publishable_...`）或 **Legacy anon key**（`eyJhbGciOi...`）
* **service_role / secret key 只留在服务端**，绝不能进前端产物

到 Cloudflare → `sitedemo-web` → Settings → Build → **Variables and Secrets**：

| 变量 | 值 | 环境 |
| --- | --- | --- |
| `VITE_SUPABASE_URL` | `https://<ref>.supabase.co` | Production + Preview |
| `VITE_SUPABASE_PUBLISHABLE_KEY` | `sb_publishable_...` | Production + Preview |

这些是**构建期**变量（Vite 会内联进 JS），改完必须重新构建才会生效。

## 6. 同步 TypeScript 类型

数据库是唯一事实来源，云端 schema 定稿后重新生成一次类型：

```bash
npm run gen:types:remote     # supabase gen types typescript --remote --schema public > types/database.ts
npm run gen:types:web        # 复制到兄弟目录 ../sitedemo-web/src/types/database.ts
```

两个仓库并排 checkout 时这一步可以直接跑；分开放就把生成的 `types/database.ts` 手动拷过去。

## 7. 上线自检

用前端真实走一遍（不是看 Dashboard 绿灯就算完）：

1. 注册一个新账号 → 能收到确认邮件（若开启确认）→ 能登录。
2. 新建采购单 → `PO-YYYYMM-####` 自动生成、合计金额非 0。
3. Submit → Approve → Receive 全流程走通；提交后再改内容应被拒绝。
4. 退出登录，用第二个账号登录 → 列表应为空（RLS 生效）。
5. 浏览器 DevTools → Network：请求打到 `https://<ref>.supabase.co/rest/v1/...`，状态 200，
   响应头带 `content-profile`，没有 CORS 报错。

## 8. 日常演进

```bash
# 1) 本地改 schema（新写一个迁移文件，不要改历史迁移）
npx supabase migration new add_supplier_contacts

# 2) 本地验证
npm run test:db               # PGlite 跑迁移 + 28 条断言，不需要 Docker
npx supabase db reset         # 有 Docker 时：重建本地库并跑 seed

# 3) 推生产（仍然先干跑）
npx supabase db push --remote --dry-run
npx supabase db push --remote

# 4) 重新生成类型
npm run gen:types:remote && npm run gen:types:web
```

原则：**迁移只增不改**。已经推到生产的迁移文件被修改后，本地与云端历史会分叉，
`db push` 会报 migration history 冲突。真的分叉了：

```bash
npx supabase migration list --remote          # 对比本地/远端
npx supabase migration repair --remote --status applied <version>   # 仅标记，不执行 SQL
```

## 9. 备份、监控与限额

* **Backups**：Dashboard → Database → Backups。能力与套餐挂钩，免费项目只有基础备份，
  生产建议 Pro + PITR；无论哪种，都别把"有备份"当成"能回滚任意时刻"。
* **Logs**：Dashboard → Logs（API / Postgres / Auth），排查 401/500 的第一现场。
* **限额**：免费项目有数据库大小、月活用户、出口带宽、Auth 邮件速率等限制；
  另外**闲置一周会 pause**，定时健康检查或升级套餐可以规避。
* **连接数**：Serverless 场景（如 Cloudflare Workers 直连）应当用 Supavisor pooler，
  本项目前端走 PostgREST（HTTP），不直接连 Postgres，因此不受此限制。

## 10. 常见问题

| 现象 | 原因 / 处理 |
| --- | --- |
| `password authentication failed` | `db push` 的 `--password` 与项目密码不一致；Dashboard → Settings → Database 可重置 |
| `db push` 提示 migrations 冲突 | 云端被手改过或历史不一致；先 `migration list --remote`，必要时 `migration repair` |
| 前端报 `Invalid API key` | 用了 secret/service_role key，或 URL 与 key 不属于同一项目 |
| 登录 200 但列表空 | RLS 正常：只看得到 `created_by = auth.uid()` 的行；换 demo 账号或把 role 改成 manager |
| `new row violates row-level security policy` | 前端伪造了 `created_by`，或从非草稿状态写明细 |
| 确认邮件点开后跳到 **localhost** | Supabase 的 **Site URL 还是默认的 `http://localhost:3000`**：GoTrue 只在 `redirect_to` 命中白名单时才用它，否则回落到 Site URL。改成线上域名并加上 `.../orders` 后**重新发一封**，旧邮件里的链接不会变 |
| 想改 Auth 配置却不敢动 Dashboard | 本地 `supabase/config.jsonc` 只作用于本地栈；但 `supabase config push` 会把它推到云端（本项目文件里写的是 localhost），推之前务必改掉站点地址 |
| Auth 报 `email rate limit exceeded` | 内置 SMTP 限额，配自建 SMTP |
| 某些受管环境里 CLI 报 `PermissionDenied: telemetry.json` | 把 `$env:USERPROFILE` 指到可写目录，或在普通终端里运行 |

## 11. 安全清单

- [ ] 前端只出现 publishable/anon key，`service_role`/secret key 不出现在任何构建产物里
- [ ] 三张表全部 `enable row level security`（迁移已保证，改动后复查 `pg_tables.rowsecurity`）
- [ ] 新表新增策略（没有策略 = 默认全拒）
- [ ] `security definer` 函数固定 `search_path = ''`，引用全部 schema 限定
- [ ] 业务校验（金额、编号、状态机、锁单）留在数据库，不依赖前端
- [ ] Auth 开启邮箱确认 + 强密码策略；必要时开 CAPTCHA
- [ ] 生产环境关闭匿名登录（`enable_anonymous_sign_ins: false`，已是默认）

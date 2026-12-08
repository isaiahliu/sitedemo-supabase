# 让 Supabase 后端「长得像」ktorpure

> 目标：把 ktorpure（Ktor + Exposed + ProcessController + DataResponse）的接口约定，映射到
> Supabase（PostgREST + Postgres RLS + RPC），做到接口形态一致、开发体验接近。
> 参考实现见 [examples/envelope_rpc.sql](../examples/envelope_rpc.sql)（已在 PGlite 上验证）。

## 先看结论

| 项 | 能不能 1:1 | 说明 |
| --- | --- | --- |
| 响应信封 `{data, meta:{paging}, errors, ...}` | ✅ | 用 RPC 返回 jsonb，字段名与 ktorpure 完全一致 |
| 分页语义（pageIndex/pageSize/pageCount/itemCount） | ✅ | 同一套算法，含 `pagingEnabled=false` |
| 批量写（create/update 收数组、delete 收 id 数组） | ✅ | 一个 RPC 一个事务 |
| lookup 枚举端点 | ✅ | 字典表 + `lookup()` RPC，返回 `{code,message,description,ordinal,stage}` |
| 路由风格 `GET /purchase-order?pageIndex=1` | ❌ | PostgREST 的 RPC 是 `POST /rest/v1/rpc/purchase_order_list`；要真路径得加一层网关 |
| 错误用 4xx + 信封 | ⚠️ | PostgREST 一抛错就换成它自己的 JSON；要么业务错误走 200+errors，要么加网关 |
| `POST /{id}/approve` 这类动作 | ✅ | `rpc/purchase_order_approve {p_id, p_commit}` |
| cookie `ACCESS_TOKEN` 认证 | ⚠️ | 建议改用 Supabase JWT；硬要 cookie 得靠网关 |
| `summarize` / `export` / `sessionKeys`(SSE) | ⚠️ | 可做但要单独实现，不在本文范围 |

**一句话**：信封、分页、批量写、lookup 可以做到逐字段一致；路径与 HTTP 状态码做不到，除非加一层薄网关。

## 为什么不是「直接查表 + 前端包一层」

PostgREST 的优势是通用过滤/嵌入，但它的响应体是**裸数组**，分页信息在 `Content-Range` 头里，
错误是 `{code,message,details,hint}`。想让前端拿到 `{data, meta.paging}`，只有三条路：

| 方案 | 做法 | 优点 | 代价 |
| --- | --- | --- | --- |
| **A. RPC 信封**（推荐） | 每个领域 5 个 `security invoker` 函数，返回 jsonb 信封 | 零额外运行时；RLS 照常生效；一个请求一个事务；`gen types` 能生成类型 | 写 SQL 略多；失去 PostgREST 的通用过滤/嵌入 |
| B. 网关 | Edge Function/Worker 转发到 PostgREST 再包信封 | 保留全部 PostgREST 能力；能控制状态码与真路径 | 多一层部署与冷启动；要透传 JWT；调试链路变长 |
| C. 前端适配器 | 只在 SDK 层包一层 | 成本最低 | 网络契约没变，跨端（App/第三方）拿不到统一格式 |

选 A：它的语义最接近 ProcessController —— 每个实体一组固定动作，业务规则在数据库里，
而 Supabase 的 `security invoker` 保证 RLS 不被绕过。

## 1:1 映射表

| ktorpure | Supabase（方案 A） | 备注 |
| --- | --- | --- |
| `GET /sampleproj/demo/department?pageIndex=1` | `POST /rest/v1/rpc/department_list` body `{"p_search":{...}}` | 函数声明 `stable` 时也可用 GET + query 参数，但嵌套搜索体用 POST 更稳 |
| `GET /department/{id}` | `rpc/department_get` `{"p_id":"..."}` | 未命中返回 `errors[0].code=NOT_FOUND` |
| `GET /department/summarize` | `rpc/department_summarize` | 按需实现 |
| `POST /department` body `[dto,...]` | `rpc/department_create` `{"p_dtos":[...]}` | 批量、全成或全败 |
| `PUT /department` body `[dto,...]` | `rpc/department_update` `{"p_dtos":[...]}` | 同上 |
| `DELETE /department?id=1&id=2` | `rpc/department_delete` `{"p_ids":[...]}` | 返回 `{"affected":n}` |
| `POST /department/{id}/approve` | `rpc/department_approve` `{"p_id":..,"p_commit":{..}}` | 动作类 RPC |
| `GET /lookup/PO_STATUS?include=&exclude=` | `rpc/lookup` `{"p_type":"PO_STATUS","p_include":[],"p_exclude":[]}` | 也可一个类型一个 RPC |
| `DataResponse` | 同名 jsonb 结构 | 见下 |
| `AbstractSearchingRequest` | `p_search jsonb` | 见下 |
| `ProcessController` | 一组 plpgsql 函数 | 一个领域一个文件 |

### 信封（逐字段一致）

```json
{
  "errors": [{ "code": "NOT_FOUND", "parameters": [], "message": "记录不存在", "reason": null }],
  "confirmations": [],
  "warnings": [],
  "data": [ { "id": "...", "poNumber": "PO-202612-1001" } ],
  "meta": { "paging": { "pageCount": 1, "itemCount": 2, "pageIndex": 1, "pageSize": 20 }, "sessionKeys": [] },
  "extraData": {}
}
```

* `data` **永远是数组**，`getOne` 也是长度 0/1 的数组（ktorpure 的 swagger 就是 `data: T[]`）；
* `meta.paging` 在非分页接口输出 `null`（与 ktorpure 的 `MetaDto.paging=null` 一致）；
* 字段名 camelCase，数据库列保持 snake_case —— RPC 里用 `jsonb_build_object` 或 `as "poNumber"` 起别名。

### 搜索请求（p_search）

```json
{
  "pageIndex": 1,
  "pageSize": 20,
  "sortedBy": "createdAt_desc",
  "quickSearch": "aurora",
  "pagingEnabled": true,
  "id": [], "excludeId": []
}
```

* `pageIndex` 从 1 开始，`pageSize` 默认 20、上限 100（与 `AbstractSearchingRequest` 一致）；
* `sortedBy` 形如 `field_asc,field2_desc`：**必须走白名单映射**（示例里用 CASE），绝不能把字符串拼进 SQL；
* `pagingEnabled=false` 时 pageSize = itemCount、pageCount = 1。

## lookup：枚举的特殊映射

ktorpure 的 lookup 是「代码枚举 + properties 里的 i18n 文案」，运行时按 `messageCode` 取文案。
Supabase 里没有“代码枚举”这层，建议改成**字典表**：

```sql
create table public.lookup_item (
  lookup_type text not null,      -- PO_STATUS / TASK_TYPE ...
  code        text not null,      -- 'draft' / 'A' / 'D'
  message     text not null,      -- 默认语言文案
  description text,
  ordinal     int  not null default 0,
  stage       text,               -- 流程阶段，可选
  enabled     boolean not null default true,
  primary key (lookup_type, code)
);
```

* `lookup(type, include, exclude)` 返回与 ktorpure `AbstractLookupDto` 同形的数据；
* 字典数据**写在迁移里**（`insert ... on conflict do update`），随 `db push` 上线，可评审；
* 与 Postgres 枚举同步：`select enumlabel from pg_enum join pg_type ...` 一条 SQL 就能生成初始字典，
  建议用脚本生成一次、落成迁移，而不是运行时读 catalog；
* i18n：把 `message` 换成 `label jsonb`（`{"zh":"草稿","en":"Draft"}`）再加个 `p_locale` 参数即可；
  若要和 ktorpure 的 properties 对齐，可以让 CI 从 `.properties` 生成 `insert` 语句。

**不建议**用 Postgres 原生 enum 直接当业务枚举：加值要 `ALTER TYPE`（不可回滚、不能删值），
而字典表只是数据行。

## 与 ktorpure 的三处刻意差异

| 差异 | ktorpure | 本方案 | 理由 |
| --- | --- | --- | --- |
| 业务错误的 HTTP 状态 | 4xx + `DataResponse` | **200 + `errors[]`** | PostgREST 一旦 `RAISE` 就换成自己的错误 JSON，拿不回信封；想两者兼得就得加网关 |
| 路由 | `GET /purchase-order` | `POST /rpc/purchase_order_list` | PostgREST 的 RPC 固定挂在 `/rest/v1/rpc/` 下 |
| 认证 | cookie `ACCESS_TOKEN` + 令牌表 | Supabase JWT（`Authorization: Bearer`） | GoTrue 负责签发/刷新/撤销，自己维护令牌表是重复劳动 |

如果团队一定要“4xx + 信封”和“真 REST 路径”，那就上方案 B：一个 200 行的 Edge Function
做反向代理，`fetch` 转发到 PostgREST，把结果包进信封、把 `errors` 映射成状态码。
**成本是**：多一个部署单元、要自己透传 JWT、要处理流式/超时，且 RLS 之外又多了层权限逻辑。

## 其它兼容性问题（按踩坑概率排序）

1. **ID 策略**：ktorpure 大量用 `ILongDomain`（bigint 自增）。Supabase 建议
   `bigint generated always as identity` 或 `uuid`；若两个系统要共享数据，确定一种并写进规范，
   JSON 里统一输出字符串还是数字也要定死（JS 的 number 只有 53 位安全整数）。
2. **软删除 / recordStatus**：ktorpure 的 `RecordStatus.ACTIVE/DISABLED` 通常伴随“默认过滤”。
   Supabase 对应做法：加 `record_status` 列 + 视图或 RLS `using (record_status = 'A')`；
   注意**管理员要能看到停用记录**，RLS 里要按角色分支。
3. **乐观锁 / 审计**：ktorpure 的 DTO 一般带 `createdAt/updatedAt/createdBy/updatedBy`。
   建议统一约定：数据库列 snake_case、触发器维护 `updated_at`/`updated_by`，RPC 输出 camelCase；
   需要乐观锁就加 `version int` + `where version = ...`。
4. **批量写语义**：ktorpure 是“一个请求一组 DTO”。我们的 RPC 也是**全成或全败**（一个事务），
   但 `update` 里被 RLS 过滤掉的行不会报错 —— 要区分“没权限”和“没变化”，
   就显式 `select count(*)` 对比 DTO 数量，并在 `errors` 里给出 `PARTIAL_UPDATE`。
5. **排序注入**：`sortedBy` 是字符串，必须白名单（示例）或映射表，禁止直接拼列名。
6. **大小写**：Kotlin 序列化默认 camelCase，Postgres 列是 snake_case。**所有 jsonb key 手工起别名**，
   不要依赖前端转换，否则两个系统对接时字段名会对不上。
7. **错误码**：ktorpure 的 `ErrorMessage` 是枚举 + properties。Supabase 建议建 `error_message`
   表（code, message, description）+ 迁移维护，RPC 里 `api_error('CODE', ...)`，前端按 code 本地化。
8. **null 语义**：ktorpure 的 `DataResponse.data` 空时是 `[]` 而不是 `null`；`meta.paging` 可为 null。
   前端要按“数组恒存在”写，别写 `data?.map`。
9. **时间**：统一 `timestamptz` + ISO 8601 字符串；不要输出 date 对象。
10. **分页上限**：PostgREST 自身默认 `max_rows=1000`（`config.jsonc` 可改），RPC 里也要自己限 100，
    否则一个大 pageSize 会拖垮库。
11. **动作接口**：ktorpure 的 `approve/reject/active/cancel` 默认带 `CommitDto`（备注/意见）。
    RPC 签名保留 `p_commit jsonb`，不要简化为无参。
12. **confirmations 交互**：ktorpure 有“需要二次确认”的返回。Supabase 里没有天然对应，
    建议保留字段但由 RPC 显式填充；不要假装没有。
13. **summarize/export**：`GET /{path}/summarize` 在 PostgREST 里没有等价物，单独写 RPC；
    导出建议用 Edge Function 流式生成（或 `pg_dump` 后由对象存储分发）。

## 开发体验：怎么保持“简洁友好”

1. **一个领域一个 SQL 文件**，五个函数套模板（见 `examples/envelope_rpc.sql`，约 40 行/领域）。
2. **helper 只写一次**：`api_envelope / api_error / api_paging` 放基础迁移。
3. **前端统一入口**：`supabase gen types` 只给到 `Json`，所以在 `src/lib/api.ts` 里包一层

```ts
export type ApiResponse<T> = {
  errors: { code: string; message: string; reason?: string | null }[]
  confirmations: unknown[]
  warnings: unknown[]
  data: T[]
  meta: { paging: { pageCount: number; itemCount: number; pageIndex: number; pageSize: number } | null }
  extraData: Record<string, unknown>
}

// 调 RPC + 解信封 + 把 errors 变成异常，业务代码只拿到 data
export async function apiCall<T>(fn: string, params: Record<string, unknown>): Promise<ApiResponse<T>>
```

4. **测试不用起服务**：`npm run test:db`（PGlite）直接跑迁移 + 调 RPC 断言信封；本文件的例子就是这么验证的。
5. **CI 校验**：迁移只能新增；`db lint` + `test:db` + 前端 `tsc -b` 三件套。

## 落地顺序建议

| 阶段 | 内容 |
| --- | --- |
| P0 | `api_envelope/api_error/api_paging` + 一个领域的五个 RPC + `lookup_item`/`lookup()`；前端 `apiCall` 适配层 |
| P1 | 把现有 demo 的 PostgREST 直连逐步换成 RPC；补 `error_message` 表；批量更新加 `PARTIAL_UPDATE` |
| P2 | 若确需真路径/4xx 信封：加一层 Edge Function 网关，RPC 保持不变（网关只做包装） |

> 现状提醒：这个 demo 的前端仍是“直连 PostgREST”的写法（`src/features/purchase-orders/api.ts`）。
> 切到信封方案时，前端只需把该文件换成 `apiCall` 调用，组件层不动。

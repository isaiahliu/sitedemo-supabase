/**
 * 数据库行为测试 —— 不需要 Docker。
 *
 * 用 PGlite（WASM 版 Postgres）起一个内存库，先铺一层最小的 Supabase 桩
 * （auth schema、auth.uid()、anon/authenticated 角色），然后按顺序执行
 * supabase/migrations/*.sql 与 seed.sql，最后用 set role + JWT claim 模拟
 * 三组调用方：单据所有者、另一个普通用户、manager，验证 RLS 与业务触发器。
 *
 * 用途：在没有 Docker / 没有 Supabase CLI 的环境里也能验证迁移脚本的语义，
 * 改完 SQL 跑一次 `npm run test:db` 即可。
 */

import { PGlite } from '@electric-sql/pglite'
import { readFileSync, readdirSync } from 'node:fs'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'

// tests/ 的上一级就是项目根，supabase 目录在它下面
const base = fileURLToPath(new URL('../supabase', import.meta.url))
const migrations = readdirSync(join(base, 'migrations'))
  .filter((f) => f.endsWith('.sql'))
  .sort()
  .map((f) => readFileSync(join(base, 'migrations', f), 'utf8'))

const db = new PGlite()

let pass = 0
let fail = 0
function check(name, condition, detail = '') {
  if (condition) {
    pass += 1
    console.log('PASS', name)
  } else {
    fail += 1
    console.log('FAIL', name, detail)
  }
}
async function expectError(name, fn, needle) {
  try {
    await fn()
    check(name, false, 'expected an error but the statement succeeded')
  } catch (error) {
    const message = String(error.message)
    check(name, needle ? message.includes(needle) : true, 'unexpected message: ' + message)
  }
}

await db.exec(`
  create role anon nologin noinherit;
  create role authenticated nologin noinherit;
  create role service_role nologin noinherit bypassrls;

  create schema auth;
  create schema extensions;

  create table auth.users (
    instance_id uuid, id uuid primary key, aud text, role text, email text,
    encrypted_password text, email_confirmed_at timestamptz,
    raw_app_meta_data jsonb, raw_user_meta_data jsonb,
    created_at timestamptz, updated_at timestamptz,
    confirmation_token text, recovery_token text,
    email_change_token_new text, email_change text
  );
  create table auth.identities (
    id uuid primary key,
    user_id uuid not null references auth.users (id) on delete cascade,
    provider_id text, identity_data jsonb, provider text,
    last_sign_in_at timestamptz, created_at timestamptz, updated_at timestamptz
  );

  create function auth.uid() returns uuid language sql stable as $fn$
    select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid
  $fn$;

  grant usage on schema auth to anon, authenticated;

  create function extensions.gen_salt(text) returns text language sql as $$ select 'stub-salt' $$;
  create function extensions.crypt(text, text) returns text language sql as $$ select 'stub-hash' $$;
`)
console.log('bootstrap ok')

for (const sql of migrations) {
  await db.exec(sql)
}
console.log('migrations applied:', migrations.length)

let seedSql = readFileSync(join(base, 'seed.sql'), 'utf8')
await db.exec(seedSql)
let seeded = await db.query('select count(*)::int as n from public.purchase_orders')
if (seeded.rows[0].n === 0) {
  console.log('seed skipped inside DO block, retrying without exception handler to expose the error')
  const stripped = seedSql.replace(/exception[\s\S]*?\nend\n\$\$;/, '\nend\n$$;')
  try {
    await db.exec(stripped)
  } catch (error) {
    console.log('SEED ERROR:', error.message)
  }
  seeded = await db.query('select count(*)::int as n from public.purchase_orders')
}

check('seed: 4 sample purchase orders', seeded.rows[0].n === 4, 'got ' + seeded.rows[0].n)

const demo = (await db.query("select id from public.profiles where email = 'demo@sitedemo.dev'")).rows[0]
check('seed: profile created by auth trigger', Boolean(demo))

const totals = await db.query(`
  select po.po_number, po.status, po.total_amount, po.item_count,
         (select count(*)::int from public.purchase_order_items i where i.purchase_order_id = po.id) as lines
    from public.purchase_orders po order by po.po_number
`)
check('seed: totals backfilled from line items',
  totals.rows.every((r) => Number(r.total_amount) > 0 && r.item_count === r.lines))
check('seed: PO numbers follow PO-YYYYMM-####',
  totals.rows.every((r) => /^PO-\d{6}-\d{4}$/.test(r.po_number)), JSON.stringify(totals.rows.map((r) => r.po_number)))
check('seed: statuses cover the workflow',
  new Set(totals.rows.map((r) => r.status)).size === 4, JSON.stringify(totals.rows.map((r) => r.status)))

const lineCheck = await db.query('select quantity, unit_price, line_total from public.purchase_order_items limit 1')
const row0 = lineCheck.rows[0]
check('line_total is a generated column',
  Number(row0.line_total) === Math.round(Number(row0.quantity) * Number(row0.unit_price) * 100) / 100)

await db.exec('set role authenticated')
await db.query("select set_config('request.jwt.claim.sub', $1, false)", [demo.id])

const aList = await db.query('select count(*)::int as n from public.purchase_orders')
check('RLS: owner sees the 4 seeded orders', aList.rows[0].n === 4, 'got ' + aList.rows[0].n)

const created = await db.query(`
  select public.save_purchase_order(
      null,
      '{"supplier":"Test Supplier","currency":"USD","order_date":"2026-12-01","expected_date":"2026-12-20","notes":"rpc create"}'::jsonb,
      '[{"description":"Widget A","quantity":2,"unit_price":10.5},{"description":"Widget B","quantity":3,"unit_price":1.25}]'::jsonb
   ) as id
`)
const newId = created.rows[0].id
check('RPC: creates an order and returns its id', typeof newId === 'string' && newId.length === 36)

const newOrder = await db.query('select * from public.purchase_orders where id = $1', [newId])
check('RPC: new order is a draft with generated number',
  newOrder.rows[0].status === 'draft' && /^PO-\d{6}-\d{4}$/.test(newOrder.rows[0].po_number))
check('RPC: totals computed by trigger', Number(newOrder.rows[0].total_amount) === 24.75,
  'total=' + newOrder.rows[0].total_amount)
check('RPC: created_by set from JWT', newOrder.rows[0].created_by === demo.id)

const items = await db.query('select line_no from public.purchase_order_items where purchase_order_id = $1 order by line_no', [newId])
check('RPC: line numbers restart at 1..n', items.rows.map((r) => r.line_no).join(',') === '1,2')

await db.query(`
  select public.save_purchase_order($1, '{"supplier":"Test Supplier Ltd","currency":"USD","order_date":"2026-12-01"}'::jsonb,
     '[{"description":"Replaced line","quantity":1,"unit_price":99.99}]'::jsonb)
`, [newId])
const replaced = await db.query('select * from public.purchase_orders where id = $1', [newId])
const replacedItems = await db.query('select count(*)::int as n from public.purchase_order_items where purchase_order_id = $1', [newId])
check('RPC: update replaces items and recalculates total',
  Number(replaced.rows[0].total_amount) === 99.99 && replacedItems.rows[0].n === 1 &&
  replaced.rows[0].supplier === 'Test Supplier Ltd')

await db.query("update public.purchase_orders set status = 'submitted' where id = $1", [newId])
await expectError('lock: header edit after submit is rejected',
  () => db.query("update public.purchase_orders set supplier = 'Hacked' where id = $1", [newId]),
  '不可再修改')
const lockedItems = await db.query('update public.purchase_order_items set quantity = 5 where purchase_order_id = $1 returning id', [newId])
check('lock: line item update after submit is filtered by RLS', lockedItems.rows.length === 0)
await expectError('lock: RPC save on a submitted order is rejected',
  () => db.query("select public.save_purchase_order($1, '{\"supplier\":\"Changed\"}'::jsonb, '[]'::jsonb)", [newId]),
  '不可再修改')
await expectError('state machine: draft -> received is rejected',
  () => db.query("update public.purchase_orders set status = 'received' where id = $1", [newId]),
  '不允许')
await db.query("update public.purchase_orders set status = 'approved' where id = $1", [newId])

const emptyDraft = await db.query(
  `select public.save_purchase_order(null, '{"supplier":"Empty Co","currency":"USD"}'::jsonb, '[]'::jsonb) as id`,
)
await expectError('state machine: empty order cannot be submitted',
  () => db.query("update public.purchase_orders set status = 'submitted' where id = $1", [emptyDraft.rows[0].id]),
  '没有明细')

await expectError('RLS: cannot create an order on behalf of somebody else',
  () => db.query("insert into public.purchase_orders (supplier, created_by) values ('Forged', '00000000-0000-0000-0000-000000000001')"),
  'row-level security')

await db.query('delete from public.purchase_orders where id = $1', [emptyDraft.rows[0].id])
const afterDelete = await db.query('select count(*)::int as n from public.purchase_orders where id = $1', [emptyDraft.rows[0].id])
check('cascade: deleting a draft works even with the item guard trigger', afterDelete.rows[0].n === 0)

const lockedDelete = await db.query('delete from public.purchase_orders where id = $1 returning id', [newId])
check('RLS: approved order cannot be deleted', lockedDelete.rows.length === 0)
const stillThere = await db.query('select count(*)::int as n from public.purchase_orders where id = $1', [newId])
check('RLS: the approved order still exists after the blocked delete', stillThere.rows[0].n === 1)

const stats = await db.query('select * from public.purchase_order_stats()')
const statTotal = stats.rows.reduce((sum, r) => sum + Number(r.order_count), 0)
check('stats RPC: aggregation matches visible rows', statTotal === 5, 'rows=' + statTotal)

const userB = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
await db.exec('reset role')
await db.query(
  `insert into auth.users (instance_id, id, aud, role, email, email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
     values ('00000000-0000-0000-0000-000000000000', $1, 'authenticated', 'authenticated', 'b@example.com', now(), '{}'::jsonb, '{"full_name":"User B"}'::jsonb, now(), now())`,
  [userB],
)
await db.exec('set role authenticated')
await db.query("select set_config('request.jwt.claim.sub', $1, false)", [userB])

const bList = await db.query('select count(*)::int as n from public.purchase_orders')
check('RLS: a second user sees nothing', bList.rows[0].n === 0, 'got ' + bList.rows[0].n)
const bItems = await db.query('select count(*)::int as n from public.purchase_order_items')
check('RLS: line items inherit the parent policy', bItems.rows[0].n === 0, 'got ' + bItems.rows[0].n)
const bById = await db.query('select * from public.purchase_orders where id = $1', [newId])
check('RLS: cannot read another users order by id', bById.rows.length === 0)

await db.exec('reset role')
await db.query("update public.profiles set role = 'manager' where id = $1", [userB])
await db.exec('set role authenticated')
await db.query("select set_config('request.jwt.claim.sub', $1, false)", [userB])
const managerView = await db.query('select count(*)::int as n from public.purchase_orders')
check('RLS: manager can read all orders', managerView.rows[0].n === 5, 'got ' + managerView.rows[0].n)

await db.exec('reset role')
await db.exec('set role anon')
await expectError('grants: anon cannot read purchase_orders',
  () => db.query('select * from public.purchase_orders'),
  'permission denied')

await db.exec('reset role')
console.log('')
console.log('RESULT: ' + pass + ' passed, ' + fail + ' failed')
process.exit(fail === 0 ? 0 : 1)

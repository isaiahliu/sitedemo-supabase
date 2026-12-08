-- =============================================================================
-- 20261208120000_init_schema.sql
-- Sitedemo procurement demo · core schema
--
-- 约定（Supabase 最佳实践）：
--   * 所有对象显式属于 public / auth 之外的自定义类型放在 public
--   * 每个函数都固定 search_path，避免 search_path 注入
--   * 时间戳统一 timestamptz，金额统一 numeric(14,2)
--   * 业务校验尽量下沉到数据库（约束 + 触发器），API 层不重复实现
-- =============================================================================

-- gen_random_uuid() 在 PG13+ 内置于 pg_catalog，无需 pgcrypto。

-- -----------------------------------------------------------------------------
-- 枚举
-- -----------------------------------------------------------------------------
create type public.po_status as enum (
  'draft',      -- 草稿，可编辑
  'submitted',  -- 已提交，等待审批
  'approved',   -- 已审批，等待收货
  'received',   -- 已收货，终态
  'cancelled'   -- 已取消，终态
);

comment on type public.po_status is '采购单状态机：draft -> submitted -> approved -> received，任意非终态可 cancelled';

-- 采购单编号序列（与人可读编号解耦，便于按年份重排）
create sequence public.purchase_order_number_seq
  as bigint
  start with 1001
  increment by 1
  no cycle;

-- -----------------------------------------------------------------------------
-- 通用触发器：维护 updated_at
-- -----------------------------------------------------------------------------
create function public.set_updated_at()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

comment on function public.set_updated_at() is 'BEFORE UPDATE 通用触发器，刷新 updated_at';

-- -----------------------------------------------------------------------------
-- profiles：auth.users 的业务镜像
--   Supabase 不允许客户端直接读写 auth schema，所以用户资料一律投射到这里。
-- -----------------------------------------------------------------------------
create table public.profiles (
  id          uuid primary key references auth.users (id) on delete cascade,
  email       text,
  full_name   text,
  role        text not null default 'buyer' check (role in ('buyer', 'manager', 'admin')),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

comment on table public.profiles is '用户资料（auth.users 的业务镜像），由 on_auth_user_created 触发器自动创建';

create trigger profiles_set_updated_at
  before update on public.profiles
  for each row execute function public.set_updated_at();

-- 新用户注册后自动建档。security definer 让触发器可以写 public.profiles，
-- search_path 固定为空，避免被劫持。
create function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.profiles (id, email, full_name)
  values (
    new.id,
    new.email,
    coalesce(
      nullif(new.raw_user_meta_data ->> 'full_name', ''),
      nullif(split_part(coalesce(new.email, ''), '@', 1), ''),
      'New user'
    )
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

comment on function public.handle_new_user() is 'auth.users 插入后自动创建 public.profiles 记录';

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- -----------------------------------------------------------------------------
-- purchase_orders：采购单头
-- -----------------------------------------------------------------------------
create table public.purchase_orders (
  id            uuid primary key default gen_random_uuid(),
  po_number     text not null unique,
  supplier      text not null check (char_length(btrim(supplier)) between 1 and 120),
  status        public.po_status not null default 'draft',
  currency      text not null default 'USD' check (currency ~ '^[A-Z]{3}$'),
  order_date    date not null default current_date,
  expected_date date,
  notes         text check (notes is null or char_length(notes) <= 2000),
  -- total_amount / item_count 由明细触发器回写，客户端不可信
  total_amount  numeric(14, 2) not null default 0 check (total_amount >= 0),
  item_count    integer not null default 0 check (item_count >= 0),
  created_by    uuid not null default auth.uid() references public.profiles (id) on delete cascade,
  updated_by    uuid references public.profiles (id) on delete set null,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  constraint purchase_orders_expected_after_order
    check (expected_date is null or expected_date >= order_date)
);

comment on table public.purchase_orders is '采购单头；明细金额由 purchase_order_items 触发器汇总';

create index purchase_orders_owner_created_idx
  on public.purchase_orders (created_by, created_at desc);
create index purchase_orders_status_idx
  on public.purchase_orders (status);
create index purchase_orders_supplier_idx
  on public.purchase_orders (lower(supplier));

create trigger purchase_orders_set_updated_at
  before update on public.purchase_orders
  for each row execute function public.set_updated_at();

-- 编号：PO-YYYYMM-1001，由序列生成，客户端不传
create function public.assign_purchase_order_number()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.po_number is null or btrim(new.po_number) = '' then
    new.po_number :=
      'PO-' ||
      to_char(coalesce(new.order_date, current_date), 'YYYYMM') ||
      '-' ||
      lpad(nextval('public.purchase_order_number_seq')::text, 4, '0');
  end if;
  new.po_number := upper(btrim(new.po_number));
  return new;
end;
$$;

create trigger purchase_orders_assign_number
  before insert on public.purchase_orders
  for each row execute function public.assign_purchase_order_number();

-- 状态机 + 非草稿禁止改内容
create function public.guard_purchase_order_update()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
begin
  -- 审计字段由服务端决定
  if v_uid is not null then
    new.updated_by := v_uid;
  end if;

  if new.status is distinct from old.status then
    if not (
         (old.status = 'draft'     and new.status in ('submitted', 'cancelled'))
      or (old.status = 'submitted' and new.status in ('approved', 'cancelled'))
      or (old.status = 'approved'  and new.status in ('received', 'cancelled'))
    ) then
      raise exception '采购单状态不允许从 % 变更为 %', old.status, new.status
        using errcode = 'check_violation';
    end if;

    if new.status = 'submitted' and coalesce(new.item_count, 0) = 0 then
      raise exception '采购单没有明细，不能提交'
        using errcode = 'check_violation';
    end if;
  end if;

  if old.status <> 'draft' then
    if new.supplier      is distinct from old.supplier
    or new.currency      is distinct from old.currency
    or new.order_date    is distinct from old.order_date
    or new.expected_date is distinct from old.expected_date
    or new.notes         is distinct from old.notes
    or new.po_number     is distinct from old.po_number then
      raise exception '采购单 % 已离开草稿状态（%），内容不可再修改', old.po_number, old.status
        using errcode = 'check_violation';
    end if;
  end if;

  return new;
end;
$$;

create trigger purchase_orders_guard_update
  before update on public.purchase_orders
  for each row execute function public.guard_purchase_order_update();

-- -----------------------------------------------------------------------------
-- purchase_order_items：采购单明细
-- -----------------------------------------------------------------------------
create table public.purchase_order_items (
  id                uuid primary key default gen_random_uuid(),
  purchase_order_id uuid not null references public.purchase_orders (id) on delete cascade,
  line_no           integer not null check (line_no > 0),
  description       text not null check (char_length(btrim(description)) between 1 and 500),
  quantity          numeric(12, 3) not null check (quantity > 0),
  unit_price        numeric(14, 2) not null check (unit_price >= 0),
  -- 生成列：数据库自己算行金额，客户端无法伪造
  line_total        numeric(16, 2) generated always as (round(quantity * unit_price, 2)) stored,
  created_at        timestamptz not null default now(),
  updated_at        timestamptz not null default now(),
  constraint purchase_order_items_line_unique unique (purchase_order_id, line_no)
);

comment on table public.purchase_order_items is '采购单明细；line_total 为生成列，父单金额由触发器汇总';

create index purchase_order_items_order_idx
  on public.purchase_order_items (purchase_order_id, line_no);

create trigger purchase_order_items_set_updated_at
  before update on public.purchase_order_items
  for each row execute function public.set_updated_at();

-- 非草稿锁定明细
create function public.guard_purchase_order_items()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_order_id uuid;
  v_status   public.po_status;
begin
  -- DELETE 时只有 OLD 可用，INSERT/UPDATE 时只有 NEW 可用；直接 coalesce 会碰到未赋值的 record
  if tg_op = 'DELETE' then
    v_order_id := old.purchase_order_id;
  else
    v_order_id := new.purchase_order_id;
  end if;

  select po.status into v_status
    from public.purchase_orders po
   where po.id = v_order_id;

  if v_status is null then
    -- 父单已经被删掉：这是 ON DELETE CASCADE 的级联路径，必须放行，否则删单会被自己拦住
    if tg_op = 'DELETE' then
      return old;
    end if;
    raise exception '采购单 % 不存在', v_order_id
      using errcode = 'foreign_key_violation';
  end if;

  if v_status <> 'draft' then
    raise exception '采购单已离开草稿状态（%），明细不可再修改', v_status
      using errcode = 'check_violation';
  end if;

  if tg_op = 'DELETE' then
    return old;
  end if;
  return new;
end;
$$;

create trigger purchase_order_items_guard
  before insert or update or delete on public.purchase_order_items
  for each row execute function public.guard_purchase_order_items();

-- 明细变化后回写头表的 total_amount / item_count
create function public.refresh_purchase_order_totals()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_order_id uuid;
begin
  if tg_op = 'DELETE' then
    v_order_id := old.purchase_order_id;
  else
    v_order_id := new.purchase_order_id;
  end if;

  update public.purchase_orders po
     set total_amount = agg.total_amount,
         item_count   = agg.item_count
    from (
      select coalesce(sum(i.line_total), 0)::numeric(14, 2) as total_amount,
             count(*)::integer                             as item_count
        from public.purchase_order_items i
       where i.purchase_order_id = v_order_id
    ) agg
   where po.id = v_order_id;

  return null;
end;
$$;

create trigger purchase_order_items_refresh_totals
  after insert or update or delete on public.purchase_order_items
  for each row execute function public.refresh_purchase_order_totals();

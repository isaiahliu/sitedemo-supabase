-- =============================================================================
-- 20261208120100_auth_and_rls.sql
-- 行级安全（RLS）：所有访问都从已登录用户的 JWT 判定，前端永远拿不到 service_role
-- =============================================================================

-- 便捷函数：当前用户是否 manager/admin。
-- security definer + 固定 search_path，避免 profiles 的 RLS 造成递归。
create function public.is_manager()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(
    (select p.role in ('manager', 'admin') from public.profiles p where p.id = auth.uid()),
    false
  );
$$;

comment on function public.is_manager() is '当前登录用户是否 manager/admin；用于采购单的跨用户只读权限';

-- -----------------------------------------------------------------------------
-- 开启 RLS（Supabase 默认策略是拒绝，必须显式放行）
-- -----------------------------------------------------------------------------
alter table public.profiles            enable row level security;
alter table public.purchase_orders     enable row level security;
alter table public.purchase_order_items enable row level security;

-- -----------------------------------------------------------------------------
-- profiles
-- -----------------------------------------------------------------------------
create policy "profiles: 登录用户可读全部资料"
  on public.profiles
  for select
  to authenticated
  using (true);

create policy "profiles: 只能改自己的资料"
  on public.profiles
  for update
  to authenticated
  using ((select auth.uid()) = id)
  with check ((select auth.uid()) = id);

create policy "profiles: 只能补建自己的资料"
  on public.profiles
  for insert
  to authenticated
  with check ((select auth.uid()) = id);

-- 备注：正常路径由 handle_new_user() 以 definer 身份建档，上面的 insert 策略只是兜底。

-- -----------------------------------------------------------------------------
-- purchase_orders
-- -----------------------------------------------------------------------------
create policy "purchase_orders: 本人或管理者可读"
  on public.purchase_orders
  for select
  to authenticated
  using (created_by = (select auth.uid()) or (select public.is_manager()));

create policy "purchase_orders: 只能以自己的身份创建"
  on public.purchase_orders
  for insert
  to authenticated
  with check (created_by = (select auth.uid()));

create policy "purchase_orders: 本人可更新"
  on public.purchase_orders
  for update
  to authenticated
  using (created_by = (select auth.uid()))
  with check (created_by = (select auth.uid()));

create policy "purchase_orders: 本人可删除草稿"
  on public.purchase_orders
  for delete
  to authenticated
  using (created_by = (select auth.uid()) and status = 'draft');

-- -----------------------------------------------------------------------------
-- purchase_order_items：权限继承自父单
--   策略里的 exists 子查询本身也受 purchase_orders 的 RLS 约束，
--   所以「能读到哪些明细」与「能读到哪些头」自动保持一致。
-- -----------------------------------------------------------------------------
create policy "purchase_order_items: 可见父单即可读"
  on public.purchase_order_items
  for select
  to authenticated
  using (
    exists (
      select 1 from public.purchase_orders po where po.id = purchase_order_id
    )
  );

create policy "purchase_order_items: 只能给本人草稿加明细"
  on public.purchase_order_items
  for insert
  to authenticated
  with check (
    exists (
      select 1
        from public.purchase_orders po
       where po.id = purchase_order_id
         and po.created_by = (select auth.uid())
         and po.status = 'draft'
    )
  );

create policy "purchase_order_items: 只能改本人草稿的明细"
  on public.purchase_order_items
  for update
  to authenticated
  using (
    exists (
      select 1
        from public.purchase_orders po
       where po.id = purchase_order_id
         and po.created_by = (select auth.uid())
         and po.status = 'draft'
    )
  )
  with check (
    exists (
      select 1
        from public.purchase_orders po
       where po.id = purchase_order_id
         and po.created_by = (select auth.uid())
         and po.status = 'draft'
    )
  );

create policy "purchase_order_items: 只能删本人草稿的明细"
  on public.purchase_order_items
  for delete
  to authenticated
  using (
    exists (
      select 1
        from public.purchase_orders po
       where po.id = purchase_order_id
         and po.created_by = (select auth.uid())
         and po.status = 'draft'
    )
  );

-- -----------------------------------------------------------------------------
-- 权限（GRANT）
--   RLS 负责「哪些行」，GRANT 负责「哪些表」。两者缺一不可。
--   anon 一律不给：匿名用户只能走 Auth 接口，碰不到业务表。
-- -----------------------------------------------------------------------------
revoke all on table public.profiles, public.purchase_orders, public.purchase_order_items from anon;
revoke all on sequence public.purchase_order_number_seq from anon;

grant usage on schema public to authenticated;

grant select, update, insert on table public.profiles to authenticated;
grant select, insert, update, delete on table public.purchase_orders to authenticated;
grant select, insert, update, delete on table public.purchase_order_items to authenticated;
grant usage, select on sequence public.purchase_order_number_seq to authenticated;

revoke execute on function public.is_manager() from public, anon;
grant execute on function public.is_manager() to authenticated;

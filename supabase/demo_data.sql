-- =============================================================================
-- demo_data.sql —— 给「已存在的账号」灌入 4 张示例采购单（云端 / 生产用）
--
-- 为什么需要它：seed.sql 只在本地 `supabase db reset` 时执行，`db push` 永远不会
-- 把 seed 推到云端。所以云端项目里没有 demo@sitedemo.dev，也没有示例单据。
--
-- 用法：
--   1. Dashboard → Authentication → Users → Add user
--      email: demo@sitedemo.dev  password: 自定义（建议至少 12 位）
--      勾选 "Auto Confirm User"，这样不用走邮箱确认
--   2. 把下面 v_email 改成该账号（默认就是 demo@sitedemo.dev）
--   3. SQL Editor 里整段执行
--
-- 幂等：该账号已有采购单时直接跳过，不会重复插入。
-- =============================================================================
do $$
declare
  v_email   constant text := 'demo@sitedemo.dev';
  v_user_id uuid;
  v_po      uuid;
begin
  select p.id into v_user_id from public.profiles p where p.email = v_email;

  if v_user_id is null then
    raise exception '找不到用户 %：请先在 Authentication → Users 里创建（勾选 auto confirm），触发器会自动建 profiles 行', v_email;
  end if;

  if exists (select 1 from public.purchase_orders po where po.created_by = v_user_id) then
    raise notice '用户 % 已有采购单，跳过', v_email;
    return;
  end if;

  -- 1) 已审批的电子物料单
  insert into public.purchase_orders (supplier, currency, order_date, expected_date, notes, created_by, updated_by)
  values ('Shenzhen Aurora Electronics Co., Ltd.', 'USD', current_date - 14, current_date + 3,
          'Q1 补货，走海运整柜。', v_user_id, v_user_id)
  returning id into v_po;

  insert into public.purchase_order_items (purchase_order_id, line_no, description, quantity, unit_price)
  values (v_po, 1, 'USB-C 65W GaN charger', 500, 12.40),
         (v_po, 2, 'Braided USB-C cable 2m', 1200, 1.85),
         (v_po, 3, 'Retail packaging insert', 500, 0.32);

  -- 状态只能逐级流转：draft -> submitted -> approved
  update public.purchase_orders set status = 'submitted' where id = v_po;
  update public.purchase_orders set status = 'approved'  where id = v_po;

  -- 2) 待审批的办公用品单
  insert into public.purchase_orders (supplier, currency, order_date, expected_date, notes, created_by, updated_by)
  values ('Northwind Office Supply', 'EUR', current_date - 3, current_date + 10,
          'Berlin 办公室季度采购。', v_user_id, v_user_id)
  returning id into v_po;

  insert into public.purchase_order_items (purchase_order_id, line_no, description, quantity, unit_price)
  values (v_po, 1, 'Ergonomic mesh chair', 6, 189.00),
         (v_po, 2, 'Height-adjustable desk 140cm', 4, 349.50);

  update public.purchase_orders set status = 'submitted' where id = v_po;

  -- 3) 草稿（演示“可编辑”状态）
  insert into public.purchase_orders (supplier, currency, order_date, expected_date, notes, created_by, updated_by)
  values ('Pacific Freight Lines', 'USD', current_date, null,
          '草稿：报价还在确认中。', v_user_id, v_user_id)
  returning id into v_po;

  insert into public.purchase_order_items (purchase_order_id, line_no, description, quantity, unit_price)
  values (v_po, 1, '40HQ container slot · Shanghai -> Rotterdam', 1, 2450.00);

  -- 4) 已收货（终态）
  insert into public.purchase_orders (supplier, currency, order_date, expected_date, notes, created_by, updated_by)
  values ('Atlas Packaging GmbH', 'EUR', current_date - 30, current_date - 12,
          '已收货并入库。', v_user_id, v_user_id)
  returning id into v_po;

  insert into public.purchase_order_items (purchase_order_id, line_no, description, quantity, unit_price)
  values (v_po, 1, 'Corrugated carton 40x30x25cm', 2000, 1.15),
         (v_po, 2, 'Kraft paper tape 50mm', 300, 0.68);

  update public.purchase_orders set status = 'submitted' where id = v_po;
  update public.purchase_orders set status = 'approved'  where id = v_po;
  update public.purchase_orders set status = 'received'  where id = v_po;

  raise notice '已为用户 % 创建 4 张示例采购单', v_email;
end
$$;

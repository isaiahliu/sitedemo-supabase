-- =============================================================================
-- seed.sql — 仅用于本地开发（supabase db reset 会执行）
--
-- 建一个可登录的演示账号 + 几张示例采购单：
--   email    : demo@sitedemo.dev
--   password : demo1234!
--
-- 线上项目不会执行 seed。生产环境的第一个用户请直接在前端注册。
-- 如果本机 GoTrue 版本对 auth.users 的列有额外要求导致插入失败，
-- 这里会被 exception 块吞掉（只打印 notice），不影响 db reset，注册后手动建单即可。
-- =============================================================================
do $$
declare
  v_user_id constant uuid := 'd0d4c4e0-1f0a-4c1b-9a5a-5b5f6f0d0c01';
  v_po uuid;
begin
  insert into auth.users (
    instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
    raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
    confirmation_token, recovery_token, email_change_token_new, email_change
  )
  values (
    '00000000-0000-0000-0000-000000000000',
    v_user_id,
    'authenticated',
    'authenticated',
    'demo@sitedemo.dev',
    extensions.crypt('demo1234!', extensions.gen_salt('bf')),
    now(),
    '{"provider":"email","providers":["email"]}'::jsonb,
    '{"full_name":"Demo Buyer"}'::jsonb,
    now(), now(), '', '', '', ''
  )
  on conflict (id) do nothing;

  -- 新版 GoTrue 需要 identities 才能用密码登录
  insert into auth.identities (
    id, user_id, provider_id, identity_data, provider, last_sign_in_at, created_at, updated_at
  )
  values (
    'd0d4c4e0-1f0a-4c1b-9a5a-5b5f6f0d0c02',
    v_user_id,
    v_user_id::text,
    jsonb_build_object('sub', v_user_id::text, 'email', 'demo@sitedemo.dev'),
    'email', now(), now(), now()
  )
  on conflict do nothing;

  -- 1) 已审批的电子物料单
  insert into public.purchase_orders (supplier, currency, order_date, expected_date, notes, created_by, updated_by)
  values ('Shenzhen Aurora Electronics Co., Ltd.', 'USD', current_date - 14, current_date + 3,
          'Q1 补货，走海运整柜。', v_user_id, v_user_id)
  returning id into v_po;

  insert into public.purchase_order_items (purchase_order_id, line_no, description, quantity, unit_price)
  values (v_po, 1, 'USB-C 65W GaN charger', 500, 12.40),
         (v_po, 2, 'Braided USB-C cable 2m', 1200, 1.85),
         (v_po, 3, 'Retail packaging insert', 500, 0.32);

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

  -- 3) 草稿：还没填完
  insert into public.purchase_orders (supplier, currency, order_date, expected_date, notes, created_by, updated_by)
  values ('Pacific Freight Lines', 'USD', current_date, null,
          '草稿：报价还在确认中。', v_user_id, v_user_id)
  returning id into v_po;

  insert into public.purchase_order_items (purchase_order_id, line_no, description, quantity, unit_price)
  values (v_po, 1, '40HQ container slot · Shanghai -> Rotterdam', 1, 2450.00);

  -- 4) 已收货：走完整个状态机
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
exception
  when others then
    raise notice 'seed 跳过（%）：本地 Auth 表结构与预期不符，请直接在前端注册账号。', sqlerrm;
end
$$;

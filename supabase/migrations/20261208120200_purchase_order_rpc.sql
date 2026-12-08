-- =============================================================================
-- 20261208120200_purchase_order_rpc.sql
-- 写入路径统一走 RPC：一个事务内完成「头 + 明细全量替换」
-- =============================================================================

-- save_purchase_order：新建（p_id 为空）或整体保存一张采购单。
--   * 语言：plpgsql；security invoker —— RLS 照常生效，函数不拥有特权
--   * p_id 为空 -> 新建，强制 draft 状态
--   * p_id 有值 -> 更新头 + 全量替换明细（删除后按数组顺序重排 line_no）
--   * 明细为空数组时等于清空全部明细
create function public.save_purchase_order(
  p_id     uuid  default null,
  p_header jsonb default '{}'::jsonb,
  p_items  jsonb default '[]'::jsonb
)
returns uuid
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_id     uuid := p_id;
  v_item   jsonb;
  v_line   integer := 0;
  v_status public.po_status;
begin
  if p_header is null or jsonb_typeof(p_header) <> 'object' then
    raise exception 'p_header 必须是 JSON 对象' using errcode = 'invalid_parameter_value';
  end if;

  if p_items is null or jsonb_typeof(p_items) <> 'array' then
    raise exception 'p_items 必须是 JSON 数组' using errcode = 'invalid_parameter_value';
  end if;

  if nullif(btrim(coalesce(p_header ->> 'supplier', '')), '') is null then
    raise exception '供应商不能为空' using errcode = 'not_null_violation';
  end if;

  if v_id is null then
    -- 新建：状态与编号都由服务端决定
    insert into public.purchase_orders (
      supplier, status, currency, order_date, expected_date, notes, created_by, updated_by
    )
    values (
      btrim(p_header ->> 'supplier'),
      'draft',
      coalesce(nullif(p_header ->> 'currency', ''), 'USD'),
      coalesce(nullif(p_header ->> 'order_date', '')::date, current_date),
      nullif(p_header ->> 'expected_date', '')::date,
      nullif(btrim(coalesce(p_header ->> 'notes', '')), ''),
      auth.uid(),
      auth.uid()
    )
    returning id into v_id;
  else
    select po.status into v_status from public.purchase_orders po where po.id = v_id;

    if v_status is null then
      raise exception '采购单 % 不存在或无权访问', v_id using errcode = 'no_data_found';
    end if;

    update public.purchase_orders po
       set supplier      = btrim(p_header ->> 'supplier'),
           currency      = coalesce(nullif(p_header ->> 'currency', ''), po.currency),
           order_date    = coalesce(nullif(p_header ->> 'order_date', '')::date, po.order_date),
           expected_date = case
                             when p_header ? 'expected_date'
                               then nullif(p_header ->> 'expected_date', '')::date
                             else po.expected_date
                           end,
           notes         = case
                             when p_header ? 'notes'
                               then nullif(btrim(coalesce(p_header ->> 'notes', '')), '')
                             else po.notes
                           end
     where po.id = v_id;

    if not found then
      raise exception '采购单 % 不存在或无权修改', v_id using errcode = 'no_data_found';
    end if;

    -- 全量替换明细：触发器保证草稿才能改
    delete from public.purchase_order_items where purchase_order_id = v_id;
  end if;

  for v_item in select * from jsonb_array_elements(p_items)
  loop
    v_line := v_line + 1;

    if nullif(btrim(coalesce(v_item ->> 'description', '')), '') is null then
      raise exception '第 % 行缺少品名', v_line using errcode = 'not_null_violation';
    end if;

    insert into public.purchase_order_items (
      purchase_order_id, line_no, description, quantity, unit_price
    )
    values (
      v_id,
      v_line,
      btrim(v_item ->> 'description'),
      coalesce((v_item ->> 'quantity')::numeric, 0),
      coalesce((v_item ->> 'unit_price')::numeric, 0)
    );
  end loop;

  return v_id;
end;
$$;

comment on function public.save_purchase_order(uuid, jsonb, jsonb) is
  '原子保存采购单（头 + 明细）；security invoker，RLS 照常生效';

revoke execute on function public.save_purchase_order(uuid, jsonb, jsonb) from public, anon;
grant execute on function public.save_purchase_order(uuid, jsonb, jsonb) to authenticated;

-- -----------------------------------------------------------------------------
-- purchase_order_stats：按状态聚合，给工作台卡片用
--   security invoker -> 只统计当前用户可见的行
-- -----------------------------------------------------------------------------
create function public.purchase_order_stats()
returns table (
  status       public.po_status,
  order_count  bigint,
  total_amount numeric
)
language sql
stable
security invoker
set search_path = ''
as $$
  select po.status,
         count(*)::bigint                as order_count,
         coalesce(sum(po.total_amount), 0) as total_amount
    from public.purchase_orders po
   group by po.status;
$$;

comment on function public.purchase_order_stats() is '按状态汇总当前用户可见的采购单';

revoke execute on function public.purchase_order_stats() from public, anon;
grant execute on function public.purchase_order_stats() to authenticated;

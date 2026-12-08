-- =============================================================================
-- examples/envelope_rpc.sql
--
-- 把 ktorpure 的「ProcessController + DataResponse」约定映射到 Supabase 的参考实现。
-- 这个文件**不属于迁移**（不会随 db push 上线），是给你复制到新项目里的模板：
--   1. 复制 api_* 三个 helper 到自己的基础迁移
--   2. 每个实体照抄 purchase_order_* 五个函数，改列名/白名单即可
--   3. lookup 表 + 数据按需扩展
--
-- 与 ktorpure 保持一致的地方：
--   * 信封 { errors, confirmations, warnings, data, meta:{paging,sessionKeys}, extraData }
--   * data 永远是数组（getOne 也是长度 0/1 的数组）
--   * 搜索请求一次传完整对象：{ pageIndex, pageSize, sortedBy, quickSearch, pagingEnabled, id, excludeId }
--   * 批量写：create/update 收数组，delete 收 id 数组
--   * 分页：pageIndex 从 1 开始，pageSize 默认 20/上限 100
-- 与 ktorpure 不同（有意为之）：
--   * 业务错误用 HTTP 200 + errors[] 返回（PostgREST 无法在保持信封的同时改状态码）
--   * jsonb key 一律 camelCase，数据库列仍是 snake_case
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1. 信封 helper
-- -----------------------------------------------------------------------------
create or replace function public.api_envelope(
  p_data  jsonb default '[]'::jsonb,
  p_paging jsonb default null,
  p_extra jsonb default '{}'::jsonb
)
returns jsonb
language sql
immutable
set search_path = ''
as $$
  select jsonb_build_object(
    'errors', '[]'::jsonb,
    'confirmations', '[]'::jsonb,
    'warnings', '[]'::jsonb,
    'data', coalesce(p_data, '[]'::jsonb),
    'meta', jsonb_build_object(
      'paging', p_paging,
      'sessionKeys', '[]'::jsonb
    ),
    'extraData', coalesce(p_extra, '{}'::jsonb)
  );
$$;

comment on function public.api_envelope(jsonb, jsonb, jsonb) is
  'ktorpure DataResponse 的信封：data 永远是数组，meta.paging 为空时输出 null';

create or replace function public.api_error(
  p_code text,
  p_message text,
  p_reason text default null,
  p_parameters text[] default '{}'
)
returns jsonb
language sql
immutable
set search_path = ''
as $$
  select jsonb_build_object(
    'errors', jsonb_build_array(jsonb_build_object(
      'code', p_code,
      'message', p_message,
      'parameters', to_jsonb(coalesce(p_parameters, '{}'::text[])),
      'reason', p_reason
    )),
    'confirmations', '[]'::jsonb,
    'warnings', '[]'::jsonb,
    'data', '[]'::jsonb,
    'meta', jsonb_build_object('paging', null, 'sessionKeys', '[]'::jsonb),
    'extraData', '{}'::jsonb
  );
$$;

create or replace function public.api_paging(
  p_search jsonb,
  p_item_count bigint
)
returns jsonb
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_paging_enabled boolean := coalesce((p_search ->> 'pagingEnabled')::boolean, true);
  v_page_index integer := greatest(coalesce((p_search ->> 'pageIndex')::integer, 1), 1);
  v_page_size integer := least(greatest(coalesce((p_search ->> 'pageSize')::integer, 20), 1), 100);
  v_page_size_out integer;
begin
  if v_paging_enabled then
    v_page_size_out := v_page_size;
  else
    v_page_size_out := greatest(p_item_count::integer, 1);
  end if;

  return jsonb_build_object(
    'pageCount', case when v_paging_enabled then ceil(p_item_count::numeric / v_page_size_out)::integer else 1 end,
    'itemCount', p_item_count,
    'pageIndex', case when v_paging_enabled then v_page_index else 1 end,
    'pageSize', v_page_size_out
  );
end;
$$;

-- -----------------------------------------------------------------------------
-- 2. 读：list / get
-- -----------------------------------------------------------------------------
create or replace function public.purchase_order_list(p_search jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security invoker
set search_path = ''
as $$
declare
  v_page_index integer := greatest(coalesce((p_search ->> 'pageIndex')::integer, 1), 1);
  v_page_size integer := least(greatest(coalesce((p_search ->> 'pageSize')::integer, 20), 1), 100);
  v_paging_enabled boolean := coalesce((p_search ->> 'pagingEnabled')::boolean, true);
  v_quick text := nullif(btrim(coalesce(p_search ->> 'quickSearch', '')), '');
  v_sorted text := coalesce(p_search ->> 'sortedBy', 'createdAt_desc');
  v_order text;
  v_total bigint;
  v_rows jsonb;
begin
  -- sortedBy 只认识白名单字段，其余一律回落；这样字符串永远不会进 SQL
  v_order := case v_sorted
    when 'createdAt_asc'   then 'po.created_at asc'
    when 'createdAt_desc'  then 'po.created_at desc'
    when 'orderDate_asc'   then 'po.order_date asc'
    when 'orderDate_desc'  then 'po.order_date desc'
    when 'totalAmount_asc' then 'po.total_amount asc'
    when 'totalAmount_desc' then 'po.total_amount desc'
    when 'poNumber_asc'    then 'po.po_number asc'
    when 'poNumber_desc'   then 'po.po_number desc'
    else 'po.created_at desc'
  end;

  select count(*) into v_total
    from public.purchase_orders po
   where (v_quick is null
          or po.po_number ilike '%' || v_quick || '%'
          or po.supplier ilike '%' || v_quick || '%');

  -- 注意：这里不能用 format()，ILIKE 的 % 会被当成占位符；v_order 已过白名单，直接拼接是安全的
  execute
    'select coalesce(jsonb_agg(row_to_json(t)::jsonb), ''[]''::jsonb)
       from (
         select po.id,
                po.po_number    as "poNumber",
                po.supplier,
                po.status,
                po.currency,
                po.order_date   as "orderDate",
                po.expected_date as "expectedDate",
                po.notes,
                po.total_amount as "totalAmount",
                po.item_count   as "itemCount",
                po.created_by   as "createdBy",
                po.created_at   as "createdAt",
                po.updated_at   as "updatedAt"
           from public.purchase_orders po
          where ($1 is null
                 or po.po_number ilike ''%'' || $1 || ''%''
                 or po.supplier ilike ''%'' || $1 || ''%'')
          order by ' || v_order || '
          offset $2 limit $3
       ) t'
  into v_rows
  using v_quick,
        case when v_paging_enabled then (v_page_index - 1) * v_page_size else 0 end,
        case when v_paging_enabled then v_page_size else greatest(v_total, 1) end;

  return public.api_envelope(v_rows, public.api_paging(p_search, v_total));
end;
$$;

create or replace function public.purchase_order_get(p_id uuid)
returns jsonb
language sql
stable
security invoker
set search_path = ''
as $$
  with r as (
    select po.id,
           po.po_number   as "poNumber",
           po.supplier,
           po.status,
           po.currency,
           po.order_date  as "orderDate",
           po.expected_date as "expectedDate",
           po.notes,
           po.total_amount as "totalAmount",
           po.item_count  as "itemCount",
           po.created_at  as "createdAt",
           po.updated_at  as "updatedAt",
           coalesce((
             select jsonb_agg(jsonb_build_object(
                      'id', i.id,
                      'lineNo', i.line_no,
                      'description', i.description,
                      'quantity', i.quantity,
                      'unitPrice', i.unit_price,
                      'lineTotal', i.line_total
                    ) order by i.line_no)
               from public.purchase_order_items i
              where i.purchase_order_id = po.id
           ), '[]'::jsonb) as items
      from public.purchase_orders po
     where po.id = p_id
  )
  select case
           when exists (select 1 from r)
             then public.api_envelope((select jsonb_agg(row_to_json(r)::jsonb) from r), null)
           else public.api_error('NOT_FOUND', '记录不存在')
         end;
$$;

-- -----------------------------------------------------------------------------
-- 3. 写：create / update / delete（批量，与 ktorpure 的 collection 语义一致）
-- -----------------------------------------------------------------------------
create or replace function public.purchase_order_create(p_dtos jsonb)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_dto jsonb;
  v_ids uuid[] := '{}';
  v_id uuid;
  v_rows jsonb;
begin
  if p_dtos is null or jsonb_typeof(p_dtos) <> 'array' or jsonb_array_length(p_dtos) = 0 then
    return public.api_error('INVALID_REQUEST', '请求体必须是至少包含一个元素的数组');
  end if;

  for v_dto in select * from jsonb_array_elements(p_dtos)
  loop
    insert into public.purchase_orders (supplier, currency, order_date, expected_date, notes, created_by, updated_by)
    values (
      btrim(v_dto ->> 'supplier'),
      coalesce(nullif(v_dto ->> 'currency', ''), 'USD'),
      coalesce(nullif(v_dto ->> 'orderDate', '')::date, current_date),
      nullif(v_dto ->> 'expectedDate', '')::date,
      nullif(btrim(coalesce(v_dto ->> 'notes', '')), ''),
      auth.uid(),
      auth.uid()
    )
    returning id into v_id;

    v_ids := v_ids || v_id;
  end loop;

  select coalesce(jsonb_agg(row_to_json(t)::jsonb), '[]'::jsonb) into v_rows
    from (
      select po.id, po.po_number as "poNumber", po.supplier, po.status,
             po.currency, po.order_date as "orderDate",
             po.total_amount as "totalAmount", po.item_count as "itemCount"
        from public.purchase_orders po
       where po.id = any(v_ids)
    ) t;

  return public.api_envelope(v_rows, null);
exception
  when others then
    -- 整批失败：事务随异常回滚，返回结构化错误而不是 500
    return public.api_error('WRITE_FAILED', sqlstate, sqlerrm);
end;
$$;

create or replace function public.purchase_order_update(p_dtos jsonb)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_dto jsonb;
  v_count integer := 0;
begin
  if p_dtos is null or jsonb_typeof(p_dtos) <> 'array' or jsonb_array_length(p_dtos) = 0 then
    return public.api_error('INVALID_REQUEST', '请求体必须是至少包含一个元素的数组');
  end if;

  for v_dto in select * from jsonb_array_elements(p_dtos)
  loop
    update public.purchase_orders po
       set supplier      = coalesce(nullif(btrim(v_dto ->> 'supplier'), ''), po.supplier),
           currency      = coalesce(nullif(v_dto ->> 'currency', ''), po.currency),
           expected_date = case when v_dto ? 'expectedDate'
                                then nullif(v_dto ->> 'expectedDate', '')::date
                                else po.expected_date end,
           notes         = case when v_dto ? 'notes'
                                then nullif(btrim(coalesce(v_dto ->> 'notes', '')), '')
                                else po.notes end
     where po.id = (v_dto ->> 'id')::uuid;
    v_count := v_count + 1;
  end loop;

  return public.api_envelope(jsonb_build_array(jsonb_build_object(
    'affected', v_count
  )), null);
exception
  when others then
    return public.api_error('WRITE_FAILED', sqlstate, sqlerrm);
end;
$$;

create or replace function public.purchase_order_delete(p_ids uuid[])
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_count integer;
begin
  if p_ids is null or cardinality(p_ids) = 0 then
    return public.api_error('INVALID_REQUEST', 'id 不能为空');
  end if;

  delete from public.purchase_orders po where po.id = any(p_ids);
  get diagnostics v_count = row_count;

  return public.api_envelope(jsonb_build_array(jsonb_build_object('affected', v_count)), null);
exception
  when others then
    return public.api_error('WRITE_FAILED', sqlstate, sqlerrm);
end;
$$;

-- -----------------------------------------------------------------------------
-- 4. lookup：枚举 / 字典的统一出口
-- -----------------------------------------------------------------------------
create table if not exists public.lookup_item (
  lookup_type text not null,
  code        text not null,
  message     text not null,
  description text,
  ordinal     integer not null default 0,
  stage       text,
  enabled     boolean not null default true,
  primary key (lookup_type, code)
);

alter table public.lookup_item enable row level security;

drop policy if exists "lookup_item: 登录用户可读" on public.lookup_item;
create policy "lookup_item: 登录用户可读"
  on public.lookup_item for select to authenticated using (true);

grant select on public.lookup_item to authenticated;

insert into public.lookup_item (lookup_type, code, message, description, ordinal, stage) values
  ('PO_STATUS', 'draft',     '草稿',   '可编辑', 1, null),
  ('PO_STATUS', 'submitted', '待审批', null,     2, null),
  ('PO_STATUS', 'approved',  '已审批', null,     3, null),
  ('PO_STATUS', 'received',  '已收货', '终态',   4, null),
  ('PO_STATUS', 'cancelled', '已取消', '终态',   5, null)
on conflict (lookup_type, code) do update
  set message = excluded.message,
      description = excluded.description,
      ordinal = excluded.ordinal,
      stage = excluded.stage;

create or replace function public.lookup(
  p_type text,
  p_include text[] default null,
  p_exclude text[] default null
)
returns jsonb
language sql
stable
security invoker
set search_path = ''
as $$
  select public.api_envelope(
    coalesce(jsonb_agg(jsonb_build_object(
      'code', li.code,
      'message', li.message,
      'description', li.description,
      'ordinal', li.ordinal,
      'stage', li.stage
    ) order by li.ordinal, li.code), '[]'::jsonb),
    null
  )
  from public.lookup_item li
  where li.lookup_type = p_type
    and li.enabled
    and (p_include is null or li.code = any(p_include))
    and (p_exclude is null or not (li.code = any(p_exclude)));
$$;

revoke execute on function public.purchase_order_list(jsonb) from public, anon;
revoke execute on function public.purchase_order_get(uuid) from public, anon;
revoke execute on function public.purchase_order_create(jsonb) from public, anon;
revoke execute on function public.purchase_order_update(jsonb) from public, anon;
revoke execute on function public.purchase_order_delete(uuid[]) from public, anon;
revoke execute on function public.lookup(text, text[], text[]) from public, anon;
grant execute on function public.purchase_order_list(jsonb) to authenticated;
grant execute on function public.purchase_order_get(uuid) to authenticated;
grant execute on function public.purchase_order_create(jsonb) to authenticated;
grant execute on function public.purchase_order_update(jsonb) to authenticated;
grant execute on function public.purchase_order_delete(uuid[]) to authenticated;
grant execute on function public.lookup(text, text[], text[]) to authenticated;

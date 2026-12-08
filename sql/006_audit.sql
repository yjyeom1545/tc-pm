-- 참고용: 실제 DB(tc-ai-office)에는 2026-12-08 적용됨. 다시 실행할 필요 없습니다.
-- 변경 이력(감사 기록): 입고·단가·BOM·품목·업체·마감·모델 마스터·사용자 변경을 DB가 자동으로 기록한다.
-- 화면·API로는 기록을 추가·수정·삭제할 수 없고(쓰기 정책 없음), 트리거만 기록한다.

create table if not exists public.pm_audit (
  id bigserial primary key,
  at timestamptz not null default now(),
  txid bigint not null default txid_current(),   -- 같은 저장 동작(한 트랜잭션)끼리 묶는 번호
  user_id uuid default auth.uid(),
  user_name text,
  tbl text not null,                              -- pm_receipts, pm_prices ...
  op text not null,                               -- INSERT / UPDATE / DELETE
  row_key text,                                   -- 입고 id, 품목 코드 등
  po text,
  vendor text,
  old jsonb,
  new jsonb
);
create index if not exists pm_audit_at_idx on public.pm_audit (at desc);
create index if not exists pm_audit_po_idx on public.pm_audit (po);
create index if not exists pm_audit_txid_idx on public.pm_audit (txid);

alter table public.pm_audit enable row level security;
drop policy if exists pm_audit_sel on public.pm_audit;
create policy pm_audit_sel on public.pm_audit for select to authenticated using ((select public.pm_is_approved()));
revoke insert, update, delete, truncate on public.pm_audit from anon, authenticated;

create or replace function public.pm_audit_trg() returns trigger
language plpgsql security definer set search_path = public as $$
declare o jsonb; n jsonb; r jsonb; k text; p text; v text;
begin
  if tg_op <> 'INSERT' then o := to_jsonb(old); end if;
  if tg_op <> 'DELETE' then n := to_jsonb(new); end if;
  -- 내용이 그대로인 수정(시각만 바뀜)은 기록하지 않음
  if tg_op = 'UPDATE' and (o - 'updated_at') = (n - 'updated_at') then return new; end if;
  r := coalesce(n, o);

  if tg_table_name = 'pm_receipts' then
    k := r->>'id'; p := r->>'po'; v := r->>'vendor';
    -- 입고 삭제 시 품목 줄도 함께 남김 (BEFORE DELETE 이므로 아직 지워지기 전)
    if tg_op = 'DELETE' then
      o := o || jsonb_build_object('lines', (select coalesce(jsonb_agg(to_jsonb(l) order by l.id), '[]'::jsonb)
                                              from public.pm_receipt_lines l where l.receipt_id = old.id));
    end if;
  elsif tg_table_name = 'pm_receipt_lines' then
    k := r->>'receipt_id';
    select h.po, h.vendor into p, v from public.pm_receipts h where h.id = (r->>'receipt_id')::uuid;
    if p is null then return coalesce(new, old); end if;   -- 입고 통째 삭제로 함께 지워지는 줄은 입고 기록에 포함됨
  elsif tg_table_name in ('pm_prices', 'pm_items') then
    k := r->>'code'; select i.vendor into v from public.pm_items i where i.code = k;
    if v is null then v := r->>'vendor'; end if;
  elsif tg_table_name = 'pm_bom' then
    k := r->>'item_code'; select i.vendor into v from public.pm_items i where i.code = k;
  elsif tg_table_name = 'pm_vendors' then
    k := r->>'name'; v := k;
  elsif tg_table_name = 'pm_closings' then
    k := r->>'month'; v := r->>'vendor';
    -- 마감 결과 원본(행 전체)은 크기가 커서 이력에는 요약만 남김
    o := o - 'rows' - 'summary'; n := n - 'rows' - 'summary';
  elsif tg_table_name = 'pm_config' then
    k := r->>'id';
  elsif tg_table_name = 'pm_profiles' then
    k := r->>'name';
  end if;

  insert into public.pm_audit (user_id, user_name, tbl, op, row_key, po, vendor, old, new)
  values (auth.uid(), (select name from public.pm_profiles where user_id = auth.uid()), tg_table_name, tg_op, k, p, v, o, n);
  return coalesce(new, old);
end $$;
revoke execute on function public.pm_audit_trg() from public, anon, authenticated;

do $$
declare t text;
begin
  foreach t in array array['pm_receipt_lines','pm_prices','pm_bom','pm_items','pm_vendors','pm_closings','pm_config','pm_profiles'] loop
    execute format('drop trigger if exists pm_audit on public.%I', t);
    execute format('create trigger pm_audit after insert or update or delete on public.%I for each row execute function public.pm_audit_trg()', t);
  end loop;
end $$;
drop trigger if exists pm_audit on public.pm_receipts;
drop trigger if exists pm_audit_del on public.pm_receipts;
create trigger pm_audit after insert or update on public.pm_receipts for each row execute function public.pm_audit_trg();
create trigger pm_audit_del before delete on public.pm_receipts for each row execute function public.pm_audit_trg();

-- 입고 품목 줄 수정 권한 (기존에는 삭제 후 다시 넣는 방식이라 수정 정책이 없었음)
drop policy if exists pm_lines_upd on public.pm_receipt_lines;
create policy pm_lines_upd on public.pm_receipt_lines for update to authenticated
  using ((select public.pm_is_approved()) and exists (select 1 from public.pm_receipts r where r.id = pm_receipt_lines.receipt_id
         and (r.created_by = (select auth.uid()) or (select public.pm_is_admin())) and not public.pm_vendor_locked(r.recv_date, r.vendor)))
  with check ((select public.pm_is_approved()) and exists (select 1 from public.pm_receipts r where r.id = pm_receipt_lines.receipt_id
         and (r.created_by = (select auth.uid()) or (select public.pm_is_admin())) and not public.pm_vendor_locked(r.recv_date, r.vendor)));

-- 입고 수정을 한 번에 처리(중간 실패 시 전부 취소). 바뀐 품목 줄만 수정·추가·삭제하므로 이력이 깔끔하게 남음.
create or replace function public.pm_update_receipt(p_id uuid, p jsonb) returns void
language plpgsql security invoker set search_path = public as $$
declare ln jsonb; n int;
begin
  if jsonb_array_length(coalesce(p->'lines','[]'::jsonb)) = 0 then raise exception '품목을 1개 이상 입력하세요'; end if;
  update pm_receipts set po = upper(trim(p->>'po')), recv_date = (p->>'recv_date')::date,
         vendor = coalesce(nullif(p->>'vendor',''), vendor), note = nullif(p->>'note','')
   where id = p_id;
  get diagnostics n = row_count;
  if n = 0 then raise exception '수정 권한이 없거나 마감된 월입니다'; end if;

  delete from pm_receipt_lines where receipt_id = p_id
     and code not in (select x->>'code' from jsonb_array_elements(p->'lines') x);
  for ln in select * from jsonb_array_elements(p->'lines') loop
    update pm_receipt_lines set qty = (ln->>'qty')::numeric, unit_price = (ln->>'unit_price')::numeric,
           amount = coalesce(round((ln->>'amount')::numeric), round((ln->>'qty')::numeric * (ln->>'unit_price')::numeric)),
           price_overridden = coalesce((ln->>'overridden')::boolean, false)
     where receipt_id = p_id and code = ln->>'code'
       and (qty, unit_price, amount, price_overridden) is distinct from
           ((ln->>'qty')::numeric, (ln->>'unit_price')::numeric,
            coalesce(round((ln->>'amount')::numeric), round((ln->>'qty')::numeric * (ln->>'unit_price')::numeric)),
            coalesce((ln->>'overridden')::boolean, false));
    if not exists (select 1 from pm_receipt_lines where receipt_id = p_id and code = ln->>'code') then
      insert into pm_receipt_lines (receipt_id, code, qty, unit_price, amount, price_overridden)
      values (p_id, ln->>'code', (ln->>'qty')::numeric, (ln->>'unit_price')::numeric,
              coalesce(round((ln->>'amount')::numeric), round((ln->>'qty')::numeric * (ln->>'unit_price')::numeric)),
              coalesce((ln->>'overridden')::boolean, false));
    end if;
  end loop;
end $$;
revoke execute on function public.pm_update_receipt(uuid, jsonb) from public, anon;
grant execute on function public.pm_update_receipt(uuid, jsonb) to authenticated;

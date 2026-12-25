-- Run once after 011, following a fresh verified before-migration backup.
-- Existing rows retain their weights, prices, rates, quantities and edit versions.
begin;
alter table public.harvest_events add column is_windfall boolean not null default false;
alter table public.harvest_events add column shipment_note text not null default ''
  check (char_length(shipment_note)<=250);
alter table public.farm_receipt_lines add column is_windfall boolean not null default false;

create or replace function private.protect_paid_shipment() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  perform pg_advisory_xact_lock(84123,2);
  -- Notes and plot are the only nonfinancial edits permitted after payment.
  if (to_jsonb(new)-array['plot_id','shipment_note','edit_version','updated_at']) is distinct from
     (to_jsonb(old)-array['plot_id','shipment_note','edit_version','updated_at']) and exists (
    select 1 from public.farm_receipt_allocations a
    join public.farm_receipt_lines l on l.id=a.line_id
    join public.farm_receipts r on r.id=l.receipt_id and r.status='confirmed'
    where a.harvest_event_id=old.id
  ) then raise exception 'PAID_SHIPMENT_LOCKED'; end if;
  -- Protect type against every editing endpoint, including older clients.
  if new.is_windfall is distinct from old.is_windfall and exists (
    select 1 from public.farm_receipt_allocations a
    join public.farm_receipt_lines l on l.id=a.line_id
    join public.farm_receipts r on r.id=l.receipt_id and r.status<>'cancelled'
    where a.harvest_event_id=old.id
  ) then raise exception 'LINKED_FRUIT_TYPE'; end if;
  return new;
end;
$$;
revoke all on function private.protect_paid_shipment() from public,anon,authenticated;

create function public.edit_farm_shipment_details(target_id text,expected_version integer,new_date date,
  new_variety_id bigint,new_plot_id bigint,new_containers numeric,new_trader_id text,
  new_picking_rate numeric,new_is_windfall boolean,new_shipment_note text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare previous public.harvest_events; updated public.harvest_events; result jsonb;
begin
  perform pg_advisory_xact_lock(84123,2);
  if coalesce(private.farm_role(),'') not in ('admin','worker') then raise exception 'FORBIDDEN'; end if;
  select * into previous from public.harvest_events where id::text=target_id for update;
  if not found then raise exception 'SHIPMENT_NOT_FOUND'; end if;
  if previous.edit_version is distinct from expected_version then raise exception 'STALE_SHIPMENT'; end if;
  if new_is_windfall is null or new_shipment_note is null or char_length(new_shipment_note)>250 then raise exception 'INVALID_SHIPMENT_NOTE'; end if;
  -- Existing RPC retains quantity, cost, rate, trader, variety and payment checks.
  result:=public.edit_farm_shipment_quantity(target_id,expected_version,new_date,new_variety_id,new_plot_id,
    new_containers,new_trader_id,new_picking_rate);
  update public.harvest_events set is_windfall=new_is_windfall,shipment_note=btrim(new_shipment_note)
    where id=previous.id returning * into updated;
  if previous.is_windfall is distinct from updated.is_windfall or previous.shipment_note is distinct from updated.shipment_note then
    insert into public.audit_log(actor_id,action,entity_id,details)
    values(auth.uid(),'shipment_details_updated',target_id,jsonb_build_object('before',to_jsonb(previous),'after',to_jsonb(updated)));
  end if;
  return result || jsonb_build_object('is_windfall',updated.is_windfall,'shipment_note',updated.shipment_note);
end;
$$;
revoke all on function public.edit_farm_shipment_details(text,integer,date,bigint,bigint,numeric,text,numeric,boolean,text) from public,anon;
grant execute on function public.edit_farm_shipment_details(text,integer,date,bigint,bigint,numeric,text,numeric,boolean,text) to authenticated;

create or replace function public.get_shipment_edit_state(target_id text) returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
  if coalesce(private.farm_role(),'') not in ('admin','worker') then raise exception 'FORBIDDEN'; end if;
  if not exists(select 1 from public.harvest_events where id::text=target_id) then raise exception 'SHIPMENT_NOT_FOUND'; end if;
  return jsonb_build_object('has_payment',exists(
    select 1 from public.farm_receipt_allocations a join public.farm_receipt_lines l on l.id=a.line_id
    join public.farm_receipts r on r.id=l.receipt_id and r.status='confirmed' where a.harvest_event_id::text=target_id
  ),'has_active_allocation',exists(
    select 1 from public.farm_receipt_allocations a join public.farm_receipt_lines l on l.id=a.line_id
    join public.farm_receipts r on r.id=l.receipt_id and r.status<>'cancelled' where a.harvest_event_id::text=target_id
  ));
end;
$$;

-- Receipt and report definitions follow, with the new fields included.

create or replace function public.save_farm_receipt(payload jsonb, finalize boolean default false)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  rid uuid;
  previous public.farm_receipts;
  item jsonb;
  allocation jsonb;
  v_line_id uuid;
  next_status text;
  line_position integer := 0;
  line_containers numeric;
  line_net numeric;
  allocated_containers numeric;
  allocated_net numeric;
  saved_version integer;
  total_amount numeric;
  old_varieties bigint[];
begin
  perform pg_advisory_xact_lock(84123, 2);
  if private.farm_role() is distinct from 'admin' then raise exception 'FORBIDDEN'; end if;
  if payload is null or jsonb_typeof(payload) <> 'object' or finalize is null
    or jsonb_typeof(payload->'lines') is distinct from 'array'
    or jsonb_array_length(payload->'lines') > 100 then raise exception 'INVALID_RECEIPT'; end if;
  rid := (payload->>'id')::uuid;
  if rid is null or payload->>'payment_date' is null or payload->>'trader_id' is null then raise exception 'INVALID_RECEIPT'; end if;
  select * into previous from public.farm_receipts where id = rid for update;
  if found then
    if previous.version is distinct from (payload->>'version')::integer then raise exception 'STALE_RECEIPT'; end if;
    if previous.status = 'cancelled' then raise exception 'CANCELLED_RECEIPT'; end if;
    if previous.status = 'confirmed' and not finalize then raise exception 'CANNOT_UNCONFIRM'; end if;
  elsif coalesce((payload->>'version')::integer, 0) <> 0 then raise exception 'STALE_RECEIPT';
  end if;
  if not exists(select 1 from public.traders t where t.id::text=payload->>'trader_id' and (t.farm_active or t.id=previous.trader_id)) then raise exception 'INACTIVE_CATALOG'; end if;
  next_status := case when finalize then 'confirmed' else 'draft' end;

  -- Lock all referenced shipments before allocations change. FK RESTRICT also
  -- prevents deleting a shipment whose receipt history must be preserved.
  perform h.id from public.harvest_events h
  where h.id::text in (
    select a->>'harvest_event_id' from jsonb_array_elements(payload->'lines') l
    cross join lateral jsonb_array_elements(coalesce(l->'allocations', '[]'::jsonb)) a
  ) order by h.id for update;

  insert into public.farm_receipts (id, trader_id, payment_date, received_date, method, amount,
    reference, notes, adjustment_reason, status, created_by, updated_by)
  values (rid, (payload->>'trader_id')::bigint, (payload->>'payment_date')::date,
    nullif(payload->>'received_date', '')::date, payload->>'method', coalesce(nullif(payload->>'amount', '')::numeric, 0),
    coalesce(payload->>'reference', ''), coalesce(payload->>'notes', ''), coalesce(payload->>'adjustment_reason', ''), next_status, auth.uid(), auth.uid())
  on conflict (id) do update set
    trader_id = excluded.trader_id, payment_date = excluded.payment_date, received_date = excluded.received_date,
    method = excluded.method, amount = excluded.amount, reference = excluded.reference, notes = excluded.notes,
    adjustment_reason = excluded.adjustment_reason, status = excluded.status,
    updated_by = auth.uid(), updated_at = now(), version = public.farm_receipts.version + 1
  returning version into saved_version;

  select array_agg(variety_id) into old_varieties from public.farm_receipt_lines where receipt_id = rid;
  delete from public.farm_receipt_lines where receipt_id = rid;
  for item in select value from jsonb_array_elements(payload->'lines') loop
    line_position := line_position + 1;
    v_line_id := (item->>'id')::uuid;
    if v_line_id is null or not exists (select 1 from public.varieties v where v.id::text=item->>'variety_id' and (v.farm_active or v.id=any(coalesce(old_varieties,'{}'::bigint[])))) then raise exception 'INVALID_LINE'; end if;
    if jsonb_typeof(item->'allocations') is distinct from 'array' or jsonb_array_length(item->'allocations') > 100 then raise exception 'INVALID_ALLOCATION'; end if;
    insert into public.farm_receipt_lines (id, receipt_id, position, trader_date, variety_id,
      gross_weight, containers, tare_weight, net_weight, price_per_kg, amount, is_windfall)
    values (v_line_id, rid, line_position, nullif(item->>'trader_date', '')::date, (item->>'variety_id')::bigint,
      coalesce(nullif(item->>'gross_weight','')::numeric,0), coalesce(nullif(item->>'containers','')::numeric,0),
      coalesce(nullif(item->>'tare_weight','')::numeric,40), coalesce(nullif(item->>'net_weight','')::numeric,0),
      coalesce(nullif(item->>'price_per_kg','')::numeric,0), coalesce(nullif(item->>'amount','')::numeric,0),coalesce((item->>'is_windfall')::boolean,false));

    if finalize and exists (select 1 from public.farm_receipt_lines l where l.id = v_line_id
      and (l.trader_date is null or l.containers <= 0 or l.net_weight <= 0 or l.price_per_kg <= 0
        or l.amount <= 0 or l.gross_weight < l.net_weight + l.containers * l.tare_weight)) then
      raise exception 'INCOMPLETE_LINE';
    end if;

    for allocation in select value from jsonb_array_elements(item->'allocations') loop
      if not exists (select 1 from public.harvest_events h where h.id::text = allocation->>'harvest_event_id'
        and h.trader_id::text = payload->>'trader_id' and h.variety_id::text = item->>'variety_id') then
        raise exception 'SHIPMENT_MISMATCH';
      end if;
      if exists(select 1 from public.harvest_events h where h.id::text=allocation->>'harvest_event_id'
        and h.is_windfall is distinct from coalesce((item->>'is_windfall')::boolean,false)) then
        raise exception 'FRUIT_TYPE_MISMATCH';
      end if;
      insert into public.farm_receipt_allocations (line_id, harvest_event_id, containers, net_weight)
      select v_line_id, h.id, (allocation->>'containers')::numeric, (allocation->>'net_weight')::numeric
      from public.harvest_events h where h.id::text = allocation->>'harvest_event_id';
    end loop;

    if finalize then
      select l.containers, l.net_weight into line_containers, line_net from public.farm_receipt_lines l where l.id = v_line_id;
      select coalesce(sum(a.containers),0), coalesce(sum(a.net_weight),0) into allocated_containers, allocated_net
      from public.farm_receipt_allocations a where a.line_id = v_line_id;
      if line_containers <> allocated_containers or line_net <> allocated_net then raise exception 'ALLOCATION_TOTAL_MISMATCH'; end if;
    end if;
  end loop;

  if finalize then
    if line_position = 0 or (select amount from public.farm_receipts where id = rid) <= 0 then raise exception 'EMPTY_RECEIPT'; end if;
    if exists (
      select h.id from public.harvest_events h
      join public.farm_receipt_allocations a on a.harvest_event_id = h.id
      join public.farm_receipt_lines l on l.id = a.line_id
      join public.farm_receipts r on r.id = l.receipt_id and r.status = 'confirmed'
      where h.id in (select a2.harvest_event_id from public.farm_receipt_allocations a2
        join public.farm_receipt_lines l2 on l2.id = a2.line_id where l2.receipt_id = rid)
      group by h.id, h.containers having sum(a.containers) > h.containers
    ) then raise exception 'CONTAINER_CAPACITY_EXCEEDED'; end if;
    select sum(amount) into total_amount from public.farm_receipt_lines where receipt_id = rid;
    if exists (select 1 from public.farm_receipts where id = rid and amount <> total_amount and length(trim(adjustment_reason)) = 0) then
      raise exception 'EXPLAIN_AMOUNT_DIFFERENCE';
    end if;
  end if;
  insert into public.audit_log (actor_id, action, entity_id, details)
  values (auth.uid(), case when finalize then 'receipt_confirmed' else 'receipt_draft_saved' end, rid::text,
    jsonb_build_object('previous_status', previous.status, 'version', saved_version, 'receipt', payload));
  return jsonb_build_object('id', rid, 'version', saved_version);
end;
$$;
revoke all on function public.save_farm_receipt(jsonb, boolean) from public, anon;
grant execute on function public.save_farm_receipt(jsonb, boolean) to authenticated;



create or replace function public.get_receipt_workspace() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if private.farm_role() is distinct from 'admin' then raise exception 'FORBIDDEN'; end if;
  return jsonb_build_object(
    'traders', coalesce((select jsonb_agg(jsonb_build_object('id', t.id::text, 'name',
      t.farm_name) order by t.id) from public.traders t), '[]'::jsonb),
    'shipments', coalesce((select jsonb_agg(jsonb_build_object('id', h.id::text, 'harvest_date', h.harvest_date,
      'trader_id', h.trader_id::text, 'variety_id', h.variety_id::text, 'plot_id', h.plot_id::text,
      'is_windfall',h.is_windfall,'shipment_note',h.shipment_note,'harvest_quantity',h.harvest_quantity,'containers', h.containers, 'used_containers', coalesce((select sum(a.containers)
        from public.farm_receipt_allocations a join public.farm_receipt_lines l on l.id = a.line_id
        join public.farm_receipts r on r.id = l.receipt_id and r.status = 'confirmed' where a.harvest_event_id = h.id), 0))
      order by h.harvest_date desc nulls last, h.id desc) from public.harvest_events h), '[]'::jsonb),
    'receipts', coalesce((select jsonb_agg(to_jsonb(r) || jsonb_build_object('lines', coalesce((
      select jsonb_agg(to_jsonb(l) || jsonb_build_object('allocations', coalesce((
        select jsonb_agg(jsonb_build_object('harvest_event_id', a.harvest_event_id::text, 'containers', a.containers, 'net_weight', a.net_weight)
          order by a.harvest_event_id) from public.farm_receipt_allocations a where a.line_id = l.id), '[]'::jsonb)) order by l.position)
        from public.farm_receipt_lines l where l.receipt_id = r.id), '[]'::jsonb))
      order by r.payment_date desc, r.created_at desc) from public.farm_receipts r), '[]'::jsonb)
  );
end;
$$;
revoke all on function public.get_receipt_workspace() from public, anon;
grant execute on function public.get_receipt_workspace() to authenticated;

create or replace function public.get_farm_reports() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare result jsonb;
begin
  if private.farm_role() is distinct from 'admin' then raise exception 'FORBIDDEN'; end if;
  result := public.get_receipt_workspace();
  return result || jsonb_build_object('shipments', coalesce((
    select jsonb_agg(jsonb_build_object('id', h.id::text, 'harvest_date', h.harvest_date,
      'trader_id', h.trader_id::text, 'variety_id', h.variety_id::text, 'plot_id', h.plot_id::text,
      'is_windfall',h.is_windfall,'shipment_note',h.shipment_note,'harvest_quantity',h.harvest_quantity,'containers', h.containers, 'picking_cost', h.picking_cost)
      order by h.harvest_date, h.id) from public.harvest_events h
  ), '[]'::jsonb));
end;
$$;
revoke all on function public.get_farm_reports() from public, anon;
grant execute on function public.get_farm_reports() to authenticated;



notify pgrst,'reload schema';
commit;

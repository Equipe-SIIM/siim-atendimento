-- Delivery callbacks may arrive before the send response or arrive out of order.
create table public.siim_whatsapp_receipts(
  meta_id text primary key, state text not null, occurred_at timestamptz not null
);
alter table public.siim_whatsapp_receipts enable row level security;
revoke all on public.siim_whatsapp_receipts from public,anon,authenticated;
grant select on public.siim_whatsapp_receipts to authenticated;
create policy visible_message_receipts on public.siim_whatsapp_receipts for select to authenticated
using(exists(select 1 from public.siim_messages m where m.external_message_id=meta_id and m.kind='ATENDENTE'));
create function siim_private.whatsapp_receipts() returns trigger
language plpgsql security definer set search_path='' as $$
declare r jsonb;
begin
  for r in select s from jsonb_array_elements(new.payload->'entry') e,
    lateral jsonb_array_elements(e->'changes') ch,
    lateral jsonb_array_elements(case when jsonb_typeof(ch#>'{value,statuses}')='array'
      then ch#>'{value,statuses}' else '[]'::jsonb end) s loop
    if r->>'status' in ('sent','delivered','read','failed') and r->>'id' like 'wamid.%'
      and r->>'timestamp' ~ '^[0-9]{1,11}$' then
      insert into public.siim_whatsapp_receipts as old(meta_id,state,occurred_at)
        values(r->>'id',r->>'status',to_timestamp((r->>'timestamp')::bigint))
      on conflict(meta_id) do update set state=excluded.state,occurred_at=excluded.occurred_at
      where old.state<>'read' and (excluded.state='read' or (old.state<>'delivered' and
        (excluded.state='delivered' or excluded.occurred_at>=old.occurred_at)));
    end if;
  end loop;
  return new;
end $$;
revoke all on function siim_private.whatsapp_receipts() from public,anon,authenticated;
create trigger siim_whatsapp_receipts after insert on public.siim_whatsapp_inbox for each row execute function siim_private.whatsapp_receipts();

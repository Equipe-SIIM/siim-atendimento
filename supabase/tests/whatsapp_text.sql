begin;
do $$
declare
  raw jsonb;
  base text[] := '{entry,0,changes,0,value,messages,0}';
  m jsonb;
  cid uuid;
  recent timestamptz;
  newer jsonb;
  original_count bigint;
begin
  select payload into strict raw from public.siim_whatsapp_inbox
    where payload#>>'{entry,0,changes,0,value,messages,0,type}'='text' order by received_at limit 1;
  m:=raw#>base;
  select conversation_id,created_at into strict cid,recent from public.siim_messages where external_message_id=m->>'id';
  select count(*) into original_count from public.siim_messages where conversation_id=cid;
  insert into public.siim_whatsapp_inbox(event_hash,payload) values(encode(sha256(gen_random_uuid()::text::bytea),'hex'),raw);
  if (select count(*) from public.siim_messages where conversation_id=cid)<>original_count then raise exception 'duplicate'; end if;
  update public.siim_conversations set status='CONCLUIDO',completed_at=recent where id=cid;
  newer:=m||jsonb_build_object('timestamp',(extract(epoch from recent)::bigint-60)::text,'id','wamid.'||gen_random_uuid());
  insert into public.siim_whatsapp_inbox(event_hash,payload) values(encode(sha256(gen_random_uuid()::text::bytea),'hex'),jsonb_set(raw,base,newer));
  if not exists(select 1 from public.siim_conversations where id=cid and status='CONCLUIDO' and last_customer_message_at=recent) then raise exception 'late event'; end if;
  newer:=newer||jsonb_build_object('timestamp',(extract(epoch from recent)::bigint+1)::text,'id','wamid.'||gen_random_uuid());
  insert into public.siim_whatsapp_inbox(event_hash,payload) values(encode(sha256(gen_random_uuid()::text::bytea),'hex'),jsonb_set(raw,base,newer));
  if not exists(select 1 from public.siim_conversations where id=cid and status='PENDENTE' and completed_at is null and last_customer_message_at=recent+interval '1 second') then raise exception 'reopen'; end if;
  if (select count(*) from public.siim_messages where conversation_id=cid)<>original_count+2 then raise exception 'history'; end if;
  if has_function_privilege('authenticated','public.siim_wa_reserve(uuid,uuid,uuid,text)','EXECUTE')
  or has_function_privilege('anon','public.siim_wa_finish(uuid,text,text)','EXECUTE') then raise exception 'private RPC'; end if;
  begin
    perform public.siim_wa_reserve(gen_random_uuid(),cid,gen_random_uuid(),'Teste');
    raise exception 'unauthorized accepted';
  exception when raise_exception then if sqlerrm<>'SEM_PERMISSAO' then raise; end if; end;
end $$;
rollback;

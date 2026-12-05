alter table public.siim_whatsapp_inbox add column processing_error text;

create or replace function public.siim_update_response_clocks()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  if upper(new.kind) in ('CLIENTE','RECEBIDA','INBOUND','CUSTOMER') then
    update public.siim_conversations set last_customer_message_at=greatest(last_customer_message_at,new.created_at)
    where id=new.conversation_id;
  elsif upper(new.kind) in ('ATENDENTE','ENVIADA','OUTBOUND','AGENT') then
    update public.siim_conversations set last_agent_message_at=greatest(last_agent_message_at,new.created_at)
    where id=new.conversation_id;
  end if;
  return new;
end $$;

create function siim_private.process_whatsapp_event(p_hash text)
returns void language plpgsql security definer set search_path='' as $$
declare
  event public.siim_whatsapp_inbox;
  change_value jsonb;
  msg jsonb;
  phone text;
  cid uuid;
  chat uuid;
  inserted_id uuid;
  sent_at timestamptz;
  label text;
  unsupported boolean := false;
begin
  select * into event from public.siim_whatsapp_inbox where event_hash=p_hash for update;
  if not found or event.status='PROCESSADO' then return; end if;
  begin
    for change_value in select ch->'value' from jsonb_array_elements(event.payload->'entry') e,
      lateral jsonb_array_elements(e->'changes') ch where ch->>'field'='messages'
    loop
      for msg in select value from jsonb_array_elements(change_value->'messages') loop
        if msg->>'type' is distinct from 'text' then unsupported:=true; continue; end if;
        phone:='+'||(msg->>'from');
        if phone is null or phone !~ '^[+][1-9][0-9]{7,14}$'
           or coalesce(msg->>'id','') !~ '^wamid[.]'
           or coalesce(msg->>'timestamp','') !~ '^[0-9]{1,11}$'
           or nullif(msg#>>'{text,body}','') is null then
          raise exception using errcode='22023';
        end if;
        sent_at:=to_timestamp((msg->>'timestamp')::bigint);
        if sent_at>event.received_at+interval '5 minutes' then raise exception using errcode='22023'; end if;
        select left(nullif(trim(v#>>'{profile,name}'),''),200) into label
        from jsonb_array_elements(change_value->'contacts') v where v->>'wa_id'=msg->>'from' limit 1;
        insert into public.siim_contacts(phone_e164,display_name,source)
          values(phone,coalesce(label,phone),'WHATSAPP') on conflict(phone_e164) do nothing;
        select id,display_name into strict cid,label from public.siim_contacts where phone_e164=phone for update;
        insert into public.siim_conversations(contact_id,customer_phone,customer_name,subject)
          values(cid,phone,label,'WhatsApp') on conflict(contact_id) where contact_id is not null do nothing;
        select id into strict chat from public.siim_conversations where contact_id=cid for update;
        insert into public.siim_messages(conversation_id,kind,body,external_message_id,created_at)
          values(chat,'CLIENTE',msg#>>'{text,body}',msg->>'id',sent_at)
          on conflict(external_message_id) do nothing returning id into inserted_id;
        if inserted_id is not null then
          update public.siim_conversations set updated_at=greatest(updated_at,sent_at) where id=chat;
          update public.siim_conversations set status='PENDENTE',completed_at=null,assigned_to=null,assigned_name=null
            where id=chat and status='CONCLUIDO' and sent_at>coalesce(completed_at,'-infinity');
        end if;
      end loop;
    end loop;
    update public.siim_whatsapp_inbox set status=case when unsupported then 'ERRO' else 'PROCESSADO' end,
      processing_error=case when unsupported then 'TIPO_PENDENTE' end where event_hash=p_hash;
  exception when others then
    update public.siim_whatsapp_inbox set status='ERRO',processing_error=sqlstate where event_hash=p_hash;
  end;
end $$;
revoke all on function siim_private.process_whatsapp_event(text) from public, anon, authenticated;
create function siim_private.on_whatsapp_event() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  perform siim_private.process_whatsapp_event(new.event_hash);
  return new;
end $$;
revoke all on function siim_private.on_whatsapp_event() from public, anon, authenticated;
create trigger siim_process_whatsapp after insert on public.siim_whatsapp_inbox
for each row execute function siim_private.on_whatsapp_event();
select siim_private.process_whatsapp_event(event_hash) from public.siim_whatsapp_inbox where status='PENDENTE' order by received_at;

create table siim_private.whatsapp_sends(
  request_id uuid primary key, actor uuid not null, chat uuid not null references public.siim_conversations,
  body text not null, started_at timestamptz not null default now(),
  state text not null default 'RESERVADO', meta_id text unique
);
alter table siim_private.whatsapp_sends enable row level security;
create index whatsapp_sends_actor_time on siim_private.whatsapp_sends(actor, started_at desc);
create index whatsapp_sends_chat on siim_private.whatsapp_sends(chat);

create function public.siim_wa_reserve(p_actor uuid,p_chat uuid,p_request uuid,p_body text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  phone text;
  official_at timestamptz;
  previous siim_private.whatsapp_sends;
  credentials jsonb;
begin
  if p_request is null or nullif(trim(p_body),'') is null or length(p_body)>4096 then raise exception 'TEXTO_INVALIDO'; end if;
  select t.phone_e164 into phone from public.siim_conversations c
    join public.siim_contacts t on t.id=c.contact_id join public.siim_profiles p on p.user_id=p_actor
    where c.id=p_chat and c.assigned_to=p_actor and c.status='EM_ATENDIMENTO'
    and t.confirmed_at is not null and p.active and p.role='AUXILIAR' and p.sector='ATENDIMENTO'
    for update of c;
  if not found then raise exception 'SEM_PERMISSAO'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_actor::text,0));
  select * into previous from siim_private.whatsapp_sends where request_id=p_request;
  if found then
    if (previous.actor,previous.chat,previous.body) is distinct from (p_actor,p_chat,p_body) then raise exception 'REQUISICAO_INVALIDA'; end if;
    return jsonb_build_object('state',previous.state);
  end if;
  -- Only signed inbox data can open the service window.
  select max(m.created_at) into official_at from public.siim_messages m where m.conversation_id=p_chat and m.kind='CLIENTE'
    and exists(select 1 from public.siim_whatsapp_inbox i,
      lateral jsonb_array_elements(i.payload->'entry') e,lateral jsonb_array_elements(e->'changes') ch,
      lateral jsonb_array_elements(ch#>'{value,messages}') w where w->>'id'=m.external_message_id
      and '+'||(w->>'from')=phone and w->>'timestamp'=extract(epoch from m.created_at)::bigint::text);
  if official_at is null or official_at+interval '24 hours'<=clock_timestamp()+interval '30 seconds' then raise exception 'JANELA_ENCERRADA'; end if;
  if (select count(*) from siim_private.whatsapp_sends where actor=p_actor and started_at>now()-interval '1 minute')>=10 then raise exception 'LIMITE_DE_ENVIO'; end if;
  if exists(select 1 from siim_private.whatsapp_sends where chat=p_chat and body=p_body and
    (state in ('RESERVADO','INCERTO') or started_at>now()-interval '1 minute')) then raise exception 'ENVIO_JA_REGISTRADO'; end if;
  select jsonb_build_object('phone_id',i.phone_number_id,'token',v.decrypted_secret,'to',substr(phone,2),'state','NOVO')
    into strict credentials from public.siim_whatsapp_integrations i join vault.decrypted_secrets v on v.id=i.access_token_secret_id where i.id='primary';
  insert into siim_private.whatsapp_sends(request_id,actor,chat,body) values(p_request,p_actor,p_chat,p_body);
  return credentials;
end $$;
create function public.siim_wa_finish(p_request uuid,p_state text,p_meta text)
returns void language plpgsql security definer set search_path='' as $$
declare s siim_private.whatsapp_sends;
begin
  if p_state not in ('ACEITO','INCERTO','RECUSADO') or (p_state='ACEITO' and coalesce(p_meta,'') !~ '^wamid[.]') then raise exception 'RESULTADO_INVALIDO'; end if;
  update siim_private.whatsapp_sends set state=p_state,meta_id=p_meta where request_id=p_request and state='RESERVADO' returning * into s;
  if found and p_state='ACEITO' then
    insert into public.siim_messages(conversation_id,author_id,kind,body,external_message_id)
      values(s.chat,s.actor,'ATENDENTE',s.body,p_meta);
    update public.siim_conversations set updated_at=greatest(updated_at,now()) where id=s.chat;
  end if;
end $$;
revoke all on function public.siim_wa_reserve(uuid,uuid,uuid,text), public.siim_wa_finish(uuid,text,text) from public,anon,authenticated;
grant execute on function public.siim_wa_reserve(uuid,uuid,uuid,text), public.siim_wa_finish(uuid,text,text) to service_role;

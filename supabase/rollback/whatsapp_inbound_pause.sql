-- Keep raw events and history. Resume with ENABLE TRIGGER and replay pending hashes.
alter table public.siim_whatsapp_inbox disable trigger siim_process_whatsapp;

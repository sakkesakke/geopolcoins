-- Move the existing cron credential into Vault entirely within the database.
-- No secret value is returned, written into this file, or rotated by this change.
do $block$
declare j record; token text;
begin
 select jobid,command into j from cron.job where jobname='arcade-agent-daily';
 if not found then return; end if;
 if not exists(select 1 from vault.secrets where name='arcade_agent_cron_secret') then
  token:=(regexp_match(j.command,'"x-agent-secret"[[:space:]]*:[[:space:]]*"([^"]+)"'))[1];
  if token is null or length(token)<16 then raise exception 'Existing schedule credential not found'; end if;
  perform vault.create_secret(token,'arcade_agent_cron_secret','Existing daily recap credential, moved from cron command');
 end if;
 perform cron.alter_job(j.jobid,command:=$command$
  select net.http_post(
   url:='https://zslzbfbqrtfpvgbjhssd.supabase.co/functions/v1/arcade-agent',
   headers:=jsonb_build_object('Content-Type','application/json','x-agent-secret',
    (select decrypted_secret from vault.decrypted_secrets where name='arcade_agent_cron_secret' limit 1)),
   body:='{}'::jsonb,timeout_milliseconds:=15000);
 $command$);
end $block$;

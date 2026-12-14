-- Applied to zslzbfbqrtfpvgbjhssd. No paid services or new messages.
-- RLS was already enabled; retain existing public-tool access and private records.
create schema if not exists safety;
revoke all on schema safety from public, anon, authenticated;

create table if not exists safety.counters (
 bucket text not null check(length(bucket) between 1 and 100),
 period bigint not null,
 n integer not null check(n >= 0),
 expires timestamptz not null,
 primary key(bucket,period)
);
alter table safety.counters enable row level security;
revoke all on safety.counters from public, anon, authenticated;
create index if not exists safety_counters_expiry on safety.counters(expires);

create table if not exists safety.settings (
 name text primary key,
 enabled boolean not null default false
);
alter table safety.settings enable row level security;
revoke all on safety.settings from public, anon, authenticated;
-- Pause app-triggered Brevo sends until its free-tier/billing settings are verified.
-- Signups are still saved, and existing consent records are preserved.
insert into safety.settings(name,enabled) values('brevo_sending',false) on conflict do nothing;

create or replace function safety.consume(p_bucket text,p_maximum integer,p_seconds integer)
returns boolean language plpgsql security invoker set search_path = '' as $fn$
declare p bigint; c integer;
begin
 if p_maximum not between 1 and 100000 or p_seconds not between 1 and 86400 then
  raise exception 'Invalid safety limit';
 end if;
 p := floor(extract(epoch from now()) / p_seconds);
 delete from safety.counters where expires < now();
 insert into safety.counters(bucket,period,n,expires)
 values(p_bucket,p,1,now()+make_interval(secs=>2*p_seconds))
 on conflict(bucket,period) do update set n=least(safety.counters.n+1,p_maximum+1)
 returning n into c;
 return c <= p_maximum;
end $fn$;
revoke all on function safety.consume(text,integer,integer) from public,anon,authenticated;

create or replace function public.edge_request_budget(p_name text)
returns boolean language plpgsql security definer set search_path = '' as $fn$
begin
 case p_name
 when 'arcade-recap' then return safety.consume('edge:arcade-recap',1,86400);
 when 'wallet-verify' then return safety.consume('edge:wallet-hour',300,3600)
                            and safety.consume('edge:wallet-day',1000,86400);
 when 'kofi-webhook' then return safety.consume('edge:kofi-hour',300,3600)
                           and safety.consume('edge:kofi-day',1000,86400);
 else return false;
 end case;
end $fn$;
revoke all on function public.edge_request_budget(text) from public,anon,authenticated;
grant execute on function public.edge_request_budget(text) to service_role;

alter table public.leads add column if not exists brevo_attempts integer not null default 0;
alter table public.dl_signups add column if not exists consent_text text;
alter table public.dl_signups add column if not exists consent_version text;

create or replace function public.brevo_post(p_path text,p_body jsonb)
returns bigint language plpgsql security definer set search_path = '' as $fn$
declare k text; rid bigint;
begin
 if not coalesce((select enabled from safety.settings where name='brevo_sending'),false) then return null; end if;
 if p_path not in ('/contacts/doubleOptinConfirmation','/smtp/email')
    or octet_length(p_body::text)>131072 then raise exception 'Unsupported email request'; end if;
 select decrypted_secret into k from vault.decrypted_secrets where name='brevo_api_key' limit 1;
 if k is null then return null; end if;
 if not safety.consume('brevo:daily',100,86400) then return null; end if;
 select net.http_post(url:='https://api.brevo.com/v3'||p_path,body:=p_body,
  headers:=jsonb_build_object('api-key',k,'Content-Type','application/json','Accept','application/json'),
  timeout_milliseconds:=10000) into rid;
 return rid;
end $fn$;
revoke all on function public.brevo_post(text,jsonb) from public,anon,authenticated;

create or replace function public.brevo_push_lead(p_id bigint)
returns void language plpgsql security definer set search_path = '' as $fn$
declare l public.leads; c public.brevo_config; rid bigint;
begin
 if not coalesce((select enabled from safety.settings where name='brevo_sending'),false) then return; end if;
 select * into l from public.leads where id=p_id and status='new' for update;
 if not found then return; end if;
 if l.brevo_attempts>=3 then update public.leads set status='error' where id=p_id; return; end if;
 if length(coalesce(l.consent,''))<10 then return; end if;
 select * into c from public.brevo_config where lang=l.lang;
 if c.doi_template_id is null then return; end if;
 -- A depleted daily allowance is not a delivery attempt.
 if coalesce((select n from safety.counters where bucket='brevo:daily'
  and period=floor(extract(epoch from now())/86400)),0)>=100 then return; end if;
 update public.leads set brevo_attempts=brevo_attempts+1 where id=p_id;
 rid:=public.brevo_post('/contacts/doubleOptinConfirmation',jsonb_build_object(
  'email',l.email,'attributes',jsonb_build_object('FIRSTNAME',l.name,'BUSINESS_TYPE',l.btype),
  'includeListIds',jsonb_build_array(c.list_id),'templateId',c.doi_template_id,'redirectionUrl',c.redirect_url));
 if rid is not null then update public.leads set status='imported',brevo_req=rid,synced_at=now() where id=p_id; end if;
end $fn$;
revoke all on function public.brevo_push_lead(bigint) from public,anon,authenticated;

create or replace function public.brevo_sync_tick()
returns void language plpgsql security definer set search_path = '' as $fn$
declare r record;
begin
 if not coalesce((select enabled from safety.settings where name='brevo_sending'),false) then return; end if;
 update public.leads l set status='error' from net._http_response h
 where l.status='imported' and l.brevo_req=h.id and (h.status_code is null or h.status_code>=300);
 for r in select id from public.leads where status='new' and brevo_attempts<3
  and created_at<now()-interval '1 minute' order by id limit 10 loop
  perform public.brevo_push_lead(r.id);
 end loop;
end $fn$;
revoke all on function public.brevo_sync_tick() from public,anon,authenticated;

create or replace function public.dl_join(p_email text,p_role text default 'family',p_lang text default 'en',p_consent boolean default false)
returns text language plpgsql security definer set search_path = '' as $fn$
declare permission_text text;
begin
 if p_consent is not true then return 'consent_required'; end if;
 if p_email is null or char_length(p_email)>254 or p_email !~* '^[^@\s]+@[^@\s]+\.[^@\s]+$' then return 'invalid_email'; end if;
 if coalesce(p_role,'') not in ('family','professional','person','other') then p_role:='other'; end if;
 if coalesce(p_lang,'') not in ('en','nl','fr','ar') then p_lang:='en'; end if;
 perform pg_advisory_xact_lock(172991,hashtext('public.dl_signups'));
 if (select count(*) from public.dl_signups where created_at>now()-interval '1 minute')>=20
  or (select count(*) from public.dl_signups where created_at>now()-interval '1 day')>=300 then return 'busy'; end if;
 permission_text:=case p_lang
 when 'nl' then 'Ik ga ermee akkoord dat Dear Larbi mijn e-mailadres bewaart om me te informeren over nieuwe functies. Ik kan altijd vragen om verwijderd te worden.'
 when 'fr' then 'J''accepte que Dear Larbi conserve mon e-mail pour m''informer des nouvelles fonctionnalités. Je peux demander à être retiré à tout moment.'
 when 'ar' then 'أوافق على أن يحتفظ Dear Larbi ببريدي الإلكتروني لإبلاغي بالميزات الجديدة. يمكنني طلب الحذف في أي وقت.'
 else 'I agree that Dear Larbi stores my email to tell me about new features. I can ask to be removed at any time.' end;
 insert into public.dl_signups(email,role,lang,consent_text,consent_version)
 values(trim(p_email),p_role,p_lang,permission_text,'dl-email-2026-12-14')
 on conflict(lower(email)) do nothing;
 return 'ok';
end $fn$;
revoke all on function public.dl_join(text,text,text,boolean) from public;
grant execute on function public.dl_join(text,text,text,boolean) to anon,authenticated;

-- Serialize brain_ask limits.
CREATE OR REPLACE FUNCTION public.brain_ask(p_q text, p_lang text, p_page text, p_client text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  h json := coalesce(nullif(current_setting('request.headers', true), '')::json, '{}'::json);
  v_ip text := left(trim(split_part(coalesce(h->>'cf-connecting-ip', h->>'x-real-ip', h->>'x-forwarded-for', ''), ',', 1)), 64);
  q text := btrim(regexp_replace(coalesce(p_q, ''), '[[:cntrl:]]', ' ', 'g'));
  new_id bigint;
  testing boolean := session_user not in ('authenticator', 'anon', 'authenticated');  -- owner SQL tests only, never website visitors
begin
  perform pg_advisory_xact_lock(172991,hashtext('srv.ask_inbox'));
  if length(q) < 2 or length(q) > 300 or coalesce(p_client, '') !~ '^[a-z0-9]{8,32}$'
     or coalesce(p_lang, '') !~ '^[a-z]{2}$' then return jsonb_build_object('status', 'bad'); end if;
  if not srv.server_alive() then return jsonb_build_object('status', 'closed'); end if;
  if coalesce((select v from srv.settings where k = 'brain_enabled'), 'false') <> 'true' and not testing then
    return jsonb_build_object('status', 'closed');
  end if;
  if not testing and (exists (select 1 from srv.ask_inbox where (client = p_client or (v_ip <> '' and ip = v_ip)) and at > now() - interval '8 seconds')
     or (select count(*) from srv.ask_inbox where (client = p_client or (v_ip <> '' and ip = v_ip)) and at > now() - interval '1 hour') >= 30)
  then return jsonb_build_object('status', 'slow'); end if;
  if (select count(*) from srv.ask_inbox where status in ('pending', 'taken')) >= 40 then return jsonb_build_object('status', 'busy'); end if;
  insert into srv.ask_inbox(q, lang, page, client, ip) values (q, p_lang, left(coalesce(p_page, ''), 80), p_client, v_ip) returning id into new_id;
  return jsonb_build_object('status', 'queued', 'id', new_id);
end $function$
;

-- Serialize fp_limit limits.
CREATE OR REPLACE FUNCTION public.fp_limit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  perform pg_advisory_xact_lock(172991,hashtext('public.factory_packs'));
  if (select count(*) from public.factory_packs where created_at > now() - interval '1 hour') >= 40 then
    raise exception 'The hub is busy right now. Try again in a while.';
  end if;
  if (select count(*) from public.factory_packs
        where lower(nickname) = lower(new.nickname) and created_at > now() - interval '1 day') >= 5 then
    raise exception 'Max 5 packs per nickname per day.';
  end if;
  return new;
end $function$
;

-- Serialize gb_limit limits.
CREATE OR REPLACE FUNCTION public.gb_limit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare txt text := lower(new.name || ' ' || new.role || ' ' || new.recipe::text);
begin
  perform pg_advisory_xact_lock(172991,hashtext('public.garage_bots'));
  if (select count(*) from public.garage_bots where created_at > now() - interval '1 hour') >= 30 then
    raise exception 'The garage is busy right now. Try again in a while.';
  end if;
  if (select count(*) from public.garage_bots where lower(nickname) = lower(new.nickname) and created_at > now() - interval '1 day') >= 5 then
    raise exception 'Max 5 bots per nickname per day.';
  end if;
  if regexp_replace(txt, 'https?://(www\.)?geopolcoins\.xyz[^\s"]*', '', 'g') ~ '(https?://|www\.|t\.me/|discord\.gg|bit\.ly|\.ru/)' then
    raise exception 'Links are not allowed in shared bots (only geopolcoins.xyz).';
  end if;
  if txt ~ '(send me (your )?(sol|crypto|tokens)|guaranteed (profit|returns)|dm me your (seed|key))' then
    raise exception 'This bot contains words we do not allow in the community garage.';
  end if;
  new.likes := 0; new.copies := 0; new.hidden := false;
  return new;
end $function$
;

-- Serialize ho_request limits.
CREATE OR REPLACE FUNCTION public.ho_request(p_email text, p_org text, p_devices text, p_lang text, p_message text, p_consent text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  h json := coalesce(nullif(current_setting('request.headers', true), '')::json, '{}'::json);
  v_ip text := left(trim(split_part(coalesce(h->>'cf-connecting-ip', h->>'x-real-ip', h->>'x-forwarded-for', ''), ',', 1)), 64);
  e text := lower(btrim(coalesce(p_email, '')));
begin
  perform pg_advisory_xact_lock(172991,hashtext('srv.ho_requests'));
  if e !~ '^[^@\s]{1,64}@[^@\s]{1,190}\.[a-z]{2,24}$' or length(coalesce(p_consent, '')) < 10 or length(p_consent) > 400
     or coalesce(p_org, '') not in ('school', 'company', 'parent', 'other') or coalesce(p_devices, '') not in ('1-5', '6-50', '51-500', '500+')
     or coalesce(p_lang, '') not in ('en', 'nl', 'fr') then
    return 'bad';
  end if;
  if (select count(*) from srv.ho_requests where (ip = v_ip and v_ip <> '') and at > now() - interval '1 hour') >= 3
     or (select count(*) from srv.ho_requests where at > now() - interval '1 hour') >= 60 then
    return 'slow';
  end if;
  if exists (select 1 from srv.ho_requests where email = e and at > now() - interval '7 days') then return 'ok'; end if;
  insert into srv.ho_requests(email, org, devices, lang, message, consent, ip)
    values (e, p_org, p_devices, p_lang, left(btrim(regexp_replace(coalesce(p_message, ''), '[[:cntrl:]]', ' ', 'g')), 500), p_consent, v_ip);
  return 'ok';
end $function$
;

-- Serialize insert_brake limits.
CREATE OR REPLACE FUNCTION public.insert_brake()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare per_min int := TG_ARGV[0]::int; per_day int := TG_ARGV[1]::int; n int;
begin
  perform pg_advisory_xact_lock(172991,hashtext(TG_TABLE_SCHEMA||'.'||TG_TABLE_NAME));
  if coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', '') not in ('anon', 'authenticated') then return new; end if;
  execute format('select count(*) from public.%I where created_at > now() - interval ''1 minute''', TG_TABLE_NAME) into n;
  if n >= per_min then raise exception 'too many new entries, try again in a minute' using errcode = 'P0001'; end if;
  execute format('select count(*) from public.%I where created_at > now() - interval ''1 day''', TG_TABLE_NAME) into n;
  if n >= per_day then raise exception 'daily limit reached, try again tomorrow' using errcode = 'P0001'; end if;
  return new;
end $function$
;

-- Serialize raid_submit_x limits.
CREATE OR REPLACE FUNCTION public.raid_submit_x(p_hero text, p_score integer, p_time_ms integer, p_coins integer, p_deaths integer, p_lang text, p_team text DEFAULT NULL::text)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare m timestamptz := date_trunc('minute', now()); c integer; wk timestamptz := date_trunc('week', now()); r integer;
        uid uuid := auth.uid(); j jsonb := auth.jwt(); h text;
        langs text[] := array['en','nl','fr','es','pt','de','tr','id','vi','ar'];
begin
  perform pg_advisory_xact_lock(172991,hashtext('public.raid_scores'));
  if uid is null then raise exception 'login required'; end if;
  if not coalesce((select x_login from public.raid_settings where id = 1), false) then raise exception 'x login off'; end if;
  if not (coalesce(j -> 'app_metadata' -> 'providers', '[]'::jsonb) ?| array['x','twitter']) then raise exception 'not an X login'; end if;
  h := coalesce(j -> 'user_metadata' ->> 'user_name', j -> 'user_metadata' ->> 'preferred_username');
  if h is null or h !~ '^[A-Za-z0-9_]{1,15}$' then raise exception 'no X username'; end if;
  if p_hero not in ('jp','bolt') then raise exception 'bad hero'; end if;
  if p_score is null or p_score < 0 or p_score > 30000 then raise exception 'bad score'; end if;
  if p_time_ms is null or p_time_ms < 45000 or p_time_ms > 7200000 then raise exception 'bad time'; end if;
  if p_score > 1500 + (p_time_ms / 1000) * 120 then raise exception 'bad score'; end if;
  if p_team is not null and not (p_team = any(langs)) then raise exception 'bad team'; end if;
  insert into public.raid_brake(minute, n) values (m, 0) on conflict (minute) do nothing;
  update public.raid_brake set n = n + 1 where minute = m returning n into c;
  delete from public.raid_brake where minute < now() - interval '1 hour';
  if c > 60 then raise exception 'busy'; end if;
  if (select count(*) from public.raid_scores where x_uid = uid and created_at > now() - interval '1 day') >= 20 then raise exception 'limit'; end if;
  insert into public.raid_scores(handle, hero, score, time_ms, coins, deaths, lang, verified, x_uid, team)
    values (h, p_hero, p_score, p_time_ms, greatest(0, least(coalesce(p_coins, 0), 500)), greatest(0, least(coalesce(p_deaths, 0), 999)),
            case when p_lang = any(langs) then p_lang else 'en' end, true, uid, p_team);
  select count(*) + 1 into r from (select lower(handle) hh, max(score) s from public.raid_scores
     where created_at >= wk and hidden = false and verified and lower(handle) <> lower(h) group by lower(handle)) x where x.s > p_score;
  return json_build_object('rank', r, 'handle', h);
end $function$
;

-- Serialize raid_submit limits.
CREATE OR REPLACE FUNCTION public.raid_submit(p_handle text, p_hero text, p_score integer, p_time_ms integer, p_coins integer, p_deaths integer, p_lang text, p_team text DEFAULT NULL::text)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare m timestamptz := date_trunc('minute', now()); c integer; wk timestamptz := date_trunc('week', now()); r integer;
        langs text[] := array['en','nl','fr','es','pt','de','tr','id','vi','ar'];
begin
  perform pg_advisory_xact_lock(172991,hashtext('public.raid_scores'));
  if p_handle is null or p_handle !~ '^[A-Za-z0-9_]{1,15}$' then raise exception 'bad handle'; end if;
  if p_hero not in ('jp','bolt') then raise exception 'bad hero'; end if;
  if p_score is null or p_score < 0 or p_score > 30000 then raise exception 'bad score'; end if;
  if p_time_ms is null or p_time_ms < 45000 or p_time_ms > 7200000 then raise exception 'bad time'; end if;
  if p_score > 1500 + (p_time_ms / 1000) * 120 then raise exception 'bad score'; end if;
  if p_team is not null and not (p_team = any(langs)) then raise exception 'bad team'; end if;
  insert into public.raid_brake(minute, n) values (m, 0) on conflict (minute) do nothing;
  update public.raid_brake set n = n + 1 where minute = m returning n into c;
  delete from public.raid_brake where minute < now() - interval '1 hour';
  if c > 60 then raise exception 'busy'; end if;
  if (select count(*) from public.raid_scores where lower(handle) = lower(p_handle) and created_at > now() - interval '1 day') >= 20 then
    raise exception 'limit';
  end if;
  insert into public.raid_scores(handle, hero, score, time_ms, coins, deaths, lang, team)
    values (p_handle, p_hero, p_score, p_time_ms, greatest(0, least(coalesce(p_coins, 0), 500)),
            greatest(0, least(coalesce(p_deaths, 0), 999)), case when p_lang = any(langs) then p_lang else 'en' end, p_team);
  select count(*) + 1 into r from (
    select lower(handle) h, max(score) s from public.raid_scores
     where created_at >= wk and hidden = false and lower(handle) <> lower(p_handle) group by lower(handle)) x
   where x.s > p_score;
  return json_build_object('rank', r);
end $function$
;

-- Serialize start_today_tournament limits.
CREATE OR REPLACE FUNCTION public.start_today_tournament()
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  tourney_id bigint;
begin
  perform pg_advisory_xact_lock(172991,hashtext('public.tournaments'));
  select id into tourney_id from tournaments where start_date = current_date;
  if tourney_id is null then
    insert into tournaments (start_date, end_date, status)
    values (current_date, current_date + interval '1 day', 'active')
    returning id into tourney_id;
  end if;
  return tourney_id;
end;
$function$
;

-- Serialize submit_bot_request limits.
CREATE OR REPLACE FUNCTION public.submit_bot_request(p_lang text, p_name text, p_email text, p_business text, p_type text, p_message text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare m timestamptz := date_trunc('minute', now()); c integer; e text := lower(trim(coalesce(p_email, '')));
begin
  perform pg_advisory_xact_lock(172991,hashtext('public.bot_requests'));
  insert into public.requests_brake(minute, n) values (m, 0) on conflict (minute) do nothing;
  update public.requests_brake set n = n + 1 where minute = m returning n into c;
  delete from public.requests_brake where minute < now() - interval '1 hour';
  if c > 10 then raise exception 'Too many requests right now. Please try again in a few minutes.'; end if;
  if (select count(*) from public.bot_requests where created_at > now() - interval '1 day') >= 100 then
    raise exception 'We received many requests today. Please try again tomorrow.'; end if;
  if (select count(*) from public.bot_requests where email = e and created_at > now() - interval '1 day') >= 3 then
    raise exception 'You already sent a request today. We will reply by email.'; end if;
  if coalesce(p_message, '') ~* '(https?://|www\.|t\.me/|bit\.ly)' then
    raise exception 'Please leave out links; describe your business in words.'; end if;
  insert into public.bot_requests(lang, name, email, business, btype, message)
  values (p_lang, trim(p_name), e, trim(p_business), p_type, trim(coalesce(p_message, '')));
end $function$
;

-- Serialize submit_lead limits.
CREATE OR REPLACE FUNCTION public.submit_lead(p_email text, p_name text, p_type text, p_lang text, p_source text, p_consent text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare m timestamptz := date_trunc('minute', now()); c integer; e text := lower(trim(coalesce(p_email, '')));
begin
  perform pg_advisory_xact_lock(172991,hashtext('public.leads'));
  insert into public.leads_brake(minute, n) values (m, 0) on conflict (minute) do nothing;
  update public.leads_brake set n = n + 1 where minute = m returning n into c;
  delete from public.leads_brake where minute < now() - interval '1 hour';
  if c > 20 then raise exception 'Too many sign-ups right now. Please try again in a few minutes.'; end if;
  if (select count(*) from public.leads where created_at > now() - interval '1 day') >= 300 then
    raise exception 'Too many sign-ups today. Please try again tomorrow.'; end if;
  if coalesce(p_name, '') ~* '(https?://|www\.|t\.me/|bit\.ly|<)' then
    raise exception 'Please use only your first name.'; end if;
  insert into public.leads(email, name, btype, lang, source, consent)
  values (e, left(trim(coalesce(p_name, '')), 40), coalesce(nullif(p_type, ''), 'other'), p_lang, left(coalesce(nullif(p_source, ''), 'free'), 40), p_consent)
  on conflict (email) do nothing;
end $function$
;

-- Serialize tp_limit limits.
CREATE OR REPLACE FUNCTION public.tp_limit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  perform pg_advisory_xact_lock(172991,hashtext('public.team_posts'));
  if (select count(*) from public.team_posts where created_at > now() - interval '1 hour') >= 30 then
    raise exception 'The board is busy right now. Try again in a while.';
  end if;
  if (select count(*) from public.team_posts
        where lower(nickname) = lower(new.nickname) and created_at > now() - interval '1 day') >= 3 then
    raise exception 'Max 3 posts per name per day.';
  end if;
  return new;
end $function$
;

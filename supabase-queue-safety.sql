-- Serialize remaining public queue/class/log count checks. Existing limits and outputs are preserved.

CREATE OR REPLACE FUNCTION public.chat_report(p_id bigint, p_client text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  h json := coalesce(nullif(current_setting('request.headers', true), '')::json, '{}'::json);
  v_ip text := left(trim(split_part(coalesce(h->>'cf-connecting-ip', h->>'x-real-ip', h->>'x-forwarded-for', ''), ',', 1)), 64);
begin
  perform pg_advisory_xact_lock(172991,hashtext('srv.chat_reports'));
  if coalesce(p_client, '') !~ '^[a-z0-9]{8,32}$' then return 'bad'; end if;
  if not exists (select 1 from public.chat_messages where id = p_id) then return 'bad'; end if;
  if (select count(*) from srv.chat_reports where ip = v_ip and at > now() - interval '1 hour') >= 10 then return 'slow'; end if;
  if exists (select 1 from srv.chat_reports where msg_id = p_id and ip = v_ip) then return 'ok'; end if;
  insert into srv.chat_reports(msg_id, client, ip) values (p_id, p_client, v_ip) on conflict do nothing;
  if (select count(distinct coalesce(ip, client)) from srv.chat_reports where msg_id = p_id) >= 3 then
    update public.chat_messages set hidden = true where id = p_id; return 'hidden';
  end if;
  return 'ok';
end $function$
;

CREATE OR REPLACE FUNCTION public.chat_send(p_room text, p_name text, p_body text, p_client text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  h json := coalesce(nullif(current_setting('request.headers', true), '')::json, '{}'::json);
  v_ip text := left(trim(split_part(coalesce(h->>'cf-connecting-ip', h->>'x-real-ip', h->>'x-forwarded-for', ''), ',', 1)), 64);
  b text := btrim(regexp_replace(coalesce(p_body, ''), '[[:cntrl:]]', ' ', 'g'));
begin
  perform pg_advisory_xact_lock(172991,hashtext('srv.chat_inbox'));
  if p_room not in ('site', 'world') or coalesce(p_name, '') !~ '^[A-Za-z0-9 _-]{1,16}$'
     or length(b) < 1 or length(b) > 200 or coalesce(p_client, '') !~ '^[a-z0-9]{8,32}$' then return 'bad'; end if;
  if not srv.server_alive() then return 'closed'; end if;
  if exists (select 1 from srv.chat_inbox where (client = p_client or (v_ip <> '' and ip = v_ip)) and at > now() - interval '6 seconds')
     or (select count(*) from srv.chat_inbox where (client = p_client or (v_ip <> '' and ip = v_ip)) and at > now() - interval '10 minutes') >= 25
  then return 'slow'; end if;
  if (select count(*) from srv.chat_inbox where at > now() - interval '1 minute') >= 120 then return 'busy'; end if;
  insert into srv.chat_inbox(room, name, body, client, ip) values (p_room, btrim(p_name), b, p_client, v_ip);
  return 'queued';
end $function$
;

CREATE OR REPLACE FUNCTION public.exam_create()
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  h json := coalesce(nullif(current_setting('request.headers', true), '')::json, '{}'::json);
  v_ip text := left(trim(split_part(coalesce(h->>'cf-connecting-ip', h->>'x-real-ip', h->>'x-forwarded-for', ''), ',', 1)), 64);
  v_by text := case when v_ip = '' then null else srv.ho_hash('ip:' || v_ip) end;
  abc constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';   -- 32 signs, no 0/O/1/I
  b bytea; v_code text; v_key text; i integer; tries integer := 0;
begin
  perform pg_advisory_xact_lock(172991,hashtext('srv.ho_classes'));
  -- tidy first: forget who made a class after one hour; drop classes never used for 30 days or unused for 180 days
  update srv.ho_classes set made_by = null where made_by is not null and created_at < now() - interval '1 hour';
  delete from srv.ho_classes where last_used < now() - interval '180 days'
     or (last_used = created_at and created_at < now() - interval '30 days');
  if v_by is not null and (select count(*) from srv.ho_classes where made_by = v_by) >= 10 then return json_build_object('err', 'slow'); end if;
  if (select count(*) from srv.ho_classes where created_at > now() - interval '1 hour') >= 2000
     or (select count(*) from srv.ho_classes) >= 200000 then return json_build_object('err', 'slow'); end if;
  loop
    b := sha256(uuid_send(gen_random_uuid()) || uuid_send(gen_random_uuid()));   -- 32 evenly random bytes
    v_code := '';
    for i in 0..7 loop v_code := v_code || substr(abc, (get_byte(b, i) % 32) + 1, 1); end loop;
    v_key := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
    begin
      insert into srv.ho_classes(code_hash, key_hash, made_by) values (srv.ho_hash(v_code), srv.ho_hash(v_key), v_by);
      exit;
    exception when unique_violation then
      tries := tries + 1; if tries > 5 then return json_build_object('err', 'slow'); end if;
    end;
  end loop;
  return json_build_object('code', v_code, 'key', v_key);
end $function$
;

CREATE OR REPLACE FUNCTION public.server_hello(p_id text, p_token text, p_info jsonb DEFAULT '{}'::jsonb)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  h json := coalesce(nullif(current_setting('request.headers', true), '')::json, '{}'::json);
  v_ip text := trim(split_part(coalesce(h->>'cf-connecting-ip', h->>'x-real-ip', h->>'x-forwarded-for', ''), ',', 1));
  th text; r srv.servers%rowtype; res text;
begin
  perform pg_advisory_xact_lock(172991,hashtext('srv.hello_log'));
  if p_id !~ '^[a-z0-9-]{1,32}$' or length(coalesce(p_token, '')) < 32 or length(p_token) > 128 then return 'bad'; end if;
  th := encode(extensions.digest(p_token, 'sha256'), 'hex');
  select * into r from srv.servers s where s.id = p_id;
  if found and r.token_hash = th then
    update srv.servers s set last_seen = now(), ip = left(v_ip, 64),
      info = case when length(coalesce(p_info, '{}')::text) <= 4000 then coalesce(p_info, '{}') else '{}' end
    where s.id = p_id;
    return 'ok';
  end if;
  if (select count(*) from srv.hello_log where at > now() - interval '1 minute') > 30 then return 'slow'; end if;
  if not found and (select v from srv.settings where k = 'register_open') = 'true'
     and v_ip = (select v from srv.settings where k = 'allowed_ip') then
    insert into srv.servers(id, token_hash, ip, info) values (p_id, th, v_ip, '{}');
    res := 'registered';
  else
    res := 'denied';
  end if;
  insert into srv.hello_log(id, ip, result) values (left(p_id, 32), left(v_ip, 64), res);
  delete from srv.hello_log where at < now() - interval '7 days';
  return res;
end $function$
;

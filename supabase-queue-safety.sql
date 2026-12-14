-- Additive guards only: no old records are deleted and no existing public function is rewritten.
create or replace function safety.guard_queue_insert()
returns trigger language plpgsql security definer set search_path = '' as $fn$
begin
 perform pg_advisory_xact_lock(172992,hashtext(TG_TABLE_SCHEMA||'.'||TG_TABLE_NAME));
 if TG_TABLE_SCHEMA<>'srv' then raise exception 'Unsupported queue'; end if;
 case TG_TABLE_NAME
 when 'chat_inbox' then
  if (select count(*) from srv.chat_inbox where at>now()-interval '1 minute')>=120
   or exists(select 1 from srv.chat_inbox where (client=new.client or (new.ip<>'' and ip=new.ip)) and at>now()-interval '6 seconds')
   or (select count(*) from srv.chat_inbox where (client=new.client or (new.ip<>'' and ip=new.ip)) and at>now()-interval '10 minutes')>=25 then raise exception 'Chat is busy; please try later'; end if;
 when 'chat_reports' then
  if (select count(*) from srv.chat_reports where ip=new.ip and at>now()-interval '1 hour')>=10 then raise exception 'Report limit reached'; end if;
 when 'ho_classes' then
  if (new.made_by is not null and (select count(*) from srv.ho_classes where made_by=new.made_by)>=10)
   or (select count(*) from srv.ho_classes where created_at>now()-interval '1 hour')>=2000
   or (select count(*) from srv.ho_classes)>=200000 then raise exception 'Class limit reached'; end if;
 when 'hello_log' then
  if (select count(*) from srv.hello_log where at>now()-interval '1 minute')>30 then raise exception 'Registration is busy; please try later'; end if;
 else raise exception 'Unsupported queue';
 end case;
 return new;
end $fn$;
revoke all on function safety.guard_queue_insert() from public,anon,authenticated;
create trigger safety_queue_insert before insert on srv.chat_inbox for each row execute function safety.guard_queue_insert();
create trigger safety_queue_insert before insert on srv.chat_reports for each row execute function safety.guard_queue_insert();
create trigger safety_queue_insert before insert on srv.ho_classes for each row execute function safety.guard_queue_insert();
create trigger safety_queue_insert before insert on srv.hello_log for each row execute function safety.guard_queue_insert();

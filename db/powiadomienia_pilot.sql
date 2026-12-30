-- SŁUŻBA 10.7.0. Pilot listy w aplikacji. Bez zapisu do grafiku, sesji ani wysyłki.
-- Dziennik uwzględni tylko operacje od pierwszej instalacji.
create schema if not exists sluzba_alerts;
revoke all on schema sluzba_alerts from public, anon, authenticated;
create table if not exists sluzba_alerts.config (
 singleton boolean primary key default true check(singleton),
 since timestamptz not null default now(),
 public_key text check(public_key ~ '^[A-Za-z0-9_-]{87}$')
);
insert into sluzba_alerts.config(singleton) values(true) on conflict do nothing;

alter table sluzba_alerts.config enable row level security;
revoke all on sluzba_alerts.config from public,anon,authenticated;

-- Import może uzupełnić autora, czas, źródło lub wersję. Powiadomienie
-- wymaga zmiany wpisu lub jego godzin. Jawny pusty wpis to co innego niż brak wpisu.
create or replace function sluzba_alerts.entry_effect(e jsonb) returns jsonb
language sql immutable strict set search_path=pg_catalog,pg_temp as $$
 select case when e <> 'null'::jsonb then jsonb_build_array(
   upper(btrim(coalesce(e->>'code',case when jsonb_typeof(e)='string' then e#>>'{}' end,''))),
   case when h ~ '^[0-9]{1,6}([.][0-9]{1,10})?$' then h::numeric else 0 end)
 end from (select replace(btrim(e->>'hours'),',','.') as h) v
$$;

-- Tylko metadane. Nie zwracamy notatek, autora, kodów nieobecności ani migawek.
create or replace function sluzba_alerts.feed(viewer text, after_id bigint, until_id bigint)
returns table(id bigint, stamp timestamptz, category text, event text, person text,
              day text, last_day text, amount int, ref text, status text)
language sql stable set search_path=pg_catalog,pg_temp as $$
 with changes as (
   select j.id,j.batch,j.stamp,j.person,j.day_key,j.kind,j.path[4] as ref,
          j.became->>'status' as status,j.was->>'status' as prev_status,
          j.became->>'dateTo' as date_to,
          upper(btrim(coalesce(j.became->>'code',j.became#>>'{}',''))) in ('UW','UD','UT') as now_leave,
          upper(btrim(coalesce(j.was->>'code',j.was#>>'{}',''))) in ('UW','UD','UT') as was_leave
   from sluzba_quiz.journal j, sluzba_alerts.config c
   where j.id>after_id and j.id<=until_id and j.stamp>=greatest(c.since,now()-interval '7 days')
     and j.restored_from is null and j.actor not in ('system','excel',viewer)
     and j.kind in ('entries','leave','schedules','requests','swaps')
     and (j.kind not in ('entries','leave') or
       sluzba_alerts.entry_effect(j.was) is distinct from sluzba_alerts.entry_effect(j.became))
     and j.day_key ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
     and (j.kind in ('requests','swaps') or j.person is not null)
 ), workflow as (
   select j.* from changes j join public.shift_config c on c.unit_id='zmiana_1'
   where j.kind in ('requests','swaps') and j.status is distinct from j.prev_status
     and j.status in ('pending','approved','rejected')
     and exists (select from jsonb_array_elements(c.admin#>array['__sync_extra',j.kind]) r
        where r->>'id'=j.ref and r->>'status'=j.status and r->>'staffId' is not distinct from j.person)
     and not exists (select from sluzba_quiz.journal newer where newer.kind=j.kind
        and newer.path[4]=j.ref and newer.id>j.id and newer.was->>'status' is distinct from newer.became->>'status')
 ), classified as (
   select j.id,j.batch,j.stamp,j.person,j.day_key,
     case when j.now_leave and not j.was_leave then 'added'
          when j.was_leave and not j.now_leave then 'removed' else 'changed' end as change_type,
     case when j.now_leave or j.was_leave then 'leave' else 'roster' end as event,
     case when j.person=viewer then 'mine' when j.now_leave or j.was_leave then 'leave' else 'team' end as category
   from changes j where j.kind in ('entries','leave','schedules')
     and not exists (select from workflow w where w.batch=j.batch and w.person=j.person and
       ((w.person=viewer and w.kind='requests' and j.day_key between w.day_key and coalesce(nullif(w.date_to,''),w.day_key))
        or (w.kind='swaps' and w.status='approved' and w.day_key=j.day_key)))
 ), grouped as (
   select max(id) as id,max(stamp) as stamp,category,event,person,min(day_key) as day,
          max(day_key) as last_day,count(distinct day_key)::int as amount,null::text as ref,
          case when event='leave' and min(change_type)=max(change_type) then min(change_type) end as status
   from classified group by batch,category,event,person
   union all
   select id,stamp,case when status='pending' then 'approvals' when person=viewer then 'mine' else 'team' end,
      case when kind='swaps' then 'swap' else 'request' end,
      person,day_key,coalesce(nullif(date_to,''),day_key),1,ref,status
   from workflow where (status='pending' and viewer='3') or
       (status in ('approved','rejected') and person=viewer) or
       (status='approved' and kind='swaps')
 )
 select * from grouped order by id desc
$$;


-- Weryfikacja tokenu i identyfikatora konta metodą używaną przez sluzba_app_v1.
-- Bezpieczna funkcja w prywatnym schemacie, wywoływana z cienkiej warstwy RPC.
create or replace function sluzba_alerts.handle(p jsonb) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare
 who text;
 body jsonb;
begin
 if p->>'action' is distinct from 'list' or length(coalesce(p->>'token',''))<>36 then
   raise exception 'Brak dostępu' using errcode='42501';
 end if;
 begin
   who:=sluzba_quiz.session_staff((p->>'token')::uuid);
 exception when invalid_text_representation then
   raise exception 'Brak dostępu' using errcode='42501';
 end;
 if who is null or not exists(
   select from public.shift_config c, lateral jsonb_array_elements(c.crew) member
    where c.unit_id='zmiana_1' and member->>'id'=who
 ) then raise exception 'Brak dostępu' using errcode='42501';end if;
 select coalesce(jsonb_agg(to_jsonb(f)||jsonb_build_object('id',f.id::text) order by f.id desc),'[]'::jsonb)
   into body from (select * from sluzba_alerts.feed(who,0,9223372036854775807) order by id desc limit 60) f;
 return jsonb_build_object('items',body,'publicKey',null,'enabled',false,'pilot',true);
end $$;

create or replace function public.sluzba_alerts_v1(p jsonb) returns jsonb
language sql stable security invoker set search_path=pg_catalog,pg_temp as $$
 select sluzba_alerts.handle(p)
$$;
revoke all on all functions in schema sluzba_alerts from public,anon,authenticated;
grant usage on schema sluzba_alerts to anon,authenticated;
grant execute on function sluzba_alerts.handle(jsonb) to anon,authenticated;
revoke all on function public.sluzba_alerts_v1(jsonb) from public;
grant execute on function public.sluzba_alerts_v1(jsonb) to anon,authenticated;

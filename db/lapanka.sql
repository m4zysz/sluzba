-- SŁUŻBA • okresowe odczyty grafiku zadań APoż.
-- Wymaga funkcji Edge „lapanka” z sekretem LAPANKA_URL.
begin;
create extension if not exists pg_cron;
create extension if not exists pg_net with schema extensions;
create schema if not exists sluzba_excel;
revoke all on schema sluzba_excel from public, anon, authenticated;
create table if not exists sluzba_excel.sync (
  unit text primary key check (unit='zmiana_1'),
  queued timestamptz, started timestamptz, pending uuid, settings jsonb,
  checked timestamptz, last_ok timestamptz, outcome jsonb, managed jsonb not null default '{}'
);
alter table sluzba_excel.sync enable row level security;
revoke all on sluzba_excel.sync from public,anon,authenticated;
insert into sluzba_excel.sync(unit) values ('zmiana_1') on conflict do nothing;

create or replace function sluzba_excel.settings(adm jsonb) returns jsonb
language sql immutable set search_path=pg_catalog as $$
 select jsonb_build_object('year',coalesce((adm#>>'{settings,year}')::int,2027),
    'shiftNumber',coalesce((adm#>>'{settings,shiftNumber}')::int,1),
    'firstShiftDate',coalesce(adm#>>'{settings,firstShiftDate}','2027-01-03'))
$$;

-- Zlecenie jest jednorazowe i wygasa również przy niedostępności serwera Edge.
create or replace function sluzba_excel.enqueue() returns boolean
language plpgsql set search_path=pg_catalog,sluzba_excel,pg_temp as $$
declare id uuid:=gen_random_uuid();
begin
  update sync set pending=id,queued=now(),started=null
    where unit='zmiana_1' and (queued is null or queued < now()-interval '1 minute');
  if not found then return false; end if;
  perform net.http_post(
    url:='https://vcaemtwxwhiaxzwuwtcm.supabase.co/functions/v1/lapanka',
    headers:=jsonb_build_object('apikey','sb_publishable_ffNRk20jM6VHwlNzLLHQhw_nXwxKDUs',
      'Content-Type','application/json','x-lapanka-ticket',id),
    body:='{}'::jsonb,timeout_milliseconds:=45000);
  return true;
end $$;

create or replace function public.sluzba_lapanka_start(ticket uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,sluzba_excel,pg_temp as $$
declare cfg jsonb;
begin
  update sync s set started=now(), settings=sluzba_excel.settings(c.admin)
    from public.shift_config c where c.unit_id=s.unit and s.pending=ticket
    and s.started is null and s.queued>now()-interval '1 minute' returning s.settings into cfg;
  return cfg;
end $$;

-- Pod blokadą wiersza porównujemy bieżące wartości z ostatnim własnym zapisem.
-- Nieobecny arkusz, błąd pobierania lub walidacji nie powodują wyczyszczenia miesiąca.
create or replace function public.sluzba_lapanka_finish(ticket uuid,result jsonb) returns boolean
language plpgsql security definer set search_path=pg_catalog,sluzba_excel,pg_temp as $$
declare
  job sync%rowtype; cfg jsonb; adm jsonb; cells jsonb; before_cells jsonb;
  m text; incoming jsonb; k text; v text; curr text; dk date; n int; changed int:=0;
  kept jsonb:='[]'; locked jsonb:='[]'; counts jsonb:='{}'; summary jsonb;
begin
  select * into job from sync where pending=ticket and started>now()-interval '1 minute' for update;
  if not found then return false; end if;
  select admin,coalesce(lapanka,'{}') into strict adm,cells from public.shift_config
    where unit_id=job.unit for update;
  before_cells:=cells;
  cfg:=sluzba_excel.settings(adm);
  if cfg<>job.settings then
    summary:='{"error":"settings"}';
  elsif result->>'error'='source' then
    summary:='{"error":"source"}';
  elsif jsonb_typeof(result->'months') is distinct from 'object' or jsonb_typeof(result->'invalid') is distinct from 'array' then
    summary:='{"error":"format"}';
  else
    for m,incoming in select * from jsonb_each(result->'months') loop
      if m !~ '^[0-9]{4}-(0[1-9]|1[012])$' or left(m,4)<>cfg->>'year' then raise exception 'Miesiąc'; end if;
      select count(*) into n from jsonb_each_text(incoming) where value<>'';
      counts:=counts||jsonb_build_object(m,n);
      if coalesce(adm->'closedMonths'->>m,'') not in ('','false','0') then
        locked:=locked||to_jsonb(m); continue;
      end if;
      for k,v in select * from jsonb_each_text(incoming) loop
        if k !~ '^(D|PA|RAT)\|[0-9]{4}-[0-9]{2}-[0-9]{2}$' or v is null or length(v)>120 then raise exception 'Pole'; end if;
        dk:=split_part(k,'|',2)::date;
        if to_char(dk,'YYYY-MM')<>m or (dk-(cfg->>'firstShiftDate')::date)%3<>0 then raise exception 'Data'; end if;
        curr:=coalesce(cells->>k,'');
        if job.managed ? k and curr<> (job.managed->>k) then
          -- Również ręczne wymazanie pozostaje wiążące do usunięcia wpisu w Excelu.
          if curr='' and v='' then job.managed:=job.managed-k;
          else kept:=kept||to_jsonb(k); end if;
          continue;
        end if;
        if not (job.managed ? k) and trim(curr)<>'' then
          if v<>'' and v<>curr then kept:=kept||to_jsonb(k); end if;
          continue;
        end if;
        if curr=v then continue; end if;
        if v='' then
          if not (job.managed ? k) then continue; end if;
          cells:=cells-k;
          job.managed:=job.managed-k;
        else
          cells:=cells||jsonb_build_object(k,v);
          job.managed:=job.managed||jsonb_build_object(k,v);
        end if;
        changed:=changed+1;
      end loop;
    end loop;
    if cells<>before_cells then
      perform set_config('sluzba.actor','excel',true);
      update public.shift_config set lapanka=cells,updated_at=clock_timestamp() where unit_id=job.unit;
    end if;
    summary:=jsonb_build_object('year',cfg->'year','months',counts,'locked',locked,'invalid',result->'invalid','kept',kept,'changed',changed);
  end if;
  update sync set pending=null, checked=now(), managed=job.managed,outcome=summary,
    last_ok=case when summary ? 'error' or counts='{}'::jsonb then last_ok else now() end where unit=job.unit;
  return true;
end $$;

create or replace function public.sluzba_lapanka_v1(p jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,sluzba_excel,pg_temp as $$
declare actor jsonb; accepted boolean:=false; job sync%rowtype;
begin
  actor:=public.sluzba_app_v1(jsonb_build_object('action','read','token',p->>'token'));
  if actor->>'actor' is distinct from '3' or actor ? 'error' then raise exception 'Wymagany administrator.'; end if;
  if p->>'action'='refresh' then accepted:=sluzba_excel.enqueue(); end if;
  select * into strict job from sync where unit='zmiana_1';
  return jsonb_build_object('checked',job.checked,'lastOk',job.last_ok,'outcome',job.outcome,
    'accepted',accepted,'busy',job.pending is not null and job.queued>now()-interval '1 minute',
    'timeout',job.pending is not null and job.queued<=now()-interval '1 minute');
end $$;
revoke all on all functions in schema sluzba_excel from public,anon,authenticated;
revoke all on function public.sluzba_lapanka_start(uuid), public.sluzba_lapanka_finish(uuid,jsonb) from public,anon,authenticated;
grant execute on function public.sluzba_lapanka_start(uuid), public.sluzba_lapanka_finish(uuid,jsonb) to service_role;
revoke all on function public.sluzba_lapanka_v1(jsonb) from public;
grant execute on function public.sluzba_lapanka_v1(jsonb) to anon,authenticated;
select cron.schedule('sluzba-lapanka','7,37 * * * *','select sluzba_excel.enqueue()');
notify pgrst,'reload schema';
commit;

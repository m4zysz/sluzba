-- Migracja uzupełniająca moduł Testy. Wymaga sluzba_testy_v1(p jsonb) i bazy V2.
-- Dane sprzętu wstawia prywatny instalator, poza publicznym repozytorium.
begin;
create schema if not exists psp_quiz3;
revoke all on schema psp_quiz3 from public, anon, authenticated;
create table if not exists psp_quiz3.equipment (
  car text primary key, bank jsonb not null
);
create table if not exists psp_quiz3.sessions (
  id text primary key default ('v3-' || gen_random_uuid()::text),
  owner_id text not null, title text not null, created timestamptz not null default now(),
  opened boolean not null default true, started timestamptz, config jsonb not null, pools jsonb not null
);
create index if not exists quiz3_owner on psp_quiz3.sessions(owner_id,created);
create table if not exists psp_quiz3.attempts (
  sid text references psp_quiz3.sessions on delete cascade, ticket uuid not null,
  token uuid not null default gen_random_uuid(), rid uuid primary key default gen_random_uuid(),
  first_name text not null, last_name text not null, car text not null,
  paper jsonb, submitted timestamptz, seconds integer, automatic integer,
  vehicle_score integer, marks jsonb, revision integer not null default 0,
  trashed boolean not null default false, unique(sid,ticket), unique(sid,token)
);
alter table psp_quiz3.equipment enable row level security;
alter table psp_quiz3.sessions enable row level security;
alter table psp_quiz3.attempts enable row level security;
revoke all on all tables in schema psp_quiz3 from public,anon,authenticated;
-- EQUIPMENT_DATA
do $verify$
begin
  if to_regprocedure('public.sluzba_testy_v1(jsonb)') is null then
    raise exception 'Brak wymaganej funkcji sluzba_testy_v1(jsonb) w tym projekcie.';
  end if;
  if not exists (select from sluzba_quiz.app_assets where key='quiz1400v2'
      and jsonb_typeof(value::jsonb->'opened'->'items')='array') then
    raise exception 'Brak źródła pytań otwartych V2.';
  end if;
  if (select jsonb_object_agg(car,jsonb_array_length(bank->'items')) from psp_quiz3.equipment)
      is distinct from '{"250-21":214,"250-22":190,"250-25":200,"250-51":111,"mixed":25}'::jsonb then
    raise exception 'Brak kompletnej bazy sprzętu. Użyj prywatnego instalatora Sluzba-Testy-V3.sql.';
  end if;
end $verify$;
-- Oryginalny serwer nadal sprawdza profil i PIN. Sesje V2 pozostają niezależne.
create or replace function psp_quiz3.base() returns jsonb
language plpgsql set search_path=pg_catalog,psp_quiz3,pg_temp as $fn$
declare b jsonb; cars jsonb; comparison jsonb;
begin
  -- Wewnętrzna kopia do losowania i oceny. Dostęp do niej jest wyłącznie po stronie serwera.
  select value::jsonb into strict b from sluzba_quiz.app_assets where key='quiz1400v2';
  if jsonb_typeof(b->'cars') is distinct from 'array' then raise exception 'Otwórz ponownie panel Testów.'; end if;
  select jsonb_agg(bank order by car) into cars from equipment where car <> 'mixed';
  select bank into comparison from equipment where car='mixed';
  if jsonb_array_length(cars) is distinct from 4 or comparison is null then raise exception 'Brak kompletnej bazy sprzętu V3.'; end if;
  return jsonb_build_object('version',3,'cars',cars,'compare',comparison,
    'general',b->'general','opened',b->'opened','banks',coalesce(b->'banks','[]'::jsonb));
end $fn$;

-- Z działów ogólnych wyłączamy pytania o konkretne samochody w trybie jednego pojazdu.
create or replace function psp_quiz3.vehicle_specific(item jsonb) returns boolean
language sql immutable set search_path=pg_catalog as $fn$
  select concat_ws(' ',item->>'question',item->>'answers',item->>'explanation',item->>'key')
   ~* '(mercedes|scani|gc?ba|scd|250[- ]?(21|22|25|51)|pojazd|samochod|samochó|skrytk|skryte[kc]|na obu|na wszystkich)'
$fn$;

create or replace function psp_quiz3.common_items(items jsonb) returns jsonb
language sql immutable set search_path=pg_catalog as $fn$
  select coalesce(jsonb_agg(item order by i),'[]'::jsonb)
  from jsonb_array_elements(items) with ordinality as x(item,i)
  where not psp_quiz3.vehicle_specific(item)
$fn$;

-- Tak jak w V1 podgląd nie zwraca klucza. Oznaczenie pojazdu uwzględnia też tekst tego klucza.
create or replace function psp_quiz3.preview(b jsonb) returns jsonb
language sql immutable set search_path=pg_catalog as $fn$
  select jsonb_set(b,'{opened,items}',coalesce(jsonb_agg(
    (q-'key')||jsonb_build_object('vehicleSpecific',psp_quiz3.vehicle_specific(q)) order by i
  ),'[]'::jsonb))
  from jsonb_array_elements(b->'opened'->'items') with ordinality as x(q,i)
$fn$;

create or replace function psp_quiz3.open_key(q jsonb) returns text
language sql immutable set search_path=pg_catalog as $fn$
  select coalesce(nullif(q->>'key',''),nullif(q->>'model',''),nullif(q->>'answer',''),nullif(q->>'example',''),
   nullif(q->>'sample',''),nullif(q->>'modelAnswer',''),nullif(q->>'explanation',''),
   case when jsonb_typeof(q->'correct')='string' then nullif(q->>'correct','') end)
$fn$;

-- W sesji zachowujemy pełną kopię pul niezależną od późniejszych aktualizacji bazy.
create or replace function psp_quiz3.make_pools(p jsonb,b jsonb) returns jsonb
language plpgsql set search_path=pg_catalog,psp_quiz3,pg_temp as $fn$
declare mixed boolean:=(p->>'mixed')::boolean; n int; total int:=0; pool jsonb; g jsonb; extra jsonb;
  groups jsonb:='[]'; eq jsonb:='{}'; kind text; item jsonb;
begin
  if mixed is null or p->>'mode' not in ('now','end') or p->>'mode' is null or
     coalesce((p->>'time')::int,-1) not between 0 and 1440 or length(btrim(coalesce(p->>'name',''))) not between 1 and 100
     then raise exception 'Nieprawidłowa konfiguracja.'; end if;
  if p->>'equipment' is null or p->>'openCount' is null or p->>'general' is null
    then raise exception 'Niepełne ustawienia testu.'; end if;
  n:=(p->>'equipment')::int;
  if mixed then
    select jsonb_agg(q) into pool from jsonb_array_elements((b->'cars')||jsonb_build_array(b->'compare')) x,
      lateral jsonb_array_elements(x->'items') q;
    eq:=jsonb_build_object('mixed',jsonb_build_object('name','Sprzęt · wszystkie pojazdy','items',pool));
  else
    select jsonb_object_agg(c->>'car',c) into eq from jsonb_array_elements(b->'cars') c;
  end if;
  if n<0 or exists(select from jsonb_each(eq) where jsonb_array_length(value->'items') < n)
    then raise exception 'Za dużo pytań sprzętowych dla wybranego zakresu.'; end if;
  total:=n;
  if n=0 then eq:='{}'; end if;
  foreach kind in array array['general','openCount'] loop
    n:=coalesce((p->>kind)::int,0);
    if n=0 then continue; end if;
    g:=b->(case when kind='general' then 'general' else 'opened' end);
    pool:=g->'items';
    if not mixed then pool:=common_items(pool); end if;
    if n not between 1 and least(200,coalesce(jsonb_array_length(pool),0)) then raise exception 'Sprawdź liczbę pytań ogólnych i otwartych.'; end if;
    if kind='openCount' and exists(
      select from jsonb_array_elements(pool) x where coalesce(x->>'type','')<>'open' or psp_quiz3.open_key(x) is null
    ) then raise exception 'W tej bazie brakuje klucza pytań otwartych. Wyłącz ten dział przed uruchomieniem sesji.'; end if;
    groups:=groups||jsonb_build_array(jsonb_build_array(g||jsonb_build_object('items',pool),n));
    total:=total+n;
  end loop;
  for extra in select * from jsonb_array_elements(p->'groups') loop
    g:=extra->0; n:=(extra->>1)::integer; pool:=g->'items';
    if n is null or n not between 1 and coalesce(jsonb_array_length(pool),0) then raise exception 'Sprawdź dział dodatkowy.'; end if;
    if not mixed and jsonb_array_length(common_items(pool))<>jsonb_array_length(pool) then
      raise exception 'Dział dodatkowy zawiera pytania o pojazdy. Wybierz pulę mieszaną lub wyłącz ten dział.'; end if;
    for item in select * from jsonb_array_elements(pool) loop
      if item->>'type'='open' or coalesce(item->>'question','')='' or coalesce(jsonb_array_length(item->'answers'),0) not between 3 and 6
        or coalesce((item->>'correct')::int,-1) not between 0 and jsonb_array_length(item->'answers')-1
        then raise exception 'Błędne pytanie w dziale dodatkowym.'; end if;
    end loop;
    groups:=groups||jsonb_build_array(extra); total:=total+n;
  end loop;
  if total not between 1 and 2000 or total is distinct from (p->>'total')::int then raise exception 'Sprawdź liczbę pytań.'; end if;
  return jsonb_build_object('equipment',eq,'groups',groups);
end $fn$;

-- Losowanie na serwerze. Klucz i kolejność są niezmienne także po odświeżeniu.
create or replace function psp_quiz3.draw(s psp_quiz3.sessions,car text) returns jsonb
language plpgsql set search_path=pg_catalog,psp_quiz3,pg_temp as $fn$
declare pools jsonb:=s.pools->'groups'; n int:=(s.config->>'equipment')::int;
  vehicle jsonb; paper jsonb;
begin
  if n>0 then
    vehicle:=s.pools->'equipment'->(case when (s.config->>'mixed')::boolean then 'mixed' else car end);
    if vehicle is null then raise exception 'Brak pytań dla tego samochodu.'; end if;
    pools:=jsonb_build_array(jsonb_build_array(vehicle,n))||pools;
  end if;
  select jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
    'question',q->>'question','section',g->0->>'name','equipment',n>0 and pos=1,
    'type',coalesce(q->>'type','closed'),'answers',a.options,'correct',a.correct,
    'explanation',q->>'explanation','key',case when q->>'type'='open' then
      psp_quiz3.open_key(q) end
  )) order by random()) into paper
  from jsonb_array_elements(pools) with ordinality as x(g,pos)
  cross join lateral (select value q from jsonb_array_elements(g->0->'items') order by random() limit (g->>1)::int) choice
  cross join lateral (
    select jsonb_agg(answer order by j) options, max(j) filter(where k-1=(q->>'correct')::int) correct
    from (select answer,k,row_number() over(order by case when coalesce((q->>'fixed')::boolean,false)
       then k else random() end)-1 j from jsonb_array_elements(case when q->>'type'='open' then '[]'::jsonb else q->'answers' end)
       with ordinality as o(answer,k)) z
  ) a;
  if jsonb_array_length(paper) is distinct from (s.config->>'total')::int or
    exists(select from jsonb_array_elements(paper) x where case when x->>'type'='open' then coalesce(x->>'key','')='' else not x?'correct' end)
    then raise exception 'Niepełne pytania lub klucz. Sprawdź działy testu.'; end if;
  return paper;
end $fn$;

create or replace function psp_quiz3.counts(session_id text) returns jsonb
language sql set search_path=pg_catalog,psp_quiz3,pg_temp as $fn$
  select jsonb_build_object('completed',count(submitted),'trash',count(*) filter(where trashed),
    'attempts',count(paper),'waiting',count(*) filter(where paper is null)) from attempts where sid=session_id
$fn$;

create or replace function public.sluzba_testy_v3(p jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,psp_quiz3,pg_temp as $fn$
declare
  op text:=p->>'action'; session_id text:=p->>'id'; actor text:=p->>'staff'; response jsonb;
  s sessions%rowtype; a attempts%rowtype; cfg jsonb; pools jsonb; old_list jsonb; grades jsonb;
  guest boolean; q jsonb; j integer; answer jsonb; report jsonb; automatic_count int:=0; eq_score int:=0;
  elapsed int; duration int; changed int;
begin
  guest:=coalesce(op in ('join','ready','pulse','leave','confirm','submit'),false);
  if not guest then
    if coalesce(actor,'') not in ('1','2','3','6') or nullif(p->>'device','') is null then raise exception 'Otwórz panel prowadzącego.'; end if;
    -- Wyłącznie uwierzytelnienie istniejącym mechanizmem v1, bez zapisu PIN-u.
    old_list:=public.sluzba_testy_v1(jsonb_build_object('action','list','staff',actor,'device',p->'device'));
    if jsonb_typeof(old_list) is distinct from 'array' then raise exception 'Otwórz ponownie panel Testów.'; end if;
    -- Tak jak w V1 historia należy do właściciela, nawet gdy profil zmienia przypisanie.
    select h.principal::text into strict actor from sluzba_quiz.hosts h where h.staff=p->>'staff';
    if actor is null then raise exception 'Brak uprawnień prowadzącego.'; end if;
    if op='base' then return psp_quiz3.preview(psp_quiz3.base()); end if;
    if op='list' then
      select coalesce(jsonb_agg(jsonb_build_object('id',t.id,'name',t.title,'date',floor(extract(epoch from t.created)*1000),
        'opened',t.opened,'started',t.started is not null,'total',t.config->'total','lobby',true,'count',f.n,'trash',f.trash)
        order by t.created desc),'[]') into response from sessions t cross join lateral
        (select count(*) filter(where not trashed) n,count(*) filter(where trashed) trash from attempts
         where sid=t.id and submitted is not null) f where owner_id=actor;
      return response||old_list;
    end if;
    if op='create' then
      pools:=make_pools(p,psp_quiz3.base());
      cfg:=jsonb_build_object('name',btrim(p->>'name'),'version',3,'lobby',true,'total',(p->>'total')::int,
        'equipment',(p->>'equipment')::int,'mixed',(p->>'mixed')::boolean,'time',(p->>'time')::int,
        'mode',p->>'mode','openCount',(p->>'openCount')::int,'general',(p->>'general')::int);
      insert into sessions(owner_id,title,config,pools) values(actor,cfg->>'name',cfg,pools) returning id into session_id;
      return jsonb_build_object('id',session_id);
    end if;
  end if;
  if op in ('go','toggle','dropSession','ready','leave') then
    select * into s from sessions where id=session_id for update;
  else
    select * into s from sessions where id=session_id for share;
  end if;
  if s.id is null or (not guest and actor is distinct from s.owner_id) then raise exception 'Nie znaleziono testu.'; end if;
  cfg:=s.config;
  if op='join' then
    if not s.opened or s.started is not null then raise exception 'Zapisy są zamknięte.'; end if;
    select coalesce(jsonb_agg(jsonb_build_array(jsonb_build_object('name',x->0->>'name'),x->1)),'[]')
       into response from jsonb_array_elements(s.pools->'groups') x;
    return cfg||jsonb_build_object('groups',response);
  elsif op='ready' then
    if not s.opened or s.started is not null then raise exception 'Zapisy są zamknięte.'; end if;
    if (select count(*) from attempts where sid=s.id)>=500 then raise exception 'Poczekalnia jest pełna.'; end if;
    if coalesce(p->>'car','') not in ('250-21','250-22','250-25','250-51') or
       length(btrim(coalesce(p->>'first',''))) not between 1 and 60 or length(btrim(coalesce(p->>'last',''))) not between 1 and 60
       then raise exception 'Sprawdź dane i samochód.'; end if;
    insert into attempts(sid,ticket,first_name,last_name,car)
      values(s.id,(p->>'ticket')::uuid,btrim(p->>'first'),btrim(p->>'last'),p->>'car')
      on conflict (sid,ticket) do nothing;
    return '{"waiting":true}';
  elsif op='leave' and s.started is null then
    delete from attempts where sid=s.id and ticket=(p->>'ticket')::uuid;
    return '{"left":true}';
  elsif op in ('go','room') then
    if op='go' and s.started is null then
      if not s.opened or not exists(select from attempts where sid=s.id) then raise exception 'Brak uczestników lub zamknięte zapisy.'; end if;
      update sessions set opened=false,started=clock_timestamp()+interval '6 seconds' where id=s.id returning * into s;
    end if;
    select coalesce(jsonb_agg(jsonb_build_object('name',first_name||' '||last_name,'car',car) order by last_name,first_name),'[]')
      into response from attempts where sid=s.id;
    return jsonb_build_object('people',response,'started',s.started is not null,'opened',s.opened);
  elsif op='toggle' then
    if s.started is not null then raise exception 'Test już wystartował.'; end if;
    update sessions set opened=(p->>'opened')::boolean where id=s.id;
    return '{}';
  elsif op in ('inspectSession','dropSession') then
    response:=counts(s.id);
    if op='inspectSession' then return response; end if;
    if p->>'confirm' is distinct from 'USUŃ' or response is distinct from p->'counts' then raise exception 'Sprawdź ponownie stan sesji.'; end if;
    delete from sessions where id=s.id;
    return '{"deleted":true}';
  end if;
  elapsed:=floor(extract(epoch from clock_timestamp()-s.started)*1000);
  duration:=(cfg->>'time')::int*60;
  if op in ('pulse','leave') then
    select * into a from attempts where sid=s.id and ticket=(p->>'ticket')::uuid for update;
    if a.rid is null then return '{"inactive":true}'; end if;
    if a.submitted is not null then return '{"finished":true}'; end if;
    if s.started is null then return '{"waiting":true}'; end if;
    if elapsed<0 then return jsonb_build_object('delay',-elapsed); end if;
    if a.paper is null then
      update attempts set paper=draw(s,a.car) where rid=a.rid returning * into a;
    end if;
    select jsonb_agg(case when x?'pick' then x else x-'correct'-'key'-'explanation' end order by i)
      into response from jsonb_array_elements(a.paper) with ordinality as z(x,i);
    return cfg||jsonb_build_object('attempt',a.token,'elapsed',elapsed,'car',a.car,'nick',a.first_name||' '||a.last_name,'items',response);
  elsif op in ('confirm','submit') then
    select * into a from attempts where sid=s.id and token=(p->>'attempt')::uuid for update;
    if a.paper is null then raise exception 'Nie znaleziono próby.'; end if;
    if op='confirm' then
      j:=(p->>'index')::int; q:=a.paper->j;
      if cfg->>'mode'<>'now' or a.submitted is not null or j<0 or q is null or q->>'type'='open' then raise exception 'Nie można zatwierdzić tej odpowiedzi.'; end if;
      if q?'pick' then return q; end if;
      answer:=p->'pick';
      if coalesce(answer::text,'') !~ '^[0-5]$' or answer::int>=jsonb_array_length(q->'answers') then raise exception 'Wybierz odpowiedź.'; end if;
      if duration>0 and elapsed>=duration*1000 then raise exception 'Czas minął.'; end if;
      q:=q||jsonb_build_object('pick',answer);
      update attempts set paper=jsonb_set(a.paper,array[j::text],q) where rid=a.rid;
      return q;
    end if;
    if a.submitted is null then
      if jsonb_array_length(p->'picks') is distinct from jsonb_array_length(a.paper) then raise exception 'Niepełny arkusz.'; end if;
      report:='[]';
      for j in 0..jsonb_array_length(a.paper)-1 loop
        q:=a.paper->j;
        answer:=coalesce(q->'pick',p->'picks'->j,'null'::jsonb);
        if q->>'type'='open' then
          if jsonb_typeof(answer) not in ('string','null') or length(answer#>>'{}')>4000 then raise exception 'Sprawdź odpowiedź otwartą.'; end if;
        else
          if answer<>'null'::jsonb and (answer::text !~ '^[0-5]$' or answer::int>=jsonb_array_length(q->'answers'))
            then raise exception 'Nieprawidłowa odpowiedź.'; end if;
          if answer=q->'correct' then
            automatic_count:=automatic_count+1;
            if (q->>'equipment')::boolean then eq_score:=eq_score+1; end if;
          end if;
        end if;
        report:=report||jsonb_build_array(q||jsonb_build_object('pick',answer));
      end loop;
      update attempts set submitted=clock_timestamp(),paper=report,automatic=automatic_count,vehicle_score=eq_score,
        seconds=least(greatest(0,elapsed/1000),case when duration>0 then duration else elapsed/1000 end)
        where rid=a.rid returning * into a;
    end if;
    select jsonb_agg(case when x->>'type'='open' then x-'key'-'explanation'-'correct' else x end order by i)
      into response from jsonb_array_elements(a.paper) with ordinality as z(x,i);
    return jsonb_build_object('saved',true,'attempt',a.token,'items',response,'automatic',a.automatic,'seconds',a.seconds);
  end if;
  if guest then raise exception 'Nieznana operacja.'; end if;
  if op in ('results','trash') then
    select coalesce(jsonb_agg(jsonb_build_object('rid',t.rid,'first',t.first_name,'last',t.last_name,
      'nick',t.first_name||' '||t.last_name,'car',t.car,'sec',t.seconds,'equipment',cfg->'equipment',
      'date',floor(extract(epoch from t.submitted)*1000),'automatic',t.automatic,'openCount',cfg->'openCount',
      'pending',(cfg->>'openCount')::int>0 and t.marks is null,'total',(cfg->>'total')::int+(cfg->>'openCount')::int,
      'vehicleScore',t.vehicle_score,'score',t.automatic+coalesce((select sum(v::int) from jsonb_array_elements(t.marks) v),0),
      'hasPaper',true) order by t.submitted desc),'[]') into response
      from attempts t where t.sid=s.id and t.submitted is not null and t.trashed=(op='trash');
    return response;
  elsif op in ('review','paper','grade') then
    select * into a from attempts where sid=s.id and rid=(p->>'rid')::uuid and submitted is not null for update;
    if a.rid is null or (a.trashed and op<>'paper') then raise exception 'Nie znaleziono wyniku.'; end if;
    if op='grade' then
      grades:=p->'marks';
      if a.revision is distinct from (p->>'revision')::int then raise exception 'Wynik został już zmieniony. Otwórz go ponownie.'; end if;
      if jsonb_array_length(grades) is distinct from (cfg->>'openCount')::int or
         exists(select from jsonb_array_elements(grades) g where g::text not in ('0','1','2')) then raise exception 'Sprawdź punktację.'; end if;
      update attempts set marks=grades,revision=revision+1 where rid=a.rid;
      return '{"saved":true}';
    elsif op='review' then
      select jsonb_agg(jsonb_build_object('question',x->'question','answer',x->'pick','key',x->'key') order by i)
        into response from jsonb_array_elements(a.paper) with ordinality as z(x,i) where x->>'type'='open';
    else response:=a.paper;
    end if;
    return jsonb_build_object('items',response,'automatic',a.automatic,'revision',a.revision,'marks',a.marks);
  elsif op in ('remove','restore','purge') then
    if op='purge' then
      delete from attempts where sid=s.id and trashed and submitted is not null and rid::text in (select jsonb_array_elements_text(p->'ids'));
    else
      update attempts set trashed=(op='remove') where sid=s.id and submitted is not null and trashed=(op='restore')
        and rid::text in (select jsonb_array_elements_text(p->'ids'));
    end if;
    get diagnostics changed=row_count;
    return jsonb_build_object('changed',changed);
  end if;
  raise exception 'Nieznana operacja.';
end $fn$;
revoke all on function public.sluzba_testy_v3(jsonb) from public;
grant execute on function public.sluzba_testy_v3(jsonb) to anon,authenticated;
notify pgrst,'reload schema';
commit;

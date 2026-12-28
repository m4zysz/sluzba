// Uruchom node tests/lapanka_db.mjs z zainstalowanym @electric-sql/pglite.
import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "node:fs";
import assert from "node:assert/strict";
const db = new PGlite();
const sql = readFileSync(new URL("../db/lapanka.sql",import.meta.url),"utf8")
  .replace(/^create extension .*$/gm,"");
await db.exec(`
create role service_role;
create role anon;
create role authenticated;
create schema net;
create schema cron;
create function cron.schedule(text,text,text) returns int language sql as 'select 1';
create function net.http_post(url text, headers jsonb, body jsonb, timeout_milliseconds int)
 returns int language sql as 'select 1';
create function public.sluzba_app_v1(p jsonb) returns jsonb language sql as
 $$ select jsonb_build_object('actor',p->>'token') $$;
create table public.shift_config(unit_id text,admin jsonb,lapanka jsonb,updated_at timestamptz);
insert into public.shift_config values ('zmiana_1','{"closedMonths":{"2027-01":"closed"}}',
 '{"D|2027-01-03":"Pierwszy","PA|2027-02-02":"Ręczny","K|2027-02-02":"Kierowca"}',now());
`);
await db.exec(sql);
await db.exec(sql);
const query = async (q,args=[]) => (await db.query(q,args)).rows[0];
const read = () => query("select * from public.shift_config");
const status = async () => (await query("select public.sluzba_lapanka_v1($1) s",[JSON.stringify({token:"3"})])).s;
const start = async () => {
  await db.exec("update sluzba_excel.sync set queued=null; select sluzba_excel.enqueue()");
  const {pending} = await query("select pending from sluzba_excel.sync");
  const sql = "select public.sluzba_lapanka_start($1) cfg";
  assert.equal((await query(sql,[pending])).cfg.year,2027);
  assert.equal((await query(sql,[pending])).cfg,null);
  return pending;
};
const finish = async (id,result) => (await query("select public.sluzba_lapanka_finish($1,$2) ok",[id,JSON.stringify(result)])).ok;
const sync = async result => {const id=await start(); assert.ok(await finish(id,result)); assert.ok(!await finish(id,result));};
const key="D|2027-02-02", rat="RAT|2027-02-02";
const sheet = (name,person) => ({months:{"2027-01":{"D|2027-01-03":"Test"},"2027-02":{[key]:name,[rat]:person,"PA|2027-02-02":"Inny"}},invalid:[]});
await db.exec("set role anon");
await assert.rejects(query("select public.sluzba_lapanka_start(gen_random_uuid())"));
await assert.rejects(query("select public.sluzba_lapanka_finish(gen_random_uuid(),'{}')"));
await assert.rejects(query("select * from sluzba_excel.sync"));
await assert.rejects(query('select public.sluzba_lapanka_v1($1)',[JSON.stringify({token:"2"})]));
await status();
await db.exec("reset role");
await sync(sheet("Jan Nowy","Anna Nowa"));
assert.deepEqual((await read()).lapanka,{[key]:"Jan Nowy",[rat]:"Anna Nowa","D|2027-01-03":"Pierwszy","PA|2027-02-02":"Ręczny","K|2027-02-02":"Kierowca"});
assert.deepEqual((await status()).outcome.locked,["2027-01"]);
assert.deepEqual((await status()).outcome.kept,["PA|2027-02-02"]);
const first=await read();
await sync(sheet("Jan Nowy","Anna Nowa"));
assert.equal((await status()).outcome.changed,0);
await sync({error:"source"});
await sync({months:{},invalid:["2027-02"]});
assert.deepEqual(await read(),first);
await sync(sheet("Jan Inny",""));
assert.equal((await read()).lapanka[key],"Jan Inny");
assert.equal((await read()).lapanka[rat],undefined);
await db.exec(`update public.shift_config set lapanka=lapanka-'D|2027-02-02'`);
await sync(sheet("Jan Inny","Anna Nowa"));
assert.equal((await read()).lapanka[key],undefined);
await db.exec(`update public.shift_config set lapanka=lapanka||'{"RAT|2027-02-02":"Zmiana ręczna"}'::jsonb`);
await sync(sheet("",""));
assert.equal((await read()).lapanka[rat],"Zmiana ręczna");
const id=await start();
await db.exec(`update public.shift_config set admin='{"settings":{"year":2028}}'`);
await finish(id,sheet("Obcy",""));
assert.equal((await status()).outcome.error,"settings");
assert.equal((await read()).lapanka[key],undefined);
console.log("OK • uprawnienia, blokady, zmiana miesiąca, poprawki, usunięcia, błędy i powtórzenie importu");
await db.close();

// Jedno wywołanie na zlecenie bazy. Żadne dane z Excela nie wracają w odpowiedzi HTTP.
import { unzipSync, strFromU8 } from "npm:fflate@0.8.4";
import { XMLParser, XMLValidator } from "npm:fast-xml-parser@5.12.2";

const months = "styczen luty marzec kwiecien maj czerwiec lipiec sierpien wrzesien pazdziernik listopad grudzien".split(" ");
const weekdays = "niedziela poniedzialek wtorek sroda czwartek piatek sobota".split(" ");
const clean = v => String(v ?? "").replace(/\s+/gu, " ").trim();
const fold = v => clean(v).toLowerCase().replace(/ł/g,"l").normalize("NFD").replace(/\p{M}/gu,"");
const array = v => v == null ? [] : Array.isArray(v) ? v : [v];
const two = n => String(n).padStart(2, "0");
const stringValue = v => typeof v === "object" ? v?.["#text"] ?? "" : v ?? "";
const rich = v => v?.r ? array(v.r).map(r => stringValue(r.t)).join("") : stringValue(v?.t);
function ensure(ok, code = "format") { if (!ok) throw new Error(code); }

export async function download(link) {
  let url = new URL(link);
  const origin = "https://sgsp-my.sharepoint.com";
  ensure(url.pathname.startsWith("/:x:/") && url.origin === origin, "source");
  url.searchParams.set("download", "1");
  const jar = new Map(), signal = AbortSignal.timeout(22000);
  const maxBytes = 8 * 1024 * 1024;
  for (let hop = 0; hop < 5; hop++) {
    // SharePoint wystawia ciasteczko dostępu dla udostępnionego linku przed przekierowaniem.
    ensure(url.origin === origin && !url.username && !url.password, "source");
    const headers = new Headers({"Cache-Control":"no-cache"});
    if (jar.size) headers.set("Cookie", [...jar.values()].join("; "));
    const res = await fetch(url, {redirect:"manual", signal, headers});
    if ([301,302,303,307,308].includes(res.status)) {
      await res.body?.cancel();
      const next = res.headers.get("location");
      ensure(next, "source");
      for (const raw of res.headers.getSetCookie()) {
        const pair = raw.split(";")[0];
        jar.set(pair.split("=")[0], pair);
      }
      url = new URL(next, url);
      continue;
    }
    ensure(res.ok && res.body && Number(res.headers.get("content-length")) <= maxBytes,"source");
    const chunks = [];
    let size = 0;
    for await (const chunk of res.body) {
      size += chunk.length;
      ensure(size <= maxBytes, "source");
      chunks.push(chunk);
    }
    const bytes = new Uint8Array(await new Blob(chunks).arrayBuffer());
    ensure(bytes[0] === 80 && bytes[1] === 75, "source");
    return bytes;
  }
  throw new Error("source");
}

function readWorkbook(bytes) {
  let total = 0;
  const files = unzipSync(bytes, {filter: file => {
    if (!/^xl\/(?:workbook\.xml|_rels\/workbook\.xml\.rels|sharedStrings\.xml|worksheets\/sheet\d+\.xml)$/.test(file.name)) return false;
    total += file.originalSize;
    ensure(total <= 24 * 1024 * 1024);
    return true;
  }});
  // Część edytorów zapisuje polskie litery jako numeryczne encje XML (np. &#324;).
  const parser = new XMLParser({ignoreAttributes:false, removeNSPrefix:true,
    parseTagValue:false, trimValues:false, htmlEntities:true});
  function xml(path) {
    ensure(files[path]);
    const raw = strFromU8(files[path]);
    ensure(!/<!DOCTYPE|<!ENTITY/i.test(raw) && XMLValidator.validate(raw) === true);
    return parser.parse(raw);
  }
  const rels = new Map(array(xml("xl/_rels/workbook.xml.rels").Relationships.Relationship)
    .filter(r => r["@_Type"].endsWith("/worksheet") && !r["@_TargetMode"])
    .map(r => [r["@_Id"],r["@_Target"].replace(/^\/?(xl\/)?/,"xl/")]));
  const strings = files["xl/sharedStrings.xml"] ? array(xml("xl/sharedStrings.xml").sst.si).map(rich) : [];
  function rows(sheet) {
    const path = rels.get(sheet["@_id"]);
    return array(xml(path).worksheet.sheetData.row).map(row => {
      const result = {};
      for (const cell of array(row.c)) {
        const col = /^([A-F])\d+$/.exec(cell["@_r"])?.[1];
        if (!col) continue;
        const t = cell["@_t"], v = cell.v;
        ensure(t !== "e" && (cell.f == null || v != null));
        const val = t === "s" ? strings[v] : t === "inlineStr" ? rich(cell.is) : v ?? "";
        ensure(typeof val === "string");
        result[col] = clean(val);
      }
      return result;
    });
  }
  return {sheets:array(xml("xl/workbook.xml").workbook.sheets.sheet), rows};
}

// Zmienione nagłówki, nieukończona kopia poprzedniego miesiąca lub błędna rotacja
// wykluczają całą kartę. Brak karty nigdy nie jest poleceniem usunięcia danych.
export function readMonth(rows, year, month, settings) {
  const head = rows.findIndex(r => fold(r.A)==="dzien" && fold(r.B)==="dzien tygodnia"
    && fold(r.C).includes("dowodca sekcji") && /dyzurny.*ssk/.test(fold(r.D)) && fold(r.E).startsWith("ratownik"));
  ensure(head >= 0);
  const anchor = Date.parse(settings.firstShiftDate+"T00:00:00Z");
  const shift = Number(settings.shiftNumber);
  ensure(Number.isFinite(anchor) && [1,2,3].includes(shift));
  const days = new Date(Date.UTC(year,month,0)).getUTCDate();
  const data = rows.slice(head+1).filter(r => /^\d+$/.test(r.A));
  ensure(data.length === days);
  const hasShift = fold(rows[head].F) === "zmiana" || data.some(r => /^\d+$/.test(r.F));
  const cells = {};
  data.forEach((row,i) => {
    const day = i+1, date = new Date(Date.UTC(year,month-1,day));
    ensure(Number(row.A) === day && fold(row.B) === weekdays[date.getUTCDay()]);
    const offset = ((date.getTime()-anchor)/86400000 % 3 + 3) % 3;
    if (hasShift) ensure(Number(row.F) === (shift-1+offset)%3+1);
    if (offset !== 0) return;
    for (const [col,role] of [["C","D"],["D","PA"],["E","RAT"]]) {
      let name = clean(row[col]);
      if (/^[-–—]+$/.test(name)) name = "";
      // Literówka w stopniu typu „asp, …” nie może stworzyć drugiego łapankowego.
      name = name.replace(/^((?:mł|st|asp|kpt|bryg|sekc|ogn|str))[,] /i, "$1. ");
      ensure(!name || (name.length <= 120 && /^[\p{L}][\p{L}\p{M} .’'‑–-]+$/u.test(name) && name.includes(" ")));
      cells[role+"|"+year+"-"+two(month)+"-"+two(day)] = name;
    }
  });
  return cells;
}

export function parseWorkbook(bytes, settings) {
  const book = readWorkbook(bytes), targets = new Map(), results = {}, invalid = [];
  for (const sheet of book.sheets) {
    const match = /^sluzby ([a-z]+) (\d{4})$/.exec(fold(sheet["@_name"]));
    if (!match || +match[2] !== settings.year) continue;
    const month = months.indexOf(match[1])+1;
    if (month) targets.set(month, targets.has(month) ? null : sheet);
  }
  for (const [month, sheet] of targets) {
    const id = settings.year+"-"+two(month);
    try {
      ensure(sheet && (!sheet["@_state"] || sheet["@_state"] === "visible"));
      results[id] = readMonth(book.rows(sheet), settings.year, month, settings);
    } catch { invalid.push(id); }
  }
  return {months:results, invalid};
}

export async function handle(request) {
  const reply = (status) => new Response(null,{status});
  if (request.method !== "POST") return reply(405);
  const ticket = request.headers.get("x-lapanka-ticket");
  if (!/^[\da-f]{8}-(?:[\da-f]{4}-){3}[\da-f]{12}$/.test(ticket)) return reply(403);
  const key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  async function rpc(name, data) {
    const r = await fetch(Deno.env.get("SUPABASE_URL")+"/rest/v1/rpc/sluzba_lapanka_"+name,{
      method:"POST",signal:AbortSignal.timeout(8000),
      headers:{"Content-Type":"application/json",apikey:key,Authorization:"Bearer "+key},
      body:JSON.stringify({ticket,...data})
    });
    ensure(r.ok,"db");
    return await r.json();
  }
  try {
    const settings = await rpc("start",{});
    if (!settings) return reply(403);
    let result;
    try {
      const bytes = await download(Deno.env.get("LAPANKA_URL"));
      try { result = parseWorkbook(bytes,settings); } catch { result = {error:"format"}; }
    } catch { result = {error:"source"}; }
    return reply(await rpc("finish",{result}) ? 204 : 409);
  } catch { return reply(503); }
}
if (import.meta.main || Deno.env.get("SUPABASE_URL")) Deno.serve(handle);

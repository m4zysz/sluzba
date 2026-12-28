// deno test --allow-env=SUPABASE_URL tests/lapanka_test.js
import { zipSync, strToU8 } from "npm:fflate@0.8.4";
import { parseWorkbook, download, handle } from "../supabase/functions/lapanka/index.js";

const cfg = {year:2027, firstShiftDate:"2027-01-03", shiftNumber:1};
function check(condition) { if (!condition) throw Error("Nieoczekiwany wynik"); }
const weekdays = "niedziela poniedziałek wtorek środa czwartek piątek sobota".split(" ");
function xml(month, shifts=true) {
  function row(n, values) {
    return '<row r="'+n+'">'+values.map((v,i)=>{
      const ref=String.fromCharCode(65+i)+n;
      if (v===null) return '<c r="'+ref+'" t="s"><v>0</v></c>';
      if (typeof v==="number") return '<c r="'+ref+'"><v>'+v+'</v></c>';
      return '<c r="'+ref+'" t="inlineStr"><is><t>'+v+'</t></is></c>';
    }).join("")+'</row>';
  }
  const header = row(5,["Dzień ","Dzień tygodnia","Nieetatowy dowódca sekcji","Nieetatowy dyżurny\nSSK JRG","Ratownik w JRG APoż"]);
  const days = new Date(Date.UTC(2027,month,0)).getUTCDate();
  const data = Array.from({length:days},(_,i)=>{
    const date=new Date(Date.UTC(2027,month-1,i+1));
    const shift=((date-Date.UTC(2027,0,3))/86400000+3)%3+1;
    return row(i+7,[i+1,weekdays[date.getUTCDay()],null,"Jan\u00a0  Testowy","Anna Nowa",shifts?shift:""]);
  });
  return "<worksheet><sheetData>"+header+data.join("")+row(48,["","","","",4,1])+"</sheetData></worksheet>";
}
function book(sheets) {
  const zip={
    "xl/workbook.xml":strToU8('<workbook xmlns:r="r"><sheets>'+sheets.map(([name],i)=>'<sheet name="'+name+'" r:id="r'+i+'"/>').join("")+'</sheets></workbook>'),
    "xl/_rels/workbook.xml.rels":strToU8('<Relationships>'+sheets.map((_,i)=>'<Relationship Id="r'+i+'" Type="a/worksheet" Target="/xl/worksheets/sheet'+(20-i)+'.xml"/>').reverse().join("")+'</Relationships>'),
    "xl/sharedStrings.xml":strToU8('<sst><si><r><t>mł. kpt. </t></r><r><t>Jan Nowy</t></r></si></sst>')
  };
  sheets.forEach(([,data],i)=>zip["xl/worksheets/sheet"+(20-i)+".xml"]=strToU8(data));
  return zipSync(zip);
}
const jan = ["SŁUŻBY  styczeń 2027 ",xml(1,false)];
const feb = ["służby luty 2027",xml(2)];
Deno.test("nowy miesiąc, kolejność i pomijanie dyżurów oraz innych lat",()=>{
  const parsed=parseWorkbook(book([["dyżury luty 2027",xml(2)],feb,["służby luty 2026",xml(2)],jan]),cfg);
  check(parsed.invalid.length===0 && Object.keys(parsed.months).length===2);
  const a=parsed.months["2027-01"],b=parsed.months["2027-02"];
  check(Object.keys(a).length===30 && a["D|2027-01-03"]==="mł. kpt. Jan Nowy");
  check(!b["D|2027-02-01"] && b["PA|2027-02-02"]==="Jan Testowy" && b["RAT|2027-02-02"]==="Anna Nowa");
  check(Object.keys(b).length===27 && !b["K|2027-02-02"]);
});
Deno.test("polskie litery zapisane jako numeryczne encje XML",()=>{
  const encoded = s => s.replace(/[^\x00-\x7F]/g, c => "&#"+c.codePointAt(0)+";");
  const b=parseWorkbook(book([[encoded(feb[0]),encoded(feb[1].replaceAll("Anna Nowa","Anna Łącka"))]]),cfg);
  check(b.months["2027-02"]?.["RAT|2027-02-02"]==="Anna Łącka");
});
Deno.test("ustawienia drugiej zmiany i puste wpisy",()=>{
  const parsed=parseWorkbook(book([[feb[0],feb[1].replaceAll("Anna Nowa"," — ")]]),{...cfg,firstShiftDate:"2027-01-04",shiftNumber:2});
  const b=parsed.months["2027-02"];
  check(b["RAT|2027-02-03"]==="" && !b["D|2027-02-02"] && !!b["D|2027-02-03"]);
});
Deno.test("niepełna kopia, błędna rotacja, data, nagłówek lub duplikat blokują tylko tę kartę",()=>{
  for (const bad of [[feb,feb], ...[xml(1),feb[1].replace('r="F7"><v>3','r="F7"><v>2'),
    feb[1].replace("poniedziałek","sobota"),feb[1].replace("Ratownik","Kierowca")].map(s=>[[feb[0],s]])]) {
    const p=parseWorkbook(book([jan,...bad]),cfg);
    check(p.invalid.join()==="2027-02" && Object.keys(p.months).join()==="2027-01");
  }
});
Deno.test("brak zlecenia nie daje dostępu. Przekierowanie poza SharePoint przerywa pobieranie",async()=>{
  check((await handle(new Request("https://example.test/",{method:"POST"}))).status===403);
  const original=globalThis.fetch;
  try {
    let calls=0;
    globalThis.fetch=async()=>{calls++;return Response.redirect("https://example.test/");};
    let failed=false;
    try{await download("https://sgsp-my.sharepoint.com/:x:/example");}catch{failed=true;}
    check(failed && calls===1);
  } finally {globalThis.fetch=original;}
});

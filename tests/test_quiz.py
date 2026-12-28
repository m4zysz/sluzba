"""Testy offline. Uruchom python3 -m unittest discover -s tests z Playwright i Chromium."""
import csv
import shutil
import unittest
from pathlib import Path

from playwright.sync_api import sync_playwright


class QuizTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.pw = sync_playwright().start()
        cls.browser = cls.pw.chromium.launch(executable_path=shutil.which("chromium"))
        cls.html = (Path(__file__).resolve().parents[1] / "testy.html").read_bytes()

    @classmethod
    def tearDownClass(cls):
        cls.browser.close()
        cls.pw.stop()

    def setUp(self):
        page = self.page = self.browser.new_page(viewport={"width": 390, "height": 844})
        self.addCleanup(page.close)
        page.route("**/*", lambda route: route.abort())
        page.route("https://quiz.test/", lambda r: r.fulfill(body=self.html, content_type="text/html"))
        page.add_init_script("window.supabase = {}")
        page.goto("https://quiz.test/")
        self.assertIn("Testy wiedzy", page.locator("body").inner_text())

    def test_resume(self):
        page = self.page
        start = """random => {
          Math.random = () => random;
          const items = Array.from({length: 6}, (_, i) =>
            ({question:'Pytanie '+i,answers:['A','B','C'],correct:1}));
          exam({attempt:'abc',groups:[[{name:'Pula',items},3]]},'Test',false);
        }"""
        page.evaluate(start, 0)
        page.locator(".answer").first.click()
        page.locator("#next").click()
        page.locator(".answer").last.click()
        before = page.locator("#view").inner_text()
        state = page.evaluate("sessionStorage.getItem('answers:abc')")
        page.reload()
        page.evaluate(start, 0.99)
        self.assertEqual(page.locator("#view").inner_text(), before)
        self.assertEqual(page.evaluate("sessionStorage.getItem('answers:abc')"), state)
        self.assertEqual(page.locator(".answer").last.get_attribute("aria-pressed"), "true")

    def test_open_question(self):
        start = """() => exam({attempt:'abc',groups:[[{name:'Opis',
          items:[{question:'Opisz',type:'open'}]},1]]},'Test',false)"""
        self.page.evaluate(start)
        self.page.fill("#written", "Odpowiedź")
        self.page.reload()
        self.page.evaluate(start)
        self.assertEqual(self.page.input_value("#written"), "Odpowiedź")

    def test_csv_import(self):
        for letters in ("ABC", "ABCD", "ABCDE", "ABCDEF"):
            fields = ";".join(letters)
            data = f'id;question;{fields};correct;explanation\n1;"Co; gdzie?";{fields};{letters[-1]};Opis'
            item = self.page.evaluate("data => parse(data,'pytania.csv')[0]", data)
            self.assertEqual(item["correct"], len(letters) - 1)
            self.assertEqual(item["answers"], list(letters))
            self.assertEqual(item["explanation"], "Opis")

    def test_legacy_export(self):
        with self.page.expect_download() as download:
            self.page.evaluate("""() => exportResults([{nick:'Test',score:17,vehicleScore:14,
                total:20,sec:123,date:100000}], 'demo')""")
        with download.value.path().open(encoding="utf-8-sig") as file:
            row = next(csv.DictReader(file, delimiter=";"))
        self.assertEqual(row["Pozostałe zamknięte"], "3")
        self.assertEqual(row["Maks. otwarte"], "0")
        self.assertNotIn("NaN", row.values())

    def test_limits(self):
        self.page.evaluate("""()=>{
          api=async()=>[];
          const bank={name:'Pula',items:[{},{}]};
          init({cars:Array(4).fill(bank),banks:[],compare:bank,general:bank,opened:bank});
        }""")
        self.assertEqual(self.page.input_value("#scope"), "car")
        self.page.select_option("#scope", "all")
        self.assertEqual(self.page.locator("#equipment").get_attribute("max"), "10")
        self.page.select_option("#scope", "car")
        self.assertEqual(self.page.locator("#equipment").get_attribute("max"), "2")
        self.assertFalse(self.page.evaluate("recount()"))
        self.page.fill("#equipment","2")
        self.assertTrue(self.page.evaluate("recount()"))

    def test_legacy_resume(self):
        self.page.evaluate("""()=>{
          sessionStorage.setItem('answers:old', JSON.stringify({'0:2':0,'0:4':null}));
          const items=Array.from({length:6},(_,i)=>({question:'Q'+i,answers:['A','B','C'],correct:1}));
          exam({attempt:'old',groups:[[{name:'Pula',items},2]]},'Test',false);
        }""")
        self.assertEqual(self.page.locator("h2").inner_text(), "Q4")
        saved = self.page.evaluate("JSON.parse(sessionStorage.getItem('answers:old'))")
        self.assertIn([2, 0], [[r[1], r[3]] for r in saved["rows"]])

    def test_submission_retry(self):
        page = self.page
        page.evaluate("""()=>{
          window.sent=[];
          api=async body=>{
            sent.push(body);
            if(sent.length===1)throw Error('Offline');
            return {saved:true,attempt:body.attempt};
          };
          const items=[{question:'Q',answers:['A','B','C'],fixed:true,correct:1}];
          exam({id:'demo',attempt:'abc',groups:[[{name:'Pula',items},1]]},'Test',false);
        }""")
        page.locator(".answer").nth(1).click()
        page.locator("#next").click()
        self.assertIsNotNone(page.evaluate("localStorage.getItem('pending:demo')"))
        page.get_by_text("Ponów teraz").click()
        self.assertIn("Wynik zapisany", page.locator("#delivery").inner_text())
        self.assertIsNone(page.evaluate("localStorage.getItem('pending:demo')"))
        self.assertEqual(page.evaluate("sent.map(s=>s.picks)"), [[[0, 0, 1]]] * 2)

    def test_vehicle_bank_independent_of_order(self):
        page = self.page
        page.evaluate("""()=>{
          api=async()=>[];
          const cars=['250-25','250-21','250-51','250-22'].map(car=>({car,name:car,
            items:[{question:car,answers:['A','B','C'],correct:1}]}));
          const general={items:[{question:'Pierwsza pomoc'},{question:'Na obu Scaniach?'}]};
          init({version:3,cars,banks:[],general,opened:{items:[]},compare:{items:[]}});
        }""")
        self.assertEqual(page.locator("#general").get_attribute("max"), "1")
        for car in ("250-21", "250-22", "250-25", "250-51"):
            page.fill("#equipment", "1")
            page.click("#preview")
            page.fill("#first", "Test")
            page.fill("#last", "Osoba")
            page.check(f'[value="{car}"]')
            page.click("form button")
            self.assertEqual(page.locator("h2").inner_text(), car)
            page.locator(".answer").first.click()
            page.click("#next")
            page.click("#back")
        page.select_option("#scope", "all")
        self.assertEqual(page.locator("#general").get_attribute("max"), "2")
        self.assertEqual(page.locator("#equipment").get_attribute("max"), "4")

    def test_vehicle_reference_in_hidden_key(self):
        page = self.page
        page.evaluate("""()=>{
          api=async()=>[];
          const cars=numbers.map(car=>({car,name:car,items:[]}));
          const opened={items:[{question:'Opis',type:'open',vehicleSpecific:true},
            {question:'Pomoc',type:'open',vehicleSpecific:false}]};
          init({version:3,cars,banks:[],general:{items:[]},opened,compare:{items:[]}});
        }""")
        self.assertEqual(page.locator("#openCount").get_attribute("max"), "1")
        self.assertEqual(page.evaluate("scoped(source.opened).items[0].question"), "Pomoc")
        page.select_option("#scope", "all")
        self.assertEqual(page.locator("#openCount").get_attribute("max"), "2")

    def test_feedback_after_next_and_resume(self):
        page = self.page
        start = """()=> {
          const items=['Jeden','Dwa'].map(question=>({question,answers:['Alfa','Beta','Gamma'],
              fixed:true,correct:1,explanation:'Opis wyniku'}));
          exam({attempt:'opinia',groups:[[{name:'Pula',items},2]],mode:'now'},'Test',false);
        }"""
        page.evaluate(start)
        self.assertTrue(page.locator("#next").is_disabled())
        page.locator(".answer").nth(1).click()
        page.locator(".answer").last.click()
        self.assertNotIn("Opis wyniku", page.locator("#view").inner_text())
        self.assertEqual(page.locator(".answer.selected").count(), 1)
        page.reload()
        page.evaluate(start)
        self.assertEqual(page.locator(".answer:disabled,.good,.bad").count(), 0)
        page.click("#next")
        status = page.locator('[role=status]').inner_text()
        self.assertIn("Pytanie 1", status)
        self.assertIn("Gamma", status)
        self.assertIn("Beta", status)
        self.assertIn("Opis wyniku", status)
        self.assertEqual(page.locator(".answer.selected").count(), 0)

    def test_end_mode_no_early_feedback(self):
        page = self.page
        page.evaluate("""()=>{
          const items=['Q1','Q2'].map(question=>({question,answers:['One','Two','Three'],
              fixed:true,correct:0,explanation:'Wynik końcowy'}));
          exam({groups:[[{name:'Pula',items},2]],mode:'end'},'Test',true);
        }""")
        for _ in range(2):
            page.locator(".answer").first.click()
            self.assertNotIn("Wynik końcowy", page.locator("#view").inner_text())
            page.click("#next")
        self.assertIn("2 / 2 pkt",page.locator("#view").inner_text())
        self.assertEqual(page.locator("#submittedPaper article").count(), 2)

    def test_remote_confirmation_retry(self):
        page = self.page
        page.evaluate("""()=>{
          window.calls=[];
          api=async body=>{
            calls.push(body);
            if(calls.length===1)throw Error('Offline');
            return {correct:2,pick:body.pick};
          };
          const items=['Q1','Q2'].map(question=>({question,answers:['One','Two','Three']}));
          exam({version:3,attempt:'quiz',id:'v3-test',total:2,items,mode:'now'},'Test',false);
        }""")
        page.locator(".answer").first.click()
        self.assertEqual(page.evaluate("calls.length"), 0)
        page.click("#next")
        self.assertEqual(page.locator("#stepError").inner_text(),"Offline")
        page.click("#next")
        self.assertEqual(page.evaluate("calls.map(c=>[c.index,c.pick])"), [[0,0],[0,0]])
        self.assertIn("Three", page.locator('[role=status]').inner_text())
        self.assertEqual(page.locator("h2").inner_text(),"Q2")

    def test_instructor_paper_and_grades(self):
        page = self.page
        page.evaluate("""()=>{
          api=async ({action})=>{
            if(action==='results')return [{rid:'r',nick:'Uczestnik',car:'250-21',score:2,total:4,
              date:1000,sec:40,equipment:2,openCount:1,hasPaper:true}];
            if(action==='paper')return {automatic:0,marks:[2],items:[
             {question:'Zamknięte',answers:['Pierwsza','Druga','Trzecia'],correct:1,pick:0},
             {question:'Pominięte',answers:['A','B','C'],correct:0,pick:null},
             {question:'Opis',type:'open',pick:'<img src=x>',key:'Klucz testowy'}]};
          };
          watch('v3-test');
        }""")
        page.click("[data-paper]")
        self.assertIn("Pierwsza",page.locator("#paper div.bad").inner_text())
        self.assertIn("Druga",page.locator("#paper div.good").first.inner_text())
        self.assertIn("Brak odpowiedzi",page.locator("#paper").inner_text())
        self.assertIn("2 / 2 pkt",page.locator("#paper").inner_text())
        self.assertIn("Klucz testowy",page.locator("#paper").inner_text())
        self.assertIn("<img src=x>",page.locator("#paper").inner_text())
        self.assertEqual(page.locator("#paper img").count(),0)

    def test_expiry_submits_once(self):
        self.page.evaluate("""()=>{
          window.outbox=[];
          const items=[{question:'Q1',answers:['A','B','C']},{question:'Q2',type:'open'}];
          api=async body=>{outbox.push(body);return {saved:true,attempt:body.attempt,items:
            [{...items[0],correct:1,pick:null},items[1]],automatic:0,seconds:60}};
          exam({version:3,attempt:'expired',id:'v3-time',total:2,time:1,elapsed:61000,items},'Test',false);
          document.dispatchEvent(new Event('visibilitychange'));
        }""")
        self.assertIn("Czas minął",self.page.locator("#view").inner_text())
        self.assertEqual(self.page.evaluate("outbox.map(x=>x.picks)"),[[None,None]])

    def test_v2_scope_preserves_indices_and_blocks_other_cars(self):
        actual = self.page.evaluate("""()=>{
          const bank={name:'GBA Scania',items:['GCBA Scania','GBA Scania',
           'Obie Scanie','SCD 30','Mercedes','Pytanie ogólne'].map(question=>({question}))};
          return [legacyIndices(bank,'250-21',true),legacyIndices(bank,'250-22',true),
            legacyIndices(bank,'250-21',false)];
        }""")
        self.assertEqual(actual, [[1,5],[],[0,1,2,3,4,5]])

    def test_v2_compatibility_only_retries_read(self):
        result = self.page.evaluate("""async()=>{
          const calls=[];
          service={rpc:(name,{p})=>({abortSignal:async()=>{
            calls.push([name,p.version]);
            return name.endsWith('v3')?{error:{code:'PGRST202'}}:{data:{version:2}};
          }})};
          const base=await api({action:'base',version:3});
          try{await api({action:'create',version:3})}catch{}
          return [base.version,calls];
        }""")
        self.assertEqual(result,[2,[["sluzba_testy_v3",3],["sluzba_testy_v1",2],["sluzba_testy_v3",3]]])

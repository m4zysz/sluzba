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

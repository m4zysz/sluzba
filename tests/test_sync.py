"""Synchronizacja grafiku w Chromium, z lokalnym odpowiednikiem API."""
import re
import shutil
import unittest
from pathlib import Path

from playwright.sync_api import sync_playwright


class SyncTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.pw = sync_playwright().start()
        cls.browser = cls.pw.chromium.launch(executable_path=shutil.which("chromium"))
        source = (Path(__file__).resolve().parents[1] / "index.html").read_text()
        cls.script, = [s for s in re.findall(r"<script>(.*?)</script>", source, re.S)
                       if "window.__startSluzba=" in s]

    @classmethod
    def tearDownClass(cls):
        cls.browser.close()
        cls.pw.stop()

    def setUp(self):
        page = self.page = self.browser.new_page()
        self.addCleanup(page.close)
        page.route("**/*", lambda route: route.abort())
        page.route("https://sync.test/", lambda r: r.fulfill(body="<body></body>", content_type="text/html"))
        page.goto("https://sync.test/")
        page.evaluate("""() => {
          window.row = {actor:'test', updated_at:'v1', admin:{__sync_extra:{entries:{}}}};
          window.rpc = async () => ({data:row});
          window.supabase = {createClient:() => ({rpc:(_, {p}) => rpc(p)})};
          localStorage.setItem('sluzba-session-v1','demo');
          localStorage.setItem('sluzba_psp_zm1_device_v8',JSON.stringify({userId:'test'}));
          window.refresh = () => document.querySelector('[data-cloud-badge]').onclick();
          window.storageKey = 'sluzba_psp_zm1_2027_v8';
          window.readRoster = () => JSON.parse(localStorage.getItem(storageKey));
          window.changeHours = hours => {
            const roster = readRoster();
            roster.entries['test|2027-01-03'] = {code:'DEL',hours};
            localStorage.setItem(storageKey,JSON.stringify(roster));
          };
        }""")
        page.add_script_tag(content=self.script)
        page.evaluate("window.__startSluzba()")

    def test_slow_read_after_save(self):
        result = self.page.evaluate("""async () => {
          rpc = request => request.action==='read'
            ? new Promise(resolve => window.finishRead=resolve)
            : {data:{updated_at:'v2'}};
          const slow = refresh();
          changeHours(6.5);
          await refresh();
          finishRead({data:row});
          await slow;
          return [localStorage.getItem('sluzba-revision-v1'),readRoster().entries['test|2027-01-03']?.hours];
        }""")
        self.assertEqual(result, ['v2', 6.5])

    def test_incomplete_response(self):
        result = self.page.evaluate("""async () => {
          rpc = async () => ({data:{actor:'test',updated_at:'v2'}});
          await refresh();
          return [localStorage.getItem('sluzba-revision-v1'),readRoster()?.entries];
        }""")
        self.assertEqual(result, ['v1', {}])

    def test_retry_after_disconnect(self):
        result = self.page.evaluate("""async () => {
          changeHours(7);
          rpc = async () => { throw Error('Offline') };
          await refresh();
          const dirty = localStorage.getItem('sluzba_psp_zm1_dirty_v8');
          let sent;
          rpc = async p => {sent=p.payload.admin.__sync_extra.entries; return {data:{updated_at:'v2'}}};
          await refresh();
          return [dirty,sent['test|2027-01-03'].hours,localStorage.getItem('sluzba_psp_zm1_dirty_v8')];
        }""")
        self.assertEqual(result, ['1', 7, None])

    def test_queued_changes_during_save(self):
        result = self.page.evaluate("""async () => {
          const sent=[];
          rpc = async p => {
            sent.push([p.revision,p.payload.admin.__sync_extra.entries['test|2027-01-03'].hours]);
            if (sent.length===1) changeHours(8);
            return {data:{updated_at:'v'+(sent.length+1)}};
          };
          changeHours(6.5);
          await refresh();
          const status=document.querySelector('[data-cloud-badge]').textContent;
          await refresh();
          return [sent,status];
        }""")
        self.assertEqual(result[0], [['v1', 6.5], ['v2', 8]])
        self.assertIn('Oczekuje', result[1])

    def test_lapanka_import_reloads_shared_roster(self):
        result = self.page.evaluate("""async () => {
          const requests = [];
          rpc = async p => {
            requests.push(p.action);
            if(p.action==='refresh')return {data:{busy:true,accepted:true}};
            if(p.action==='status')return {data:{busy:false,outcome:{changed:1}}};
            if(p.action==='read')return {data:{...row,updated_at:'v2',lapanka:{'D|2027-02-02':'Jan Testowy'}}};
            throw Error('Nieoczekiwany zapis');
          };
          const first=await window.sluzbaLapanka('refresh');
          await window.sluzbaLapanka('status');
          return [first.accepted,requests,readRoster().lapanka['D|2027-02-02']];
        }""")
        self.assertEqual(result, [True, ['refresh', 'status', 'read'], 'Jan Testowy'])

    def test_lapanka_refresh_waits_for_local_edits(self):
        result = self.page.evaluate("""async () => {
          let called=false;
          rpc = async () => {called=true;return {data:{}}};
          changeHours(8);
          try{await window.sluzbaLapanka('refresh')}catch(e){
            return [called,e.message,readRoster().entries['test|2027-01-03'].hours];
          }
        }""")
        self.assertEqual(result, [False, 'Poczekaj na zapis grafiku przed pobraniem Excela.', 8])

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

    def test_offline_edits_resume_once(self):
        result = self.page.evaluate("""async () => {
          const sent=[], badge=document.querySelector('[data-cloud-badge]');
          rpc = async p => {
            sent.push([p.action,p.payload?.admin.__sync_extra.entries['test|2027-01-03'].hours]);
            return {data:{updated_at:'v2'}};
          };
          Object.defineProperty(navigator,'onLine',{configurable:true,value:false});
          dispatchEvent(new Event('offline'));
          changeHours(4); changeHours(7);
          await refresh();
          const before=[sent.length,badge.textContent,readRoster().entries['test|2027-01-03'].hours];
          delete navigator.onLine;
          dispatchEvent(new Event('online'));
          await new Promise(resolve=>setTimeout(resolve,750));
          return [before,sent,badge.textContent,localStorage.getItem('sluzba_psp_zm1_dirty_v8')];
        }""")
        self.assertEqual(result[0][0], 0)
        self.assertIn('lokalnie', result[0][1])
        self.assertEqual(result[0][2], 7)
        self.assertEqual(result[1:], [[['save', 7]], '☁ Zapisano', None])

    def restart_with_edit(self, version, hours):
        self.page.evaluate("() => {rpc=()=>new Promise(()=>{});changeHours(7)}")
        self.page.reload()
        self.page.evaluate("""([version,hours]) => {
          window.calls=[];window.notes=[];window.alert=s=>notes.push(s);
          const entries=hours?{'test|2027-01-03':{code:'DEL',hours}}:{};
          const row={actor:'test',updated_at:version,admin:{__sync_extra:{entries}}};
          window.supabase={createClient:()=>({rpc:async (_,{p})=>{
            calls.push(p.action);
            return {data:p.action==='save'?{updated_at:'v2'}:row};
          }})};
        }""", [version, hours])
        self.page.add_script_tag(content=self.script)
        self.page.evaluate("window.__startSluzba()")
        self.page.wait_for_function("!localStorage.getItem('sluzba_psp_zm1_dirty_v8')", timeout=2500)
        return self.page.evaluate("""() => {
          const copy=Object.keys(localStorage).find(k=>k.startsWith('sluzba-pending-'));
          const read=k=>JSON.parse(localStorage.getItem(k))?.entries['test|2027-01-03']?.hours;
          return [calls,read('sluzba_psp_zm1_2027_v8'),copy?read(copy):null,
            document.querySelector('[data-cloud-badge]').textContent,notes.length];
        }""")

    def test_reload_resumes_pending_save(self):
        result = self.restart_with_edit('v1', None)
        self.assertEqual(result, [['read', 'save'], 7, None, '☁ Zapisano', 0])

    def test_reload_detects_conflicting_edit(self):
        result = self.restart_with_edit('v2', 8)
        self.assertEqual(result[:3], [['read'], 8, 7])
        self.assertIn('Konflikt', result[3])
        self.assertEqual(result[4], 1)

    def test_reload_after_lost_ack(self):
        result = self.restart_with_edit('v2', 7)
        self.assertEqual(result, [['read'], 7, None, '☁ Zapisano', 0])

    def test_lost_ack_recovered_without_overwriting_newer_edit(self):
        result = self.page.evaluate("""async () => {
          const sent=[];let latest;window.alert=()=>{};
          rpc=async p=>{
            if(p.action==='read')return {data:latest};
            sent.push([p.revision,p.payload.admin.__sync_extra.entries['test|2027-01-03'].hours]);
            if(sent.length===1){
              latest={...p.payload,actor:'test',updated_at:'v2'};
              throw Error('Offline');
            }
            if(sent.length===2){changeHours(9);return {data:{conflict:true}}}
            return {data:{updated_at:'v3'}};
          };
          changeHours(7);await refresh();await refresh();await refresh();
          return [sent,readRoster().entries['test|2027-01-03'].hours,localStorage.getItem('sluzba-revision-v1')];
        }""")
        self.assertEqual(result, [[['v1', 7], ['v1', 7], ['v2', 9]], 9, 'v3'])

    def test_stalled_read_can_retry(self):
        self.page.clock.install()
        self.page.evaluate("""() => {
          rpc=()=>new Promise(resolve=>window.finish=resolve);
          window.stalled=refresh();
        }""")
        self.page.clock.fast_forward(25000)
        result = self.page.evaluate("""async () => {
          rpc=async()=>({data:{...row,updated_at:'v2'}});
          await refresh();
          finish({data:{...row,updated_at:'old'}});
          await stalled;
          return localStorage.getItem('sluzba-revision-v1');
        }""")
        self.assertEqual(result, 'v2')

    def test_edit_before_retry_of_unconfirmed_save(self):
        result = self.page.evaluate("""async () => {
          let saved;const sent=[];window.alert=()=>{};
          rpc=async p=>{
            if(p.action==='read')return {data:saved};
            sent.push([p.revision,p.payload.admin.__sync_extra.entries['test|2027-01-03'].hours]);
            if(sent.length===1){
              saved={...p.payload,actor:'test',updated_at:'v2'};
              throw Error('Offline');
            }
            if(p.revision!=='v2')return {data:{conflict:true}};
            return {data:{updated_at:'v3'}};
          };
          changeHours(7);await refresh();
          changeHours(9);await refresh();await refresh();
          return [sent.at(-1),readRoster().entries['test|2027-01-03'].hours,localStorage.getItem('sluzba-revision-v1')];
        }""")
        self.assertEqual(result, [['v2', 9], 9, 'v3'])

    def test_retry_respects_other_changes(self):
        result = self.page.evaluate("""async () => {
          let saved;let attempts=0;window.alert=()=>{};
          rpc=async p=>{
            if(p.action==='read')return {data:saved};
            if(++attempts===1){
              saved={...p.payload,actor:'test',updated_at:'v2',lapanka:{other:'test'}};
              throw Error('Offline');
            }
            return {data:{conflict:true}};
          };
          changeHours(7);await refresh();
          changeHours(9);await refresh();await refresh();
          const copy=Object.keys(localStorage).find(k=>k.startsWith('sluzba-pending-'));
          return [attempts,readRoster().lapanka.other,JSON.parse(localStorage.getItem(copy)).entries['test|2027-01-03'].hours];
        }""")
        self.assertEqual(result, [2, 'test', 9])

    def test_role_audit_preserves_raw_roster_and_real_edit_is_saved(self):
        result = self.page.evaluate("""async () => {
          const sent=[];
          rpc=async p=>{
            sent.push(p.action);
            return p.action==='read'?{data:row}:{data:{updated_at:'v2'}};
          };
          const before=readRoster();
          const normalized={...before,admin:{...before.admin,settings:{year:2027}}};
          const logged={...normalized,auditLog:[{text:'Tryb administratora'}]};
          window.__sluzbaCommit(JSON.stringify(logged),false,JSON.stringify(normalized));
          const afterLog=readRoster();
          const dirty=localStorage.getItem('sluzba_psp_zm1_dirty_v8');
          await refresh();
          const edit={...logged,entries:{'test|2027-01-03':{code:'DEL',hours:6.5}}};
          window.__sluzbaCommit(JSON.stringify(edit),false,JSON.stringify(logged));
          await refresh();
          return [dirty,afterLog.admin,afterLog.auditLog[0].text,sent,readRoster().entries['test|2027-01-03'].hours];
        }""")
        self.assertEqual(result, [None, {}, 'Tryb administratora', ['read','save'], 6.5])

    def test_audit_during_offline_edit_keeps_pending_save(self):
        result = self.page.evaluate("""async () => {
          const sent=[];
          rpc=async p=>{
            sent.push(p.payload.admin.__sync_extra.entries['test|2027-01-03'].hours);
            return {data:{updated_at:'v2'}};
          };
          changeHours(8);
          const base=readRoster();
          window.__sluzbaCommit(JSON.stringify({...base,auditLog:[{text:'Tryb'}]}),false,JSON.stringify(base));
          const dirty=localStorage.getItem('sluzba_psp_zm1_dirty_v8');
          await refresh();
          return [dirty,sent,readRoster().auditLog[0].text,localStorage.getItem('sluzba_psp_zm1_dirty_v8')];
        }""")
        self.assertEqual(result, ['1', [8], 'Tryb', None])

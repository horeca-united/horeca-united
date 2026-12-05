import asyncio, json, io, zipfile, shutil, os, atexit
# Testbestanden tijdelijk naast de app zetten (lokale server serveert pilot-v2/); daarna weer weg
HERE=os.path.dirname(os.path.abspath(__file__)); APP=os.path.join(HERE,'..','..','pilot-v2'); TMP=os.path.join(APP,'__t')
shutil.copytree(os.path.join(HERE,'fixtures'),TMP,dirs_exist_ok=True); atexit.register(lambda: shutil.rmtree(TMP,ignore_errors=True))
from playwright.async_api import async_playwright
from pypdf import PdfReader
base=open(os.environ.get('HUOS_MOCK',os.path.join(HERE,'mock_supabase.js'))).read()
mock=base.replace("getSession:async()=>({data:{session:{user}}})","getSession:async()=>({data:{session:window.__NOUSER?null:{user}}})")
mock=mock.replace("rpc:async(n,a)=>{(window.__rpc=window.__rpc||[]).push([n,a]);","rpc:async(n,a)=>{(window.__rpc=window.__rpc||[]).push([n,a]);if(window.__rpcOverride){const o=window.__rpcOverride(n,a);if(o)return o}")
assert mock.count('__rpcOverride')==2
OK=[];BAD=[]
def chk(name,cond):
  (OK if cond else BAD).append(name); print(('OK  ' if cond else 'FAIL'),name)
INIT=r"""
window.__NONOTICE=true;
const T='__t/';
window.__files=[
 {document_id:'d1',storage_path:T+'f1.pdf',file_name:'scan001.pdf',file_type:'application/pdf',category:'invoice',doc_date:'2026-01-14',invoice_number:'SL-2026-0012',supplier:'Sligro',file_size:3000},
 {document_id:'d2',storage_path:T+'f2.pdf',file_name:'scan002.pdf',file_type:'application/pdf',category:'invoice',doc_date:'2026-02-03',invoice_number:'H778812',supplier:'Hanos',file_size:2000},
 {document_id:'d3',storage_path:T+'bon1.jpg',file_name:'IMG_2211.jpg',file_type:'image/jpeg',category:'receipt',doc_date:'2026-02-10',invoice_number:null,supplier:'Makro',file_size:9000},
 {document_id:'d4',storage_path:T+'bon2.png',file_name:'bon.png',file_type:'image/png',category:'receipt',doc_date:'2026-02-10',invoice_number:null,supplier:'Makro',file_size:2000},
 {document_id:'d5',storage_path:T+'lijst.csv',file_name:'lijst.csv',file_type:'text/csv',category:'other',doc_date:'2026-03-01',invoice_number:null,supplier:null,file_size:100}];
const row=(f,st)=>({id:f.document_id,file_name:f.file_name,file_type:f.file_type,category:f.category,uploaded_at:'2026-03-05T10:00:00Z',doc_date:f.doc_date,invoice_date:f.invoice_number?f.doc_date:null,invoice_number:f.invoice_number,supplier:f.supplier,amount_incl_vat:f.document_id==='d1'?1210:null,vat_amount:f.document_id==='d1'?210:null,file_size:f.file_size,meta_source:'auto',delivery_state:st||'pending',last_delivered_at:st?'2026-03-02T10:00:00Z':null,delivered_count:st?1:0,last_exported_at:null,last_recipient:st?'boekhouder@kantoor.nl':null,possible_duplicate:f.document_id==='d2',total_count:5});
window.__createCalls=[];window.__status=[];
window.__rpcOverride=(n,a)=>{
 if(n==='huos_my_access')return {data:{status:'active',blocked:false,legal_missing:[]},error:null};
 if(n==='huos_doc_suppliers')return {data:[{supplier:'Hanos',docs:1},{supplier:'Makro',docs:2},{supplier:'Sligro',docs:1}],error:null};
 if(n==='huos_delivery_stats')return {data:[{period:'2026-03',period_start:'2026-03-01',received:5,delivered:1,pending:4,pct:20,amount_incl_vat:1210,vat_amount:210,with_amount:1,last_delivered_at:'2026-03-02T10:00:00Z'},{period:'2026-02',period_start:'2026-02-01',received:3,delivered:3,pending:0,pct:100,amount_incl_vat:null,vat_amount:null,with_amount:0,last_delivered_at:null}],error:null};
 if(n==='huos_docs_page')return {data:window.__files.map((f,i)=>row(f,i===1?'delivered':null)),error:null};
 if(n==='huos_docs_select_ids')return {data:a.p_only_pending?['d1','d3','d4','d5']:window.__files.map(f=>f.document_id),error:null};
 if(n==='huos_delivery_create'){window.__createCalls.push(a);if(!a.p_allow_redeliver&&a.p_doc_ids.includes('d2'))return {data:{ok:false,reason:'already',already_delivered:1,already_exported:0,total:a.p_doc_ids.length},error:null};return {data:{ok:true,delivery_id:'dl'+window.__createCalls.length,documents:a.p_doc_ids.length,bytes:16100,resend:!!a.p_allow_redeliver},error:null}}
 if(n==='huos_delivery_files')return {data:window.__files.filter(f=>(window.__createCalls.at(-1).p_doc_ids).includes(f.document_id)),error:null};
 if(n==='huos_delivery_set_status'){window.__status.push(a);return {data:{ok:true,status:a.p_status},error:null}}
 if(n==='huos_delivery_history')return {data:[{id:'dlh',created_at:'2026-03-02T10:00:00Z',status:'sent',format:'zip',recipient_email:'boekhouder@kantoor.nl',doc_count:3,total_bytes:120000,is_resend:false,sent_at:'2026-03-02T11:00:00Z',confirmed_at:null,cancelled_at:null,filter:{periode:'K1 2026'},total_count:1}],error:null};
 if(n==='huos_doc_meta_set'){(window.__meta=window.__meta||[]).push(a);return {data:{ok:true,possible_duplicates:0},error:null}}
 return null};
"""
async def mk(b,extra='',w=1280):
  ctx=await b.new_context(viewport={'width':w,'height':1400},accept_downloads=True)
  pg=await ctx.new_page(); errs=[]; pg.on('pageerror',lambda e:errs.append(str(e)))
  await pg.add_init_script(INIT+extra+";Object.defineProperty(window,'supabase',{configurable:true,get(){return window.__mockSB},set(v){window.__realSB=v}});")
  await pg.add_init_script(mock.replace('window.supabase={','window.__mockSB={',1))
  return pg,errs
async def open_acc(pg):
  await pg.goto('http://localhost:8765/index.html'); await pg.wait_for_timeout(1500)
  await pg.click('button.tab[data-tab=documents]'); await pg.wait_for_timeout(300)
  await pg.click('[data-docmode=acc]'); await pg.wait_for_timeout(900)
async def main():
  async with async_playwright() as p:
    b=await p.chromium.launch()
    pg,errs=await mk(b,"window.showDirectoryPicker=undefined;")
    await open_acc(pg)
    chk('A1: weergave "Naar de boekhouder" toont overzicht, filters, lijst en historie', await pg.locator('#accStats table').count()==1 and await pg.locator('#accList table').count()==1 and await pg.locator('#accHist table').count()==1)
    chk('A2: bibliotheek verborgen in boekhoudermodus', not await pg.locator('#docList').is_visible())
    chk('A3: tegels tonen huidige periode (4 tegels)', await pg.locator('#accTiles .tile').count()==4 and '20%' in await pg.inner_text('#accTiles'))
    chk('A4: totaal en btw alleen waar bekend ("1 van 5")', '1 van 5' in await pg.inner_text('#accStats'))
    chk('A5: status "Aangeleverd" en "Nog aan te leveren" zichtbaar', 'Aangeleverd' in await pg.inner_text('#accList') and 'Nog aan te leveren' in await pg.inner_text('#accList'))
    chk('A6: mogelijk dubbele factuur gemarkeerd', 'mogelijk dubbel' in await pg.inner_text('#accList'))
    await pg.screenshot(path=os.path.join(HERE,'out_')+'acc_overview.png',full_page=True)
    # filters
    await pg.select_option('#accPer','quarter'); await pg.wait_for_timeout(300); await pg.select_option('#accYear','2026'); await pg.select_option('#accQ','1'); await pg.wait_for_timeout(300)
    await pg.select_option('#accSup','Sligro'); await pg.select_option('#accCat','receipt'); await pg.select_option('#accState','pending'); await pg.wait_for_timeout(400)
    last=await pg.evaluate("window.__rpc.filter(x=>x[0]==='huos_docs_page').at(-1)[1]")
    chk('A7: filters gaan naar de server (K1 2026, Sligro, bonnen, nog aan te leveren, 50 per pagina)', last['p_from']=='2026-01-01' and last['p_to']=='2026-03-31' and last['p_supplier']=='Sligro' and last['p_categories']==['receipt'] and last['p_state']=='pending' and last['p_limit']==50)
    await pg.select_option('#accPer','month'); await pg.wait_for_timeout(200); await pg.select_option('#accM','2'); await pg.wait_for_timeout(300)
    last=await pg.evaluate("window.__rpc.filter(x=>x[0]==='huos_docs_page').at(-1)[1]")
    chk('A8: maandfilter februari 2026', last['p_from']=='2026-02-01' and last['p_to']=='2026-02-28')
    await pg.select_option('#accPer','custom'); await pg.wait_for_timeout(200); await pg.fill('#accPFrom','2026-01-10'); await pg.dispatch_event('#accPFrom','change'); await pg.fill('#accPTo','2026-02-20'); await pg.dispatch_event('#accPTo','change'); await pg.wait_for_timeout(300)
    last=await pg.evaluate("window.__rpc.filter(x=>x[0]==='huos_docs_page').at(-1)[1]")
    chk('A9: eigen periode', last['p_from']=='2026-01-10' and last['p_to']=='2026-02-20')
    await pg.select_option('#accPer','year'); await pg.wait_for_timeout(300); await pg.select_option('#accSup',''); await pg.select_option('#accCat',''); await pg.select_option('#accState',''); await pg.wait_for_timeout(300)
    # metadata bewerken
    await pg.click('#accList tr:first-child .acc-act button:has-text("Gegevens")'); await pg.wait_for_timeout(200)
    await pg.fill('#ae_a_d1','1.234,56'); await pg.fill('#ae_v_d1','214,26'); await pg.click('#acce-d1 button:has-text("Opslaan")'); await pg.wait_for_timeout(300)
    m=await pg.evaluate("window.__meta.at(-1)")
    chk('A10: gegevens aanpassen (1.234,56 → 1234.56, niet automatisch)', m['p_amount_incl']==1234.56 and m['p_vat']==214.26 and m['p_only_empty'] is False and m['p_doc']=='d1')
    # selectie
    await pg.click('text=Selecteer alles in deze selectie'); await pg.wait_for_timeout(300)
    chk('A11: alles in selectie gekozen (5)', '5 gekozen' in await pg.inner_text('#accSelBar'))
    chk('A12: ontvanger = boekhouder uit profiel, waarschuwing niet-terughaalbaar', await pg.input_value('#accTo')==await pg.evaluate('accountantEmail') and 'niet meer terughalen' in await pg.inner_text('#accSend'))
    await pg.check('input[name=accFmt][value=zip]')
    await pg.click('#accGo'); await pg.wait_for_timeout(400)
    chk('A13: al aangeleverd document -> waarschuwing en geen export', 'al eerder aangeleverd' in await pg.inner_text('#accSend') and len(await pg.evaluate("window.__createCalls"))==1)
    async with pg.expect_download() as dl:
      await pg.click('text=Ja, bewust opnieuw aanleveren')
    d=await dl.value; zp=await d.path(); z=zipfile.ZipFile(zp); names=sorted(z.namelist())
    calls=await pg.evaluate("window.__createCalls")
    chk('A14: bewust opnieuw -> tweede aanroep met toestemming', calls[-1]['p_allow_redeliver'] is True and calls[-1]['p_format']=='zip')
    chk('A15: ZIP met herkenbare namen; foto-bonnen omgezet naar PDF; CSV origineel', names==sorted(['2026-01-14 Sligro SL-2026-0012.pdf','2026-02-03 Hanos H778812.pdf','2026-02-10 Makro.pdf','2026-02-10 Makro (2).pdf','2026-03-01 Overig.csv']))
    chk('A16: inhoud origineel ongewijzigd (PDF byte-gelijk)', z.read('2026-01-14 Sligro SL-2026-0012.pdf')==open(os.path.join(TMP,'f1.pdf'),'rb').read())
    r=PdfReader(io.BytesIO(z.read('2026-02-10 Makro.pdf'))); pgsz=r.pages[0].mediabox
    chk('A17: bon als PDF op ware grootte (600x900, verliesvrij ingesloten)', len(r.pages)==1 and round(float(pgsz.width))==600 and round(float(pgsz.height))==900)
    await pg.wait_for_timeout(1200)
    chk('A18: stap 2 – nog niet aangeleverd tot jij bevestigt', 'Nog niet aangeleverd' in await pg.inner_text('#accSend') and 'Ik heb ze verstuurd' in await pg.inner_text('#accSend'))
    await pg.screenshot(path=os.path.join(HERE,'out_')+'acc_step2.png',full_page=False)
    await pg.click('text=Ik heb ze verstuurd'); await pg.wait_for_timeout(300)
    st=await pg.evaluate("window.__status")
    chk('A19: "Ik heb ze verstuurd" -> status verzonden', st and st[-1]['p_status']=='sent' and st[-1]['p_delivery']=='dl2')
    # één PDF
    await pg.click('text=Alleen nog niet aangeleverd'); await pg.wait_for_timeout(300)
    chk('A20: alleen nog niet aangeleverd (4)', '4 gekozen' in await pg.inner_text('#accSelBar'))
    await pg.check('input[name=accFmt][value=pdf_merged]')
    async with pg.expect_download() as dl:
      await pg.click('#accGo')
    d=await dl.value; rr=PdfReader(await d.path())
    await pg.wait_for_timeout(500)
    chk('A21: één PDF: 2 + 1 + 1 pagina\'s (factuur 2 p., 2 bonnen), CSV apart gemeld', len(rr.pages)==4 and 'Excel/CSV kan niet in een PDF' in await pg.inner_text('#accSend'))
    await pg.click('text=Niet verstuurd, annuleren'); await pg.wait_for_timeout(300)
    chk('A22: annuleren -> status geannuleerd', (await pg.evaluate("window.__status"))[-1]['p_status']=='cancelled')
    # losse PDF's (zonder mapkeuze: één download per bestand)
    await pg.click('text=Alleen nog niet aangeleverd'); await pg.wait_for_timeout(300)
    got=[]; pg.on('download',lambda d: got.append(d.suggested_filename))
    await pg.click('#accGo'); await pg.wait_for_timeout(3500)
    chk('A23: losse PDF\'s (standaard): 4 losse bestanden, bonnen als PDF', sorted(got)==sorted(['2026-01-14 Sligro SL-2026-0012.pdf','2026-02-10 Makro.pdf','2026-02-10 Makro (2).pdf','2026-03-01 Overig.csv']))
    chk('A24: standaard formaat = losse PDF-bestanden', (await pg.evaluate("window.__createCalls.at(-1).p_format"))=='pdf_files')
    # historie
    chk('A25: historie met knop "Boekhouder heeft ontvangen"', 'Boekhouder heeft ontvangen' in await pg.inner_text('#accHist'))
    # factuurherkenning
    meta=await pg.evaluate("""(async()=>{const buf=await (await fetch('/__t/f1.pdf')).arrayBuffer();const L=await dpDocLines(buf,'f1.pdf');const m=dpInvoiceMeta(L);
      const b3=await (await fetch('/__t/f3.pdf')).arrayBuffer();const m3=dpInvoiceMeta(await dpDocLines(b3,'f3.pdf'));return [m,m3]})()""")
    chk('A26: herkenning factuur (datum, nummer, totaal, btw)', meta[0]=={'date':'2026-01-14','nr':'SL-2026-0012','total':1210,'vat':210})
    chk('A27: herkenning met datum in woorden', meta[1]['date']=='2026-03-27' and meta[1]['total']==96.8 and meta[1]['nr']=='BF/9921')
    await pg.evaluate("""(async()=>{window.__meta=[];const blob=await (await fetch('/__t/f2.pdf')).blob();await tagSupplierFromFile('dX',new File([blob],'f2.pdf',{type:'application/pdf'}))})()"""); await pg.wait_for_timeout(500)
    m=await pg.evaluate("window.__meta.at(-1)")
    chk('A28: bij upload alleen lege velden vullen (automatisch) + bestandsgrootte', m['p_only_empty'] is True and m['p_invoice_number']=='H778812' and m['p_file_size']>0)
    chk('A29: geen JS-fouten', not errs); print(errs)
    # mobiel
    pm,errs2=await mk(b,"",w=390); await open_acc(pm); await pm.screenshot(path=os.path.join(HERE,'out_')+'acc_mobile.png',full_page=False)
    chk('A30: mobiel: aanlevertabellen scrollen binnen hun blok (geen extra paginabreedte door HUOS-boekhouder)', await pm.evaluate("[...document.querySelectorAll('#accView .acc-scroll')].every(e=>e.getBoundingClientRect().right<=window.innerWidth+1)"))
    chk('A31: zelf gehoste lettertypen geladen (geen Google Fonts)', await pm.evaluate("document.fonts.check('16px Fraunces') && ![...document.querySelectorAll('link')].some(l=>/googleapis/.test(l.href))"))
    chk('A32: geen JS-fouten (mobiel)', not errs2); print(errs2)
    await b.close()
  print(f"\n{len(OK)}/{len(OK)+len(BAD)}")
asyncio.run(main())

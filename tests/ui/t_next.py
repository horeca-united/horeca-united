# 'Wat moet ik nu doen?' op het overzicht (mock-Supabase, geen database). Datum vast op 5 december 2026.
import asyncio, os
from playwright.async_api import async_playwright
HERE=os.path.dirname(os.path.abspath(__file__))
mock=open(os.path.join(HERE,'mock_supabase.js')).read()
mock=mock.replace("rpc:async(n,a)=>{(window.__rpc=window.__rpc||[]).push([n,a]);","rpc:async(n,a)=>{(window.__rpc=window.__rpc||[]).push([n,a]);if(window.__rpcOverride){const o=window.__rpcOverride(n,a);if(o)return o}")
CLOCK="const __D=Date;const __T=new __D('2026-12-05T10:00:00Z').getTime();window.Date=class extends __D{constructor(...a){super(...(a.length?a:[__T]))}static now(){return __T}};"
BASE="""window.__rpcOverride=(n,a)=>{if(n==='huos_my_access')return {data:{status:'active',blocked:false,legal_missing:[]},error:null};
 if(n==='huos_docs_page')return {data:a.p_state==='pending'?[{id:'x',total_count:window.__PENDING}]:[],error:null};return null};"""
res=[]
def ok(n,c,info=''): res.append(('OK   ' if c else 'FAIL ')+n+('' if c else '  ['+str(info)[:200]+']'))
async def page(b,extra,w=1280):
  ctx=await b.new_context(viewport={'width':w,'height':1200}); pg=await ctx.new_page(); errs=[]; pg.on('pageerror',lambda e:errs.append(str(e)))
  await pg.add_init_script(CLOCK+BASE+extra+";Object.defineProperty(window,'supabase',{configurable:true,get(){return window.__mockSB},set(v){window.__realSB=v}});")
  await pg.add_init_script(mock.replace('window.supabase={','window.__mockSB={',1))
  await pg.goto('http://localhost:8765/index.html'); await pg.wait_for_timeout(1800)
  return pg,errs
async def main():
  async with async_playwright() as p:
    b=await p.chromium.launch()
    # 1. Ondernemer met gegevens: acties, onboarding deels klaar
    pg,errs=await page(b,"window.__PENDING=4;")
    t=await pg.locator('#nextStep').inner_text()
    ok('N1: titel staat bovenaan het overzicht', t.startswith('Wat moet ik nu doen?') and await pg.locator('[data-page=overview] .ns-block').count()==1)
    ok('N2: nieuwe melding als actie (geen dubbele meldingsbalk)', '1 nieuwe melding' in t and (await pg.locator('#noticeAlert').inner_text()).strip()=='', t)
    ok('N3: opzegdatum Renewi binnen 60 dagen', 'Opzeggen of verlengen: Renewi' in t and 'nog 26 dagen' in t, t)
    ok('N4: actieprijs Odido stopt binnenkort', 'Odido' in t, t)
    ok('N5: 4 documenten nog niet aangeleverd', '4 documenten nog niet aangeleverd' in t, t)
    ok('N6: onboarding: boekhouder ontbreekt nog', 'e-mailadres van je boekhouder' in t and 'Aan de slag:' in t, t)
    ok('N7: afgeronde stappen niet getoond (profiel, factuur, contract)', 'bedrijfsprofiel aan' not in t and 'eerste inkoopfactuur' not in t and 'belangrijkste contract' not in t, t)
    await pg.locator('.ns-item button', has_text='nog niet aangeleverd').click(); await pg.wait_for_timeout(400)
    ok('N8: klik opent Documenten › Naar de boekhouder', await pg.locator('[data-page=documents]').is_visible() and await pg.locator('[data-page=documents].accmode').count()==1)
    ok('N9: geen JS-fouten', not errs, errs)
    # 2. Nieuwe deelnemer: alles leeg -> alleen onboarding, voortgang 0
    pg,errs=await page(b,"window.__PENDING=0;window.__NONOTICE=true;window.__EMPTY=true;")
    await pg.evaluate("contracts=[];docs=[];accountantEmail='';org.kvk_number=null;renderNextStep()")
    t=await pg.locator('#nextStep').inner_text()
    ok('N10: nieuwe deelnemer: 0 van 4 + alle stappen', 'Aan de slag: 0 van 4' in t and 'Upload je eerste inkoopfactuur' in t and 'machtiging (optioneel)' in t, t)
    ok('N11: geen acties bij lege omgeving', 'melding' not in t and 'Opzeggen' not in t, t)
    # 3. Alles klaar en niets te doen
    await pg.evaluate("contracts=[];docs=[{category:'invoice'}];accountantEmail='b@k.nl';org.kvk_number='1';org.city='X';org.business_type='cafe';contracts=[{status:'active',supplier:'A'}];mand={mandate:{consent_at:'2026-01-01'}};notices=[];pendingAcc=0;renderNextStep()")
    t=await pg.locator('#nextStep').inner_text()
    ok('N12: alles klaar: rustige bevestiging', 'Alles is bijgewerkt' in t and 'Aan de slag' not in t, t)
    # 4. Urgente opzegdatum bovenaan en gemarkeerd
    await pg.evaluate("contracts=[{status:'active',supplier:'Later',cancel_by_date:'2027-01-30'},{status:'active',supplier:'Snel',cancel_by_date:'2026-12-12'}];renderNextStep()")
    first=await pg.locator('.ns-item').first.inner_text()
    ok('N13: opzegging binnen 14 dagen eerst en rood', 'Snel' in first and await pg.locator('.ns-item.urgent').count()==1, first)
    # 5. Mobiel
    pg,errs=await page(b,"window.__PENDING=2;",390)
    bb=await pg.locator('.ns-item button').first.bounding_box()
    ok('N14: mobiel: knoppen ≥ 44 px hoog en passen in het scherm', bb and bb['height']>=44 and bb['width']<=390, bb)
    await pg.screenshot(path='/tmp/next_mobile.png')
    await b.close()
  print('\n'.join(res)); print(f"{sum(r.startswith('OK') for r in res)}/{len(res)}")
asyncio.run(main())

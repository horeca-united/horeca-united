# Beheer: tabblad Systeemstatus in demomodus (geen database).
import asyncio
from playwright.async_api import async_playwright
async def main():
  res=[]
  async with async_playwright() as p:
    b=await p.chromium.launch(); pg=await b.new_page(); errs=[]
    pg.on('pageerror',lambda e:errs.append(str(e)))
    await pg.goto('http://localhost:8765/beheer.html?demo'); await pg.wait_for_timeout(1500)
    tab=pg.locator('.tab[data-tab=sys]')
    res.append(('tab zichtbaar voor beheerder', await tab.count()==1))
    res.append(('badge toont 1 storing', '1' in (await tab.inner_text())))
    await tab.click(); await pg.wait_for_timeout(500)
    t=await pg.locator('#view').inner_text()
    res.append(('storing bovenaan', t.index('Mislukte uploads')<t.index('Database')))
    res.append(('niet gecontroleerd getoond', 'Niet gecontroleerd' in t))
    res.append(('uitleg: nooit automatisch groen', 'nooit automatisch groen' in t))
    res.append(('melding met knop Opgelost', await pg.locator('[data-res]').count()==1))
    await pg.set_viewport_size({'width':390,'height':800}); await pg.screenshot(path='/tmp/sys_mobile.png',full_page=True)
    res.append(('geen JS-fouten', not errs))
    await b.close()
  for n,o in res: print(('OK   ' if o else 'FAIL ')+n)
  print(f"{sum(o for _,o in res)}/{len(res)}")
asyncio.run(main())

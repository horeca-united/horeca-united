# Gelijktijdigheidstests uitnodigingen (lokale Postgres met de echte migratie).
import psycopg2, threading, uuid, hashlib, time, sys
DSN="host=/tmp/pg port=5499 user=postgres dbname=huos"
def conn(user=None, aal='aal1'):
    c=psycopg2.connect(DSN); c.autocommit=True
    if user: c.cursor().execute("select public.zz_su(%s::uuid,%s)",(user,aal))
    return c
def q(c,sql,a=None):
    cur=c.cursor(); cur.execute(sql,a); 
    try: return cur.fetchall()
    except psycopg2.ProgrammingError: return None
admin=conn()
res=[]
RUN=uuid.uuid4().hex[:6]
E=lambda e: e.replace('@','.'+RUN+'@')
def ok(name,cond): res.append(('OK   ' if cond else 'FAIL ')+name)
def mkuser(email):
    email=E(email); u=str(uuid.uuid4()); q(admin,"insert into auth.users(id,email,email_confirmed_at) values (%s,%s,now())",(u,email)); return u
STAFF=mkuser('staff@huos.test'); q(admin,"insert into public.huos_staff(user_id,role,scope,active) values (%s,'admin','all',true)",(STAFF,))
def participant(email,bind=True):
    u=mkuser(email); email=E(email)
    p=q(admin,"insert into public.huos_pilot_participants(email,status) values (%s,'draft') returning id",(email,))[0][0]
    h=hashlib.sha256(uuid.uuid4().bytes).hexdigest()
    q(admin,"select public.huos_invitation_create(%s,%s,%s,'link')",(p,STAFF,h))
    q(admin,"select public.huos_participant_transition(%s,'invite',%s,null,null)",(p,STAFF))
    if bind: q(admin,"select public.huos_invitation_bind_user(%s,%s)",(p,u))
    return p,u,h
def parallel(fns):
    out=[None]*len(fns); bar=threading.Barrier(len(fns))
    def run(i,f):
        bar.wait()
        try: out[i]=('ok',f())
        except Exception as e: out[i]=('err',str(e).split('\n')[0])
    ts=[threading.Thread(target=run,args=(i,f)) for i,f in enumerate(fns)]
    [t.start() for t in ts]; [t.join() for t in ts]; return out

# 1. Dezelfde ondernemer accepteert in 8 tabbladen tegelijk
p,u,h=participant('c1@huos.test')
cs=[conn(u) for _ in range(8)]
out=parallel([lambda c=c: q(c,"select public.huos_my_access()->>'status'")[0][0] for c in cs])
ev=q(admin,"select count(*) from public.huos_participant_events where participant_id=%s and event='invite_accepted'",(p,))[0][0]
inv=q(admin,"select count(*) filter (where used_at is not null), count(*) from public.huos_pilot_invitations where participant_id=%s",(p,))[0]
ok('C1: 8x gelijktijdig accepteren -> alle 8 actief, 1 acceptatie gelogd, uitnodiging 1x verbruikt', all(o==('ok','active') for o in out) and ev==1 and inv==(1,1))

# 2. Twee accounts proberen dezelfde deelnemer tegelijk te koppelen
p,u,h=participant('c2@huos.test',bind=False); other=mkuser('c2.ander@huos.test')
out=parallel([lambda: q(admin,"select public.huos_invitation_bind_user(%s,%s)",(p,u)), lambda: q(conn(),"select public.huos_invitation_bind_user(%s,%s)",(p,other))])
bound=q(admin,"select user_id::text from public.huos_pilot_participants where id=%s",(p,))[0][0]
ok('C2: 2 accounts tegelijk koppelen -> precies 1 lukt', sorted(o[0] for o in out)==['err','ok'] and bound in (u,other))

# 3. Vijf keer tegelijk 'code sturen' met dezelfde link
p,u,h=participant('c3@huos.test')
out=parallel([lambda: q(conn(),"select public.huos_invitation_start(%s)",(h,))[0][0] for _ in range(5)])
sent=sum(1 for o in out if o[0]=='ok' and o[1].get('ok')); waits=sum(1 for o in out if o[0]=='ok' and o[1].get('reason')=='wait')
cnt=q(admin,"select verification_count from public.huos_pilot_invitations where token_hash=%s",(h,))[0][0]
ok('C3: 5x tegelijk code aanvragen -> 1 code verstuurd, 4x wachten, teller 1', sent==1 and waits==4 and cnt==1)

# 4. Beheer klikt twee keer tegelijk 'nieuwe link maken'
p,u,h=participant('c4@huos.test')
h2=hashlib.sha256(uuid.uuid4().bytes).hexdigest(); h3=hashlib.sha256(uuid.uuid4().bytes).hexdigest()
out=parallel([lambda: q(conn(),"select public.huos_invitation_create(%s,%s,%s,'link')",(p,STAFF,h2)), lambda: q(conn(),"select public.huos_invitation_create(%s,%s,%s,'link')",(p,STAFF,h3))])
openn=q(admin,"select count(*) from public.huos_pilot_invitations where participant_id=%s and used_at is null and revoked_at is null",(p,))[0][0]
oldst=q(admin,"select public.huos_invitation_check(%s)->>'reason'",(h,))[0][0]
ok('C4: 2x tegelijk nieuwe link -> beide verwerkt na elkaar, precies 1 open link, oude ingetrokken', all(o[0]=='ok' for o in out) and openn==1 and oldst=='revoked')

# 5. Intrekken en accepteren tegelijk
p,u,h=participant('c5@huos.test')
cu=conn(u); cs=conn()
out=parallel([lambda: q(cu,"select public.huos_my_access()->>'status'")[0][0], lambda: q(cs,"select public.huos_participant_transition(%s,'revoke_invite',%s,'test',null)",(p,STAFF))])
st=q(admin,"select status from public.huos_pilot_participants where id=%s",(p,))[0][0]
acc=q(conn(u),"select public.huos_customer_access_ok()")[0][0]
consistent=(st=='active' and out[0]==('ok','active') and out[1][0]=='err') or (st=='revoked' and acc is False)
ok('C5: intrekken + accepteren tegelijk -> consistente eindstand ('+st+')', consistent)

# 6. Accepteren terwijl de link precies verloopt: na verloop geen acceptatie
p,u,h=participant('c6@huos.test')
q(admin,"update public.huos_pilot_invitations set created_at=now()-interval '8 days', expires_at=now()-interval '1 second' where token_hash=%s",(h,))
r=q(conn(u),"select public.huos_my_access()")[0][0]
ok('C6: verlopen link -> geen acceptatie, geen toegang', r.get('invite_expired') is True and q(conn(u),"select public.huos_customer_access_ok()")[0][0] is False)

# 7. Mislukte e-mailverificatie: verkeerde code verbruikt de uitnodiging niet (verificatie gebeurt in Supabase Auth; zonder sessie geen my_access)
p,u,h=participant('c7@huos.test')
q(conn(),"select public.huos_invitation_start(%s)",(h,))
r=q(conn(),"select used_at is null and verification_count=1 from public.huos_pilot_invitations where token_hash=%s",(h,))[0][0]
ok('C7: code verstuurd maar niet ingevoerd -> uitnodiging blijft open en bruikbaar', r is True and q(conn(),"select public.huos_invitation_check(%s)->>'email_masked'",(h,))[0][0] is not None)

# 8. Ingetrokken account met nog geldig JWT probeert alsnog te accepteren
p,u,h=participant('c8@huos.test'); q(admin,"select public.huos_participant_transition(%s,'revoke_invite',%s,'test',null)",(p,STAFF))
r=q(conn(u),"select public.huos_my_access()")[0][0]
ok('C8: ingetrokken uitnodiging + geldig JWT -> geblokkeerd, niet actief', r.get('blocked') is True and q(admin,"select status from public.huos_pilot_participants where id=%s",(p,))[0][0]=='revoked')

# 9. Koppeling aan andere onderneming: account dat al aan deelnemer A hangt kan niet ook aan deelnemer B
p1,u1,h1=participant('c9a@huos.test'); p2,u2,h2=participant('c9b@huos.test',bind=False)
try: q(conn(),"select public.huos_invitation_bind_user(%s,%s)",(p2,u1)); okb=False
except Exception as e: okb='unique' in str(e) or 'duplicate' in str(e)
ok('C9: account van deelnemer A kan niet aan deelnemer B worden gekoppeld', okb)

# 10. Bestaand account met eigen organisatie: nieuwe deelnemer met ander adres krijgt die organisatie niet
uo=mkuser('eigenaar@huos.test'); org=q(admin,"insert into public.huos_pilot_organizations(owner_id,name) values (%s,'Zaak X') returning id",(uo,))[0][0]
sc=conn(STAFF,'aal1'); pid=q(sc,"select public.huos_participant_save(null,%s,'Zaak Y',null,null,null)",(E('iemand.anders@huos.test'),))[0][0]
r=q(admin,"select organization_id, user_id from public.huos_pilot_participants where id=%s",(pid,))[0]
ok('C10: nieuwe deelnemer met ander adres wordt niet aan bestaande organisatie gekoppeld', r==(None,None))

print('\n'.join(res)); print(f"{sum(r.startswith('OK') for r in res)}/{len(res)}")

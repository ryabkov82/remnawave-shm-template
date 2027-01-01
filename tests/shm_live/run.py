"""Проверка шаблона пакетов на настоящей SHM 3.7.0; панель - заглушка с тем же контрактом.

Стенд поднимает up.sh. Рядом с файлом pw нужны tpl (shm-traffic-packs.local.tpl) и main
(shm-remnawave.template.sh).
"""
import datetime as dt,http.server,json,subprocess,sys,threading,time,urllib.request,urllib.parse,uuid
D='/opt/shm-packs';PW=open(D+'/pw').read().strip();GB=1<<30
sh=lambda *a,**k:subprocess.run(a,capture_output=True,text=True,**k).stdout.strip()
def sql(q,js=False):
    r=subprocess.run(['docker','exec','-i','pk-mysql','mysql','-N','-h127.0.0.1','-ushm','-p'+PW,'--default-character-set=utf8mb4','shm'],input="SET SESSION sql_mode='';"+q,capture_output=True,text=True)
    e=[l for l in r.stderr.splitlines() if 'insecure' not in l]
    if e:raise SystemExit(e)
    return [l.split('\t') for l in r.stdout.splitlines()]
gw=sh('docker','network','inspect','shm-packs','--format','{{(index .IPAM.Config 0).Gateway}}')
api='http://'+sh('docker','inspect','pk-api','--format','{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}')
panel={};fail={'patch':0,'get':0,'lost':0};patches=[]
class P(http.server.BaseHTTPRequestHandler):
    def log_message(s,*a):pass
    def out(s,c,o):
        b=json.dumps(o).encode();s.send_response(c);s.send_header('Content-Type','application/json');s.send_header('Content-Length',str(len(b)));s.end_headers();s.wfile.write(b)
    def view(s,u):return {'response':{'id':1,'username':u,'status':'ACTIVE','trafficLimitStrategy':panel[u].get('strategy','MONTH'),'trafficLimitBytes':panel[u]['limit'],'lastTrafficResetAt':panel[u]['reset'],'userTraffic':{'usedTrafficBytes':panel[u]['used']}}}
    def do_GET(s):
        u=s.path.split('/')[-1]
        if s.headers.get('Authorization')!='Bearer T':return s.out(401,{})
        if fail['get']>0:fail['get']-=1;return s.out(502,{})
        s.out(200,s.view(u)) if u in panel else s.out(404,{'errorCode':'A063'})
    def do_PATCH(s):
        b=json.loads(s.rfile.read(int(s.headers['Content-Length'])))
        if fail['patch']>0:fail['patch']-=1;return s.out(502,{})
        assert isinstance(b['trafficLimitBytes'],int);panel[b['username']]['limit']=b['trafficLimitBytes'];patches.append(b)
        if fail['lost']>0:fail['lost']-=1;return s.out(502,{})
        s.out(200,s.view(b['username']))
threading.Thread(target=http.server.ThreadingHTTPServer((gw,8077),P).serve_forever,daemon=True).start()
sid=''
def call(m,p,b=None,ok=True):
    r=urllib.request.Request(api+'/shm/v1'+p,method=m,data=json.dumps(b).encode() if b is not None else None,headers={'Content-Type':'application/json','session-id':sid})
    try:return json.load(urllib.request.urlopen(r,timeout=30))
    except urllib.error.HTTPError as e:
        return {'http':e.code,'body':e.read().decode()[:300]}
r=call('POST','/user/auth',{'login':'admin','password':'admin'});sid=r.get('session_id') or r.get('id') or sys.exit(str(r))
tpl=open(D+'/tpl').read()
sql("REPLACE INTO templates(id,data,settings) VALUES('traffic_packs',FROM_BASE64('%s'),'{}');"%__import__('base64').b64encode(tpl.encode()).decode())
pack=lambda parents,b:json.dumps({'no_money_back':True,'limit_bonus_percent':0,'traffic_addon':{'brand':'vff','parent_category':'vpn-mz-test','parent_service_ids':parents,'bytes':b,'max_purchases_per_period':5}})
plan=lambda b,s:json.dumps({'remnawave':{'traffic_limit_bytes':b,'traffic_limit_strategy':s}})
if not sql("SELECT service_id FROM services WHERE service_id=17"):
    sql("""INSERT INTO servers(server_id,name,transport,host,settings) VALUES(77,'panel','local','','%s');
INSERT INTO services(service_id,name,cost,period,category,config,no_discount,allow_to_order,pay_always,next) VALUES
(3,'Std',150,1,'vpn-mz-test','%s',1,1,1,0),(8,'Prem',300,1,'vpn-mz-test','%s',1,1,1,0),(17,'Pack',150,0,'traffic-add-vff','%s',1,0,1,-1),(19,'PackP',300,0,'traffic-add-vff','%s',1,0,1,-1);
INSERT INTO events(kind,title,name,settings) VALUES('UserService','pc','create','{"category":"traffic-add-vff","template_id":"traffic_packs","transport":"local","server_id":77}'),('UserService','pr','remove','{"category":"traffic-add-vff","template_id":"traffic_packs","transport":"local","server_id":77}');"""%(json.dumps({'remnawave':{'api':'http://%s:8077'%gw,'token':'T'}}),plan(300*GB,'MONTH'),plan(100*GB,'MONTH_ROLLING'),pack([3],300*GB),pack([8],100*GB)))
fails=0
def check(n,got,want):
    global fails
    ok=got==want;fails+=not ok;print(('OK   ' if ok else 'FAIL ')+n+('' if ok else '  получено %s, ожидалось %s'%(got,want)),flush=True)
class C:
    """Клиент с подпиской; деньги зачислены платежом, как настоящие."""
    def __init__(s,svc,money=2000):
        l='t'+uuid.uuid4().hex[:10];s.svc=svc;s.pack,s.gb,s.cost={3:(17,300,150),8:(19,100,300)}[svc]
        sql("INSERT INTO users(login,password,type,created,balance) VALUES('%s','x',0,NOW(),0);"%l);s.id=int(sql("SELECT user_id FROM users WHERE login='%s'"%l)[0][0])
        call('PUT','/admin/user/payment',{'user_id':s.id,'money':money,'pay_system_id':'test'})
        call('PUT','/admin/service/order',{'user_id':s.id,'service_id':svc});s.sub=int(sql("SELECT user_service_id FROM user_services WHERE user_id=%d AND service_id=%d"%(s.id,svc))[0][0])
        s.base=300 if svc==3 else 100;panel[s.u]={'limit':s.base*GB,'used':0,'reset':'2026-12-01T00:20:05.000Z'}
    u=property(lambda s:'us_%d'%s.sub)
    limit=property(lambda s:panel[s.u]['limit']/GB)
    def use(s,g):panel[s.u]['used']=int(g*GB)
    bal=property(lambda s:float(sql("SELECT balance FROM users WHERE user_id=%d"%s.id)[0][0]))
    def buy(s,ends=None,wait=True,pack=None,amount=None,shift=0,**extra):
        e=ends or dt.datetime.utcnow()+dt.timedelta(days=3)
        st={'purchase_id':uuid.uuid4().hex,'parent_user_service_id':s.sub,'period_ends_at':e.strftime('%Y-%m-%dT%H:%M:%SZ'),'base_limit_bytes':s.base*GB,'addon_bytes':s.gb*GB,'expected_amount':'%d.00'%(amount or s.cost)}
        call('PUT','/admin/service/order',{'user_id':s.id,'service_id':pack or s.pack,**extra,'end_date':(e+dt.timedelta(hours=3,seconds=shift)).strftime('%Y-%m-%d %H:%M:%S'),'settings':st})
        i=int(sql("SELECT MAX(user_service_id) FROM user_services WHERE user_id=%d"%s.id)[0][0])
        if wait:s.wait(i,'ACTIVE')
        return i
    def st(s,i):return sql("SELECT status FROM user_services WHERE user_service_id=%d"%i)[0][0]
    def cancelled(s,i):
        r=sql("SELECT JSON_EXTRACT(settings,'$.cancel') FROM user_services WHERE user_service_id=%d"%i)[0][0];return None if r=='NULL' else json.loads(r)
    def wait(s,i,w,t=45):
        for _ in range(t*2):
            if s.st(i)==w:return True
            time.sleep(.5)
        print('   ждали',w,'есть',s.st(i),sql("SELECT status,response FROM spool WHERE user_id=%d"%s.id));return False
    def refunds(s):return [float(x[0]) for x in sql("SELECT money FROM pays_history WHERE user_id=%d AND pay_system_id='traffic_pack_refund'"%s.id)]
    def answer(s):return sql("SELECT status,JSON_EXTRACT(response,'$.error') FROM spool WHERE user_id=%d AND JSON_EXTRACT(event,'$.kind')='UserService' AND user_service_id IS NULL"%s.id)
    def cancel(s,i,wait=True):
        call('POST','/admin/user/service/stop',{'user_id':s.id,'user_service_id':i});r=call('DELETE','/admin/user/service?user_id=%d&user_service_id=%d'%(s.id,i))
        if wait:s.wait(i,'REMOVED')
        return r
def packs_list_template():
    """Список пакетов из основного шаблона, записанный в settings подписки."""
    s=open(D+'/main').read();i=s.index('ADDON_PACKS="')+13;j=s.index('"\n# END_TESTABLE addon_packs');k=s.index('SERVICE_PAID_AT="')+17
    return '{{ BLOCK x }}'+s[i:j]+'|'+s[k:s.index('"\n',k)]+'{{ END }}{{ t = INCLUDE x }}{{ CALL us.settings({ dbg = t }).settings_save }}{{ CALL task.answer({ status = 1 }) }}'
def title(t):print('--',t,flush=True)
title('не тронут');c=C(3);b0=c.bal;i=c.buy();check('лимит 600',c.limit,600);check('списано',b0-c.bal,150);c.use(250);c.cancel(i);check('лимит 300',c.limit,300);check('баланс вернулся',c.bal,b0);check('одна запись возврата',c.refunds(),[150.0])
title('израсходовано 400');c=C(3);b0=c.bal;i=c.buy();c.use(400);c.cancel(i);check('лимит 400',c.limit,400);check('возврат 100',c.refunds(),[100.0]);check('баланс',b0-c.bal,50)
j=c.buy();check('новый пакет даёт все 300',c.limit,700);c.use(450);c.cancel(j);check('отмена второго: лимит',c.limit,450);check('возврат 125',c.refunds(),[100.0,125.0])
title('израсходован весь');c=C(3);i=c.buy();c.use(610);c.cancel(i);check('лимит 600',c.limit,600);check('возврата нет',c.refunds(),[])
title('пять пакетов');c=C(3);p=[c.buy() for _ in range(5)];check('лимит 1800',c.limit,1800);c.use(400);c.cancel(p[1]);check('отмена одного: 1500',c.limit,1500);check('возврат полный',c.refunds(),[150.0])
c.use(1500);c.cancel(p[4]);check('всё израсходовано: лимит тот же',c.limit,1500);check('второго возврата нет',c.refunds(),[150.0])
title('Premium');c=C(8);a=c.buy();b=c.buy();check('лимит 300',c.limit,300);c.use(150);c.cancel(b);check('лимит 200',c.limit,200);check('возврат 300',c.refunds(),[300.0]);c.use(175);c.cancel(a);check('лимит 175',c.limit,175);check('возврат 75',sorted(c.refunds()),[75.0,300.0])
title('сбой панели при отмене');c=C(3);b0=c.bal;i=c.buy();c.use(400);fail['patch']=2;c.cancel(i);check('лимит',c.limit,400);check('деньги один раз',c.refunds(),[100.0]);check('баланс',b0-c.bal,50)
fail['get']=2;c=C(3);b0=c.bal;i=c.buy();check('сбой чтения при выдаче: лимит',c.limit,600);check('списано один раз',b0-c.bal,150)
title('панель не отвечает при отмене: деньги только после лимита');c=C(3);b0=c.bal;i=c.buy();c.use(400);fail['patch']=3;c.cancel(i,False);time.sleep(7);check('лимит прежний, возврата нет',(c.limit,c.refunds()),(600,[]));c.use(450);c.wait(i,'REMOVED',200);check('лимит по расходу на момент ответа панели',c.limit,450);check('возврат 75 один раз',(c.refunds(),b0-c.bal),([75.0],75.0))
title('ответ панели потерян: лимит уменьшен, деньги один раз');c=C(3);b0=c.bal;i=c.buy();c.use(400);fail['lost']=1;c.cancel(i);check('лимит',c.limit,400);check('возврат',(c.refunds(),b0-c.bal),([100.0],50.0))
title('ответ панели потерян при выдаче');c=C(3);b0=c.bal;fail['lost']=1;i=c.buy();check('лимит 600, возврата нет',(c.limit,c.refunds(),b0-c.bal),(600,[],150.0))
title('пакет не выдан до конца периода');c=C(3);b0=c.bal;fail['get']=999;i=c.buy(dt.datetime.utcnow()+dt.timedelta(seconds=12),wait=False);time.sleep(14);check('деньги пока списаны',b0-c.bal,150);fail['get']=0;c.wait(i,'ACTIVE',90);check('вернулись все',(c.refunds(),c.bal,c.limit),([150.0],b0,300));check('отметка',(c.cancelled(i)['not_granted'],c.cancelled(i)['reason'],c.cancelled(i)['kept_bytes']),(1,'period_closed',0))
title('выдать нельзя: возврат сразу')
for n,kw,why in(('списана другая сумма',{'amount':100},'amount_mismatch'),('пакет чужого тарифа',{'pack':19,'amount':300},'parent_not_allowed'),('срок не применился',{'shift':7200},'end_date_not_applied')):
    c=C(3);b0=c.bal;i=c.buy(**kw);check(n,(c.bal,c.limit,len(c.refunds()),c.cancelled(i)['reason']),(b0,300,1,why))
c=C(3);b0=c.bal;call('POST','/admin/user/service/stop',{'user_id':c.id,'user_service_id':c.sub});c.wait(c.sub,'BLOCK');i=c.buy();check('подписка заблокирована',(c.bal,c.limit,c.cancelled(i)['reason']),(b0,300,'parent_not_active'))
title('цена из заказа, а не из каталога');c=C(3);b0=c.bal;sql("UPDATE services SET cost=400 WHERE service_id=17");i=c.buy(cost=150);sql("UPDATE services SET cost=150 WHERE service_id=17");check('списано 150, лимит 600',(b0-c.bal,c.limit,c.refunds()),(150.0,600,[]))
title('отмену начали, период закончился');c=C(3);b0=c.bal;e=dt.datetime.utcnow()+dt.timedelta(seconds=16);i=c.buy(e);c.use(400);fail['patch']=99;c.cancel(i,False);time.sleep(max(0,(e-dt.datetime.utcnow()).total_seconds())+2);panel[c.u].update(reset=dt.datetime.utcnow().strftime('%Y-%m-%dT%H:%M:%S.000Z'),used=0);fail['patch']=0;c.wait(i,'REMOVED',90);check('возврат по расходу до сброса',(c.refunds(),b0-c.bal,c.limit),([100.0],50.0,300))
title('ручной лимит до покупки');c=C(3);panel[c.u]['limit']=450*GB;b0=c.bal;i=c.buy(wait=False);time.sleep(6);check('не тронут, задача остановлена',(c.limit,c.st(i)),(450,'PROGRESS'));print('  ',c.answer())
title('ручной лимит');c=C(3);i=c.buy();panel[c.u]['limit']=1000*GB;c.cancel(i,False);time.sleep(8);check('не тронут',c.limit,1000);check('возврата нет',c.refunds(),[]);print('  ',c.answer())
title('не хватает денег');c=C(3,200);i=c.buy(wait=False);time.sleep(4);check('статус',c.st(i),'NOT PAID');check('лимит',c.limit,300);check('баланс',c.bal,50);call('DELETE','/admin/user/service?user_id=%d&user_service_id=%d'%(c.id,i));c.wait(i,'REMOVED');check('возврата нет',c.refunds(),[]);check('лимит',c.limit,300)
title('конец периода');c=C(3);e=dt.datetime.utcnow()+dt.timedelta(seconds=14);i=c.buy(e);k=c.buy(e);check('лимит 900',c.limit,900);time.sleep(max(0,(e-dt.datetime.utcnow()).total_seconds())+1);c.cancel(i,False);time.sleep(6);check('до сброса лимит держится',c.limit,900);print('  ',c.answer())
panel[c.u].update(reset=dt.datetime.utcnow().strftime('%Y-%m-%dT%H:%M:%S.000Z'),used=0);c.wait(i,'REMOVED');check('после сброса 300',c.limit,300);c.cancel(k);check('второй снят, лимит 300',c.limit,300);check('возврата нет',c.refunds(),[])
sql("REPLACE INTO templates(id,data,settings) VALUES('lst',FROM_BASE64('%s'),'{}');DELETE FROM events WHERE title='lst';INSERT INTO events(kind,title,name,settings) VALUES('UserService','lst','activate','{\"category\":\"vpn-mz-test\",\"template_id\":\"lst\",\"transport\":\"local\",\"server_id\":77}');"%__import__('base64').b64encode(packs_list_template().encode()).decode())
def lst(c):
    r1=call('POST','/admin/user/service/stop',{'user_id':c.id,'user_service_id':c.sub});c.wait(c.sub,'BLOCK')
    r2=call('POST','/admin/user/service/activate',{'user_id':c.id,'user_service_id':c.sub})
    if not c.wait(c.sub,'ACTIVE',20):print(r1,r2)
    r=sql("SELECT JSON_UNQUOTE(JSON_EXTRACT(settings,'$.dbg')) FROM user_services WHERE user_service_id=%d"%c.sub)[0][0]
    return r.split('|')
title('NO_RESET: срок закончился, подписка не оплачена')
c=C(3);panel[c.u]['strategy']='NO_RESET';e=dt.datetime.utcnow()+dt.timedelta(seconds=9);i=c.buy(e);call('POST','/admin/user/service/stop',{'user_id':c.id,'user_service_id':c.sub});c.wait(c.sub,'BLOCK');c.use(500);check('лимит 600',c.limit,600)
time.sleep(max(0,(e-dt.datetime.utcnow()).total_seconds())+1);c.cancel(i);check('пакет снят без сброса',c.limit,300);check('возврата нет',c.refunds(),[])
title('список пакетов для основного шаблона')
c=C(3);x=lst(c);check('без пакетов пусто',x[0],'');print('   оплачено:',x[1])
e=dt.datetime.utcnow().replace(microsecond=0)+dt.timedelta(days=3);z=e.strftime('%Y%m%d%H%M%S')
a=c.buy(e);x=lst(c);check('один',x[0].split(),['%d:%s'%(300*GB,z)])
b=c.buy(e);c.use(700);c.cancel(b);x=lst(c);check('с отменённым',sorted(x[0].split()),sorted(['%d:%s'%(300*GB,z),'%d:%s'%(100*GB,z)]))
d=C(3,200);d.buy(e,wait=False);time.sleep(3);check('неоплаченный не входит',lst(d)[0],'')
title('две отмены сразу');c=C(3);a=c.buy();b=c.buy();c.use(400);c.cancel(a,False);c.cancel(b,False);c.wait(a,'REMOVED');c.wait(b,'REMOVED');check('лимит',c.limit,400);check('возврат 250 всего',sum(c.refunds()),250.0)
title('подписка занята другой задачей');c=C(3)
h=subprocess.Popen(['docker','exec','-i','pk-mysql','mysql','-N','-h127.0.0.1','-ushm','-p'+PW,'shm'],stdin=subprocess.PIPE,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,text=True)
h.stdin.write("BEGIN;SELECT * FROM user_services WHERE user_service_id=%d FOR UPDATE;\n"%c.sub);h.stdin.flush();time.sleep(1)
i=c.buy(wait=False);time.sleep(6);check('ждёт',c.limit,300);print('  ',c.answer());h.stdin.write('COMMIT;\n');h.stdin.close();c.wait(i,'ACTIVE');check('выдан после освобождения',c.limit,600)
title('безлимит и чужая подписка');c=C(3);panel[c.u]['limit']=0;i=c.buy(wait=False);time.sleep(5);check('безлимит в панели не тронут',c.limit,0);print('  ',c.answer())
o=C(3);k=c.sub;c.sub=o.sub;c.buy(wait=False);time.sleep(5);check('чужая не изменена',o.limit,300);c.sub=k;print('  ',c.answer())
print('ИТОГО ошибок:',fails)
sys.exit(bool(fails))

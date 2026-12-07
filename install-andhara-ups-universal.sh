#!/usr/bin/env bash
# ANDHARA UPS Monitoring RC6 - Fresh universal installer (not an upgrade)
set -Eeuo pipefail
umask 077
[[ $EUID == 0 ]] || { echo 'Jalankan: sudo bash install-andhara-ups-universal.sh'; exit 1; }
[[ -t 0 && -t 1 ]] || { echo 'Jalankan melalui terminal interaktif.'; exit 1; }
[[ -r /etc/os-release ]] || { echo 'Sistem operasi tidak dikenali'; exit 1; }
. /etc/os-release
case "${ID:-}:${VERSION_ID:-}" in
 ubuntu:22.04|ubuntu:24.04|debian:12|debian:13|armbian:*) ;;
 *) echo 'Target: Ubuntu 22.04/24.04, Debian 12/13, Armbian berbasis Debian/Ubuntu.'; exit 1;;
esac
[[ $(uname -m) == x86_64 || $(uname -m) == aarch64 ]] || { echo 'Butuh AMD64 atau ARM64'; exit 1; }
[[ -d /run/systemd/system ]] || { echo 'Butuh systemd aktif'; exit 1; }
APP=/opt/andhara-ups
DATA=/var/lib/andhara-ups
SERVICE=andhara-ups-monitoring
if [[ -e $APP || -e $DATA || -e /data/ups-monitoring || -e /etc/systemd/system/$SERVICE.service ]] || systemctl cat "$SERVICE.service" >/dev/null 2>&1; then
 echo 'Instalasi ANDHARA sudah ada. Installer ini khusus instalasi baru; tidak menimpa data.'; exit 1
fi
if [[ -e /usr/local/libexec/andhara-ups-setup.py || -e /etc/systemd/system/andhara-ups-setup.socket || -e /etc/systemd/system/andhara-ups-setup@.service ]] || getent passwd andharaups >/dev/null; then
 echo 'Komponen lama sudah ada. Tidak menimpa.'; exit 1
fi
# Avoid touching an existing NUT deployment, even if it is currently stopped.
if [[ -f /etc/nut/ups.conf ]] && grep -Eq '^[[:space:]]*\[' /etc/nut/ups.conf; then
 echo 'NUT lokal sudah memiliki UPS. Gunakan server baru agar konfigurasi existing tidak terganggu.'; exit 1
fi
if systemctl is-active --quiet nut-server.service || systemctl is-active --quiet nut-monitor.service; then
 echo 'NUT sudah aktif. Gunakan server baru; installer tidak mengubah layanan NUT existing.'; exit 1
fi
TMP=$(mktemp -d /run/andhara-install.XXXXXXXX)
cleanup(){ rm -rf "$TMP"; }
trap cleanup EXIT
printf '\nANDHARA UPS MONITORING - RC6 Universal Full Installer\n\n'
read -r -p 'Mode [1=Center + UPS lokal (NUT 2.8+), 2=Center Remote NUT saja] (1): ' MODE
MODE=${MODE:-1}
[[ $MODE == 1 || $MODE == 2 ]] || { echo 'Mode tidak valid'; exit 1; }
if [[ ${ID:-} == ubuntu && ${VERSION_ID:-} == 22.04 && $MODE == 1 ]]; then
 echo 'Ubuntu 22.04 menggunakan NUT 2.7.4. Paket ini mendukung Remote NUT saja pada versi tersebut.'
 echo 'Gunakan Ubuntu 24.04 untuk wizard driver lokal.'
 MODE=2
fi
read -r -p 'Port dashboard [8090]: ' PORT
PORT=${PORT:-8090}
[[ $PORT =~ ^[0-9]{1,5}$ ]] && (( 10#$PORT >= 1024 && 10#$PORT <= 65535 )) || { echo 'Port 1024-65535'; exit 1; }
PORT=$((10#$PORT))
# Dependencies, no remote scripts. apt repository needs Internet or local mirror.
export DEBIAN_FRONTEND=noninteractive
apt-get update
if [[ $MODE == 1 ]]; then
 apt-get install -y --no-install-recommends python3 ca-certificates nut-server nut-client nut-snmp usbutils iproute2
else
 apt-get install -y --no-install-recommends python3 ca-certificates nut-client iproute2
fi
python3 - "$PORT" <<'PYPORT'
import socket,sys
with socket.socket() as s:
    s.bind(('0.0.0.0',int(sys.argv[1])))
PYPORT
# Account configuration via terminal. Password is never shown or passed in command arguments.
python3 - "$TMP" <<'PYACCOUNT'
import sys,os,json,secrets,hashlib,getpass,re
from pathlib import Path
with open('/dev/tty','r+') as tty:
    def ask(prompt,default=None):
        tty.write(prompt); tty.flush(); v=tty.readline().strip(); return v or default
    while True:
        u=ask('Username administrator [admin]: ','admin')
        if re.fullmatch(r'[A-Za-z0-9_.-]{1,64}',u): break
        tty.write('Gunakan huruf, angka, titik, underscore atau strip.\n')
    while True:
        p=getpass.getpass('Password administrator (minimal 8 karakter): ',stream=tty)
        q=getpass.getpass('Ulangi password: ',stream=tty)
        if p==q and 8<=len(p)<=128 and p.isascii() and all(32<=ord(c)<127 for c in p): break
        tty.write('Password tidak cocok atau tidak valid.\n')
    loc=ask('Nama lokasi server [NOC Utama]: ','NOC Utama')[:80]
    salt=secrets.token_hex(16); digest=hashlib.pbkdf2_hmac('sha256',p.encode(),bytes.fromhex(salt),200000).hex()
    cfg=dict(username=u,password=salt+'$'+digest,name='UPS utama',location=loc,telegram=False,bot='',chat='',whatsapp=False,webhook='',token='',low=20)
    path=Path(sys.argv[1]); (path/'settings.json').write_text(json.dumps(cfg)); (path/'test-auth.json').write_text(json.dumps({'user':u,'password':p}))
    os.chmod(path/'settings.json',0o600); os.chmod(path/'test-auth.json',0o600)
PYACCOUNT
# Embedded application, derived from RC6. No separate download.
cat > "$TMP/app.py" <<'ANDHARA_APP_RC6'
import urllib.request, urllib.error, secrets, queue, base64,csv,hmac,io,json,sqlite3,subprocess,threading,time,os
from http.server import BaseHTTPRequestHandler,ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlparse,parse_qs
import hashlib
D=Path(os.environ.get('ANDHARA_HOME','/var/lib/andhara-ups')); DB=D/'db/history.sqlite'
PORT=int(os.environ.get('ANDHARA_PORT','8090'))
LOCAL_SETUP=os.environ.get('ANDHARA_LOCAL_SETUP','0')=='1'
PRIMARY_FILE=D/'db/primary.txt'
primary_lock=threading.Lock()
def primary_target():
    try: return PRIMARY_FILE.read_text().strip()
    except FileNotFoundError: return ''
def select_first_primary(target):
    with primary_lock:
        if not primary_target():
            tmp=PRIMARY_FILE.with_suffix('.tmp'); tmp.write_text(target); os.chmod(tmp,0o600); os.replace(tmp,PRIMARY_FILE)
def password_hash(password):
    salt=secrets.token_hex(16)
    return salt+'$'+hashlib.pbkdf2_hmac('sha256',password.encode(),bytes.fromhex(salt),200000).hex()
def password_matches(password,stored):
    try:
        salt,expected=stored.split('$',1)
        return hmac.compare_digest(hashlib.pbkdf2_hmac('sha256',password.encode(),bytes.fromhex(salt),200000).hex(),expected)
    except (ValueError,TypeError): return False
KEYS=['input.voltage','output.voltage','battery.voltage','battery.charge','ups.load','output.frequency']
lock=threading.Lock(); latest={'ok':False};
def db():
    c=sqlite3.connect(DB,timeout=10); c.row_factory=sqlite3.Row; return c
with db() as c:
    c.executescript('CREATE TABLE IF NOT EXISTS samples(t INTEGER PRIMARY KEY, data TEXT); CREATE TABLE IF NOT EXISTS events(t INTEGER PRIMARY KEY, state TEXT);')
# Settings are stored separately from historical data.
CFG=D/'db/settings-v12.json'
settings_lock=threading.Lock()
def config():
    with settings_lock:
        if CFG.exists(): return {**DEFAULTS,**json.loads(CFG.read_text())}
        raise RuntimeError('Konfigurasi administrator belum dibuat')
def save_config(c):
    with settings_lock:
        tmp=CFG.with_suffix('.tmp'); fd=os.open(tmp,os.O_WRONLY|os.O_CREAT|os.O_TRUNC,0o600)
        with os.fdopen(fd,'w') as f: json.dump(c,f)
        os.replace(tmp,CFG)

from datetime import datetime, timedelta
from zoneinfo import ZoneInfo
import re, shutil
TZ=ZoneInfo('Asia/Jakarta')
FLAGS=['off','on','lowbat','lost','restored','boot','reminder','daily']
DEFAULTS=dict(off=True,on=True,lowbat=True,lost=True,restored=True,boot=False,reminder=False,daily=False,interval=15)
MENU=[['📡 Status UPS','🔋 Cek Baterai'],['⚡ Cek Tegangan','📊 Beban UPS'],['⏱ Durasi Pemadaman','📋 Riwayat PLN'],['📈 Statistik Harian','📅 Statistik Bulanan'],['🖥 Status STB','🏠 Menu Utama']]
COMMANDS={'/start':'menu','/help':'menu','/status':'status','/battery':'battery','/voltage':'voltage','/load':'load','/duration':'duration','/history':'history','/today':'today','/weekly':'weekly','/monthly':'monthly','/server':'server','/report':'today'}
COMMANDS.update(zip([x for row in MENU for x in row],['status','battery','voltage','load','duration','history','today','monthly','server','menu']))
def stamp(t): return datetime.fromtimestamp(t,TZ).strftime('%d/%m/%Y %H:%M:%S WIB')
def duration(n):
    n=max(0,int(n)); return f'{n//3600:02d}:{n%3600//60:02d}:{n%60:02d}'
def fmt(v,k,u): return ('N/A' if v.get(k) is None else f'{v[k]:g} {u}')
def snapshot():
    with lock: v=dict(latest)
    if not v.get('ok') or time.time()-v.get('t',0)>15: return {'ok':False,'t':v.get('t',0),'status':'UNKNOWN'}
    return v
def state_label(v):
    st=v.get('status','').split(); return 'UPS MODE BATERAI' if 'OB' in st else 'PLN NORMAL' if 'OL' in st else 'DATA TIDAK TERSEDIA'
def readings(v):
    return '\n'.join(['⚡ Input: '+fmt(v,'input.voltage','V'),'⚡ Output: '+fmt(v,'output.voltage','V'),'🔋 Baterai: '+fmt(v,'battery.charge','%'),'🔋 Tegangan baterai: '+fmt(v,'battery.voltage','V'),'📊 Beban: '+fmt(v,'ups.load','%'),'🌊 Frekuensi output: '+fmt(v,'output.frequency','Hz')])
def heading(title,c): return f'{title}\nANDHARA UPS MONITORING\n📍 {c["location"]}\n🔌 {c["name"]}\n'
def event_message(title,v,c,t,extra=''):
    return heading(title,c)+stamp(t)+'\n'+(extra+'\n' if extra else '')+readings(v)+'\nData sesuai pembacaan terakhir NUT; nilai dapat terlambat diperbarui.'
def since_ob():
    with db() as c: r=c.execute('SELECT t,state FROM events ORDER BY t DESC LIMIT 1').fetchone()
    return r['t'] if r and r['state']=='OB' else None
def stats_text(kind):
    now=int(time.time()); day=datetime.now(TZ).replace(hour=0,minute=0,second=0,microsecond=0)
    start={'today':day,'weekly':day-timedelta(days=day.weekday()),'monthly':day.replace(day=1)}[kind]; t=int(start.timestamp())
    with db() as c: rows=list(c.execute('SELECT * FROM events WHERE t>=? OR t=(SELECT MAX(t) FROM events WHERE t<?) ORDER BY t',(t,t)))
    seconds=count=0
    for i,r in enumerate(rows):
        if r['state']=='OB':
            seconds+=max(0,(rows[i+1]['t'] if i+1<len(rows) else now)-max(t,r['t'])); count+=int(r['t']>=t)
    return f'Mode baterai: {count} kejadian baru\nDurasi teramati: {duration(seconds)}\nCelah data tidak dihitung.'
def answer(kind,c):
    v=snapshot(); title=heading('⚡ INFORMASI UPS',c); age='\nPembacaan: '+(stamp(v['t']) if v.get('t') else 'belum tersedia')
    if kind=='menu': return heading('🏠 MENU UTAMA',c)+'Pilih menu monitoring di bawah. Bot hanya membaca data.'
    if kind in ('today','weekly','monthly'): return title+stats_text(kind)
    if kind=='history':
        with db() as conn: rows=list(conn.execute('SELECT * FROM events ORDER BY t DESC LIMIT 10'))
        return title+'Riwayat 10 perubahan terakhir:\n'+'\n'.join(stamp(r['t'])+' — '+{'OL':'Normal','OB':'Mode baterai','UNKNOWN':'Data tidak tersedia'}.get(r['state'],r['state']) for r in rows)
    if kind=='server':
        ram=next(x.split()[1] for x in Path('/proc/meminfo').read_text().splitlines() if x.startswith('MemAvailable:'))
        return title+f'RAM tersedia: {int(ram)//1024} MiB\nHDD tersedia: {shutil.disk_usage(D).free/2**30:.1f} GiB\nCPU load: {os.getloadavg()[0]:.2f}'
    if not v.get('ok'): return title+'Data UPS tidak tersedia atau sudah kedaluwarsa.'+age
    if kind=='duration':
        t=since_ob(); return title+state_label(v)+'\nDurasi teramati: '+(duration(time.time()-t) if t and 'OB' in v['status'].split() else '00:00:00')+age
    if kind=='battery': body='🔋 Kapasitas: '+fmt(v,'battery.charge','%')+'\nTegangan: '+fmt(v,'battery.voltage','V')
    elif kind=='voltage': body='Input: '+fmt(v,'input.voltage','V')+'\nOutput: '+fmt(v,'output.voltage','V')+'\nFrekuensi: '+fmt(v,'output.frequency','Hz')
    elif kind=='load': body='Beban UPS: '+fmt(v,'ups.load','%')
    else: body=readings(v)
    return title+state_label(v)+'\n'+body+age
KEYBOARD={'keyboard':[[{'text':x} for x in row] for row in MENU],'resize_keyboard':True,'is_persistent':True}
INLINE={'inline_keyboard':[[{'text':'🔋 Cek Baterai','callback_data':'battery'},{'text':'📡 Status UPS','callback_data':'status'}],[{'text':'⏱ Durasi','callback_data':'duration'},{'text':'📋 Riwayat','callback_data':'history'}]]}
def tg(c,method,payload,timeout=12):
    if not re.fullmatch(r'[0-9]+:[A-Za-z0-9_-]+',c['bot']): raise ValueError('Token tidak valid')
    req=urllib.request.Request('https://api.telegram.org/bot'+c['bot']+'/'+method,data=json.dumps(payload).encode(),headers={'Content-Type':'application/json'})
    with urllib.request.urlopen(req,timeout=timeout) as r: result=json.loads(r.read(1048576))
    if not result.get('ok'): raise ValueError('Telegram gagal')
    return result.get('result')
def bot_worker():
    identity=None; offset=None
    while True:
        try:
            c=config()
            if not c['telegram'] or not c['bot'] or not c['chat']: identity=None; time.sleep(3); continue
            key=(c['bot'],c['chat'])
            if key!=identity:
                # Discard old queued requests once when connecting; never remove existing webhook.
                if tg(c,'getWebhookInfo',{}).get('url'): raise ValueError('Webhook aktif')
                old=tg(c,'getUpdates',{'offset':-1,'timeout':0,'allowed_updates':['message','callback_query']})
                offset=max((x['update_id'] for x in old),default=-1)+1 if old else None
                tg(c,'setMyCommands',{'commands':[{'command':k[1:],'description':v} for k,v in {'/start':'Menu utama','/status':'Status UPS','/battery':'Cek baterai','/voltage':'Cek tegangan','/load':'Beban UPS','/duration':'Durasi pemadaman','/history':'Riwayat PLN','/today':'Statistik harian','/weekly':'Statistik mingguan','/monthly':'Statistik bulanan','/server':'Status STB'}.items()]})
                tg(c,'sendMessage',{'chat_id':c['chat'],'text':answer('menu',c),'reply_markup':KEYBOARD}); identity=key
            payload={'timeout':20,'allowed_updates':['message','callback_query']}
            if offset is not None: payload['offset']=offset
            updates=tg(c,'getUpdates',payload,30)
            for u in updates:
                offset=u['update_id']+1
                current=config()
                if not current['telegram'] or (current['bot'],current['chat'])!=key: break
                cb=u.get('callback_query'); m=cb.get('message',{}) if cb else u.get('message',{})
                # Only configured chat; group members can read monitoring if group chat is configured.
                if str(m.get('chat',{}).get('id'))!=str(c['chat']): continue
                if cb:
                    tg(c,'answerCallbackQuery',{'callback_query_id':cb['id']}); kind=cb.get('data')
                else:
                    txt=m.get('text','').strip(); kind=COMMANDS.get(txt.split('@')[0] if txt.startswith('/') else txt)
                if kind not in set(COMMANDS.values()): continue
                tg(c,'sendMessage',{'chat_id':c['chat'],'text':answer(kind,c),'reply_markup':KEYBOARD})
            bot_state['result']='Bot interaktif aktif'
        except Exception:
            bot_state['result']='Bot gagal polling: periksa token, internet, webhook atau bot lain'; time.sleep(10)
bot_state={'result':'Menunggu konfigurasi Telegram'}

notifications=queue.Queue(maxsize=32)
notify_state={'result':'Belum ada pengiriman'}
with db() as c:
    c.execute('CREATE TABLE IF NOT EXISTS notification_log22(id INTEGER PRIMARY KEY,t INTEGER,message TEXT,result TEXT)')
def log_notify22(message):
    try:
        with db() as c:
            c.execute('INSERT INTO notification_log22(t,message,result) VALUES(?,?,?)',(int(time.time()),message[:1500],notify_state['result']))
            c.execute('DELETE FROM notification_log22 WHERE t<?',(int(time.time())-90*86400,))
    except Exception: pass
def enqueue(message,channel='all'):
    try: notifications.put_nowait((message,channel))
    except queue.Full: notify_state['result']='Antrean penuh'
def notify_worker():
    while True:
        message,channel=notifications.get(); results=[]
        try:
            c=config(); targets=[]
            if c['telegram'] and channel in ('all','telegram'):
                targets.append(('Telegram','https://api.telegram.org/bot'+c['bot']+'/sendMessage',{'chat_id':c['chat'],'text':message,'reply_markup':INLINE},{}))
            if c['whatsapp'] and channel in ('all','whatsapp'):
                targets.append(('WhatsApp webhook',c['webhook'],{'message':message},{'Authorization':'Bearer '+c['token']} if c['token'] else {}))
            for name,url,payload,headers in targets:
                try:
                    req=urllib.request.Request(url,data=json.dumps(payload).encode(),headers={'Content-Type':'application/json',**headers},method='POST')
                    with urllib.request.urlopen(req,timeout=8) as r:
                        if name=='Telegram' and not json.loads(r.read(65536)).get('ok'): raise ValueError('Telegram rejected')
                    results.append(name+': diterima API')
                except Exception: results.append(name+': gagal (periksa konfigurasi/koneksi)')
            notify_state['result']='; '.join(results) or 'Tidak ada kanal aktif'
        except Exception: notify_state['result']='Gagal membaca konfigurasi'
        finally: log_notify22(message); notifications.task_done()
threading.Thread(target=notify_worker,daemon=True).start()
TELEMETRY22=('input.voltage','output.voltage','battery.voltage','battery.charge','ups.load','input.frequency','output.frequency','ups.realpower','ups.power','ups.temperature','battery.temperature','battery.runtime','battery.health','ups.status','device.mfr','device.model','ups.mfr','ups.model','driver.name')
def collect():
    global latest
    last_save=0; previous=None; low_sent=False; first=True; last_reminder=0; daily_date=None
    with db() as c:
        row=c.execute('SELECT MAX(t) FROM samples').fetchone()
        if row[0] is not None and time.time()-row[0]>70:
            c.execute('INSERT OR REPLACE INTO events VALUES (?,?)',(row[0]+1,'UNKNOWN'))
        last=c.execute('SELECT state FROM events ORDER BY t DESC LIMIT 1').fetchone()
        previous=last[0] if last else None
    while True:
        if not primary_target():
            time.sleep(2); continue
        t=int(time.time()); values={}; state='UNKNOWN'
        try:
            raw=subprocess.check_output(['/usr/bin/upsc',primary_target()],stderr=subprocess.DEVNULL,text=True,timeout=5)
            data=dict(line.split(': ',1) for line in raw.splitlines() if ': ' in line)
            status=data['ups.status'].split(); state='OB' if 'OB' in status else 'OL' if 'OL' in status else 'UNKNOWN'
            for k in KEYS:
                try: values[k]=float(data[k])
                except (KeyError,ValueError): values[k]=None
            values.update(ok=True,status=data['ups.status'],t=t,telemetry={k:data[k] for k in TELEMETRY22 if k in data})
        except Exception: values={'ok':False,'status':'UNKNOWN','t':t}
        with lock: latest=values
        try:
            with db() as c:
                if state!=previous:
                    cfg=config()
                    if not first:
                        if state=='OB' and cfg['off']:
                            enqueue(event_message('🔴 UPS MODE BATERAI',values,cfg,t,'PLN tidak menyuplai; waktu deteksi teramati.')); last_reminder=t
                        elif state=='OL' and previous=='OB' and cfg['on']:
                            r=c.execute('SELECT t FROM events ORDER BY t DESC LIMIT 1').fetchone(); start=r[0] if r else t
                            enqueue(event_message('🟢 PLN KEMBALI NORMAL',values,cfg,t,'Mulai mode baterai: '+stamp(start)+'\nDurasi teramati: '+duration(t-start)))
                        elif state=='UNKNOWN' and cfg['lost']:
                            enqueue(heading('⚠️ DATA UPS TIDAK TERSEDIA',cfg)+stamp(t)+'\nPeriksa USB/NUT. Kondisi PLN tidak diketahui.')
                        if previous=='UNKNOWN' and state in ('OB','OL') and cfg['restored']:
                            enqueue(event_message('🔌 DATA UPS KEMBALI TERSEDIA',values,cfg,t,state_label(values)))
                    c.execute('INSERT OR REPLACE INTO events VALUES (?,?)',(t,state)); previous=state
                if t-last_save>=60:
                    c.execute('INSERT OR REPLACE INTO samples VALUES (?,?)',(t,json.dumps(values))); last_save=t
                    c.execute('DELETE FROM samples WHERE t<?',(t-90*86400,))
                    c.execute('DELETE FROM events WHERE t<?',(t-90*86400,))
        except Exception as e: print(e,flush=True)
        try:
            charge=values.get('battery.charge'); cfg=config()
            if state=='OB' and charge is not None and charge<=cfg['low'] and not low_sent:
                if cfg['lowbat']: enqueue(event_message('🟠 BATERAI LEMAH',values,cfg,t))
                low_sent=True
            if state=='OL': low_sent=False
            if first and cfg['boot']: enqueue(event_message('🖥 SERVICE MONITORING DIMULAI',values,cfg,t))
            if state=='OB' and cfg['reminder']:
                if not last_reminder: last_reminder=t
                if t-last_reminder>=cfg['interval']*60:
                    start=since_ob(); enqueue(event_message('🟠 UPS MASIH MODE BATERAI',values,cfg,t,'Durasi teramati: '+duration(t-start) if start else 'Durasi tidak diketahui')); last_reminder=t
            if state!='OB': last_reminder=0
            local=datetime.fromtimestamp(t,TZ)
            if cfg['daily'] and local.hour==21 and daily_date!=local.date():
                daily_date=local.date(); enqueue(heading('📈 LAPORAN HARIAN',cfg)+stats_text('today'))
        except Exception: pass
        first=False
        time.sleep(2)
PAGE = '<!doctype html><html lang="id"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>ANDHARA UPS MONITORING</title><style>\n*{box-sizing:border-box}body{background:#0c1423;color:#e8eef8;font:15px system-ui;margin:0}main{max-width:1100px;margin:auto;padding:24px}header{display:flex;justify-content:space-between;align-items:center;gap:12px;flex-wrap:wrap}h1{font-size:24px;margin:0}small,p{color:#9caec5}.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(145px,1fr));gap:12px;margin:20px 0}.card,section{background:#152238;border:1px solid #263a53;border-radius:14px;padding:18px}.val{font-size:30px;font-weight:700;margin-top:12px}section{margin:14px 0}canvas{width:100%;height:230px}select,a{color:#dbeafe;background:#22344e;padding:8px;border-radius:6px;border:0}table{width:100%;border-collapse:collapse}td,th{text-align:left;padding:10px;border-bottom:1px solid #263a53}#status{font-weight:bold}footer{color:#9caec5;font-size:12px}button{cursor:pointer;background:#22344e;color:#dbeafe;border:0;padding:9px;border-radius:8px}.power{display:flex;align-items:center;justify-content:center;gap:12px;flex-wrap:wrap;margin:18px 0}.power div{border:1px solid #486079;border-radius:10px;padding:14px;min-width:90px;text-align:center}.flowing{color:#4ade80;animation:pulse 1s infinite alternate}.off{color:#fb7185}.battery{color:#fbbf24}@keyframes pulse{to{opacity:.35}}.gauge{height:8px;background:#64748b44;border-radius:10px;overflow:hidden;margin-top:12px}.gauge i{display:block;height:100%;background:#38bdf8}.light{background:#eef3f8;color:#172538}.light section,.light .card{background:white;color:#172538}.light small,.light p{color:#526579}.light td,.light th{border-color:#cbd5e1}@media(prefers-reduced-motion:reduce){.flowing{animation:none}} input:not([type=checkbox]){display:block;width:100%;margin-top:7px;padding:9px;border:1px solid #64748b;border-radius:6px;background:transparent;color:inherit}label{font-size:13px}.arc{width:100%;height:65px;margin-top:8px}\n/* V1.4 Power Circuit theme: static, no external assets */\nbody{min-height:100vh;background-color:#080f1c;background-image:radial-gradient(ellipse at 8% 5%,#087b9b38,transparent 42%),radial-gradient(ellipse at 95% 42%,#164c8b35,transparent 44%),radial-gradient(ellipse at 15% 95%,#087c6630,transparent 45%),linear-gradient(90deg,#609ec20c 1px,transparent 1px),linear-gradient(0deg,#609ec20c 1px,transparent 1px),linear-gradient(145deg,#0e1d30,#080f1c 60%,#0b192a);background-size:auto,auto,auto,32px 32px,32px 32px,auto; background-attachment:fixed}\nbody::before{content:"";position:fixed;inset:0;pointer-events:none;z-index:0;opacity:.20;background-image:url("data:image/svg+xml,%3Csvg xmlns=\'http://www.w3.org/2000/svg\' width=\'420\' height=\'320\' viewBox=\'0 0 420 320\'%3E%3Cg fill=\'none\' stroke=\'%2338bdf8\' stroke-width=\'1.3\'%3E%3Cpath d=\'M0 40H85L110 65H175M0 54H68L100 86H140M420 240H340L305 205H245M420 255H325L295 225H275M40 320V270L72 238V190M380 0V50L350 80V125\'/%3E%3Ccircle cx=\'175\' cy=\'65\' r=\'4\'/%3E%3Ccircle cx=\'140\' cy=\'86\' r=\'4\'/%3E%3Ccircle cx=\'245\' cy=\'205\' r=\'4\'/%3E%3Ccircle cx=\'275\' cy=\'225\' r=\'4\'/%3E%3Ccircle cx=\'72\' cy=\'190\' r=\'4\'/%3E%3Ccircle cx=\'350\' cy=\'125\' r=\'4\'/%3E%3C/g%3E%3C/svg%3E");background-size:420px 320px}\nmain{position:relative;z-index:1}main>header{padding:12px 0 16px;border-bottom:1px solid #38bdf82b}h1{letter-spacing:.035em;text-shadow:0 0 22px #38bdf829}\n.card,section{background:linear-gradient(145deg,#172c42f5,#101d30f5);border-color:#31516b;box-shadow:0 8px 24px #0003,inset 0 1px 0 #b5e8ff0c;position:relative;overflow:hidden}\n#cards .card{--accent:#38bdf8;background-image:radial-gradient(ellipse at 100% 0%,color-mix(in srgb,var(--accent) 15%,transparent),transparent 65%),linear-gradient(145deg,#172b40,#101c2e);border-top:2px solid var(--accent)}\n#cards .card:nth-child(2){--accent:#34d399}#cards .card:nth-child(3){--accent:#fbbf24}#cards .card:nth-child(4){--accent:#22d3ee}#cards .card:nth-child(5){--accent:#a78bfa}#cards .card:nth-child(6){--accent:#60a5fa}\n#cards .card::after{content:"";position:absolute;right:-18px;bottom:-24px;width:95px;height:95px;border:1px solid var(--accent);border-radius:50%;box-shadow:0 0 0 12px #ffffff08,0 0 0 24px #ffffff04;opacity:.13;pointer-events:none}\n#cards .val{position:relative;z-index:1}#cards .card:hover{border-color:var(--accent)}\nbody.light{background-color:#e9f1f8;background-image:radial-gradient(ellipse at 10% 0%,#b8e5f6,transparent 50%),linear-gradient(90deg,#467ca012 1px,transparent 1px),linear-gradient(0deg,#467ca012 1px,transparent 1px),linear-gradient(145deg,#edf5fb,#dbe9f4);background-size:auto,32px 32px,32px 32px,auto}body.light::before{opacity:.10}body.light h1{text-shadow:none}body.light section,body.light .card{background:#ffffffed;border-color:#b8d0e0;box-shadow:0 6px 20px #24476612}body.light #cards .card{background-image:linear-gradient(145deg,#fff,#edf6fb);border-top-color:var(--accent)}\n@media(max-width:600px){body{background-attachment:scroll}main{padding:14px}body::before{background-size:320px 245px}}\n\n/* V1.5 Functional card watermarks */\n#cards .card::after{right:8px;bottom:8px;width:88px;height:88px;border:0;border-radius:0;box-shadow:none;background-repeat:no-repeat;background-position:center;background-size:contain;opacity:.22;z-index:0;pointer-events:none}\n#cards .card>small,#cards .card>.val,#cards .card>.arc{position:relative;z-index:1}\n#cards .card:nth-child(4)::after,#cards .card:nth-child(5)::after{width:70px;height:70px;right:8px;bottom:5px;opacity:.12}\nbody.light #cards .card::after{opacity:.19}body.light #cards .card:nth-child(4)::after,body.light #cards .card:nth-child(5)::after{opacity:.10}\n#cards .card:nth-child(1)::after{background-image:url("data:image/svg+xml,%3Csvg%20xmlns%3D%22http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%22%20viewBox%3D%220%200%20100%20100%22%3E%3Cg%20fill%3D%22none%22%20stroke%3D%22%2338bdf8%22%20stroke-width%3D%225%22%20stroke-linecap%3D%22round%22%20stroke-linejoin%3D%22round%22%3E%3Cpath%20d%3D%22M55%205%2025%2056h28L43%2095%2080%2042H51z%22%2F%3E%3C%2Fg%3E%3C%2Fsvg%3E")}\n#cards .card:nth-child(2)::after{background-image:url("data:image/svg+xml,%3Csvg%20xmlns%3D%22http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%22%20viewBox%3D%220%200%20100%20100%22%3E%3Cg%20fill%3D%22none%22%20stroke%3D%22%2334d399%22%20stroke-width%3D%225%22%20stroke-linecap%3D%22round%22%20stroke-linejoin%3D%22round%22%3E%3Crect%20x%3D%2216%22%20y%3D%2219%22%20width%3D%2268%22%20height%3D%2262%22%20rx%3D%229%22%2F%3E%3Cpath%20d%3D%22M26%2051h48M36%2035v7m28-7v7M36%2065h28%22%2F%3E%3Ccircle%20cx%3D%2272%22%20cy%3D%2268%22%20r%3D%222%22%2F%3E%3C%2Fg%3E%3C%2Fsvg%3E")}\n#cards .card:nth-child(3)::after{background-image:url("data:image/svg+xml,%3Csvg%20xmlns%3D%22http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%22%20viewBox%3D%220%200%20100%20100%22%3E%3Cg%20fill%3D%22none%22%20stroke%3D%22%23fbbf24%22%20stroke-width%3D%225%22%20stroke-linecap%3D%22round%22%20stroke-linejoin%3D%22round%22%3E%3Crect%20x%3D%229%22%20y%3D%2227%22%20width%3D%2277%22%20height%3D%2247%22%20rx%3D%227%22%2F%3E%3Cpath%20d%3D%22M86%2042h7v17h-7M48%2034%2033%2052h16l-7%2015%2024-24H50z%22%2F%3E%3C%2Fg%3E%3C%2Fsvg%3E")}\n#cards .card:nth-child(4)::after{background-image:url("data:image/svg+xml,%3Csvg%20xmlns%3D%22http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%22%20viewBox%3D%220%200%20100%20100%22%3E%3Cg%20fill%3D%22none%22%20stroke%3D%22%2322d3ee%22%20stroke-width%3D%225%22%20stroke-linecap%3D%22round%22%20stroke-linejoin%3D%22round%22%3E%3Crect%20x%3D%2210%22%20y%3D%2229%22%20width%3D%2276%22%20height%3D%2243%22%20rx%3D%226%22%2F%3E%3Cpath%20d%3D%22M86%2042h7v17h-7M23%2040v21m16-21v21m16-21v21m16-21v21%22%2F%3E%3C%2Fg%3E%3C%2Fsvg%3E")}\n#cards .card:nth-child(5)::after{background-image:url("data:image/svg+xml,%3Csvg%20xmlns%3D%22http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%22%20viewBox%3D%220%200%20100%20100%22%3E%3Cg%20fill%3D%22none%22%20stroke%3D%22%23a78bfa%22%20stroke-width%3D%225%22%20stroke-linecap%3D%22round%22%20stroke-linejoin%3D%22round%22%3E%3Cpath%20d%3D%22M12%2077a38%2038%200%201%201%2076%200M20%2056l7%204m23-23v9m30%2010-7%204M50%2077l20-25%22%2F%3E%3Ccircle%20cx%3D%2250%22%20cy%3D%2277%22%20r%3D%225%22%2F%3E%3C%2Fg%3E%3C%2Fsvg%3E")}\n#cards .card:nth-child(6)::after{background-image:url("data:image/svg+xml,%3Csvg%20xmlns%3D%22http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%22%20viewBox%3D%220%200%20100%20100%22%3E%3Cg%20fill%3D%22none%22%20stroke%3D%22%2360a5fa%22%20stroke-width%3D%225%22%20stroke-linecap%3D%22round%22%20stroke-linejoin%3D%22round%22%3E%3Cpath%20d%3D%22M4%2050C12%2050%2012%2022%2025%2022s13%2056%2025%2056%2013-56%2025-56%2013%2028%2021%2028M5%2087h90%22%2F%3E%3C%2Fg%3E%3C%2Fsvg%3E")}\n\n/* V1.6 Professional NOC */\n.brand16{display:flex;align-items:center;gap:12px}.brand16 svg{width:40px;height:40px;color:#22d3ee;background:#22d3ee15;border:1px solid #22d3ee55;border-radius:9px;padding:5px}.nav16{display:flex;align-items:center;gap:8px;flex-wrap:wrap;margin:14px 0}.nav16 a{text-decoration:none}.nav16 span{margin-left:auto;font-variant-numeric:tabular-nums;color:#38bdf8}.flow16{display:grid;grid-template-columns:minmax(0,1fr) 40px minmax(0,1fr) 40px minmax(0,1fr);grid-template-rows:auto 30px auto;max-width:720px;margin:22px auto;align-items:center;justify-items:center;gap:6px}.node16{width:100%;min-height:118px;border:1px solid currentColor;border-radius:14px;padding:12px 4px;display:flex;flex-direction:column;align-items:center;gap:5px;background:#38bdf80a;text-align:center}.node16 svg{width:44px;height:44px}.node16 small{font-variant-numeric:tabular-nums}.source16{color:#38bdf8;grid-column:1;grid-row:1}.ups16{color:#22d3ee;grid-column:3;grid-row:1}.load16{color:#34d399;grid-column:5;grid-row:1}.battery16{color:#fbbf24;grid-column:3;grid-row:3}.flow16 #wire1{grid-column:2;grid-row:1}.flow16 #wire2{grid-column:4;grid-row:1}.flow16 #flow{grid-column:3;grid-row:2}.flow16>span{font-size:26px}.duration16{grid-column:5;grid-row:3;display:grid;gap:6px;text-align:center}.duration16 strong{font-size:23px;font-variant-numeric:tabular-nums}.flow16[data-mode=battery] .source16{color:#fb7185}.flow16[data-mode=unknown] .node16{color:#94a3b8}.resource16{display:grid;grid-template-columns:repeat(auto-fit,minmax(130px,1fr));gap:10px;margin:14px 0}.tile16{display:grid;gap:7px;position:relative;overflow:hidden;border:1px solid #38bdf835;background:#38bdf808;padding:15px;border-radius:11px}.tile16 strong{font-size:22px;font-variant-numeric:tabular-nums}.symbol16{font-size:26px;color:#38bdf8}.tile16:nth-child(2) .symbol16{color:#34d399}.tile16:nth-child(3) .symbol16{color:#a78bfa}.tile16:nth-child(4) .symbol16{color:#fbbf24}#stats .card{border-top:2px solid #eab308}#stats .card::after{content:"◷";position:absolute;right:15px;bottom:0;font-size:78px;color:#eab30820;pointer-events:none}#cards .val small{color:var(--accent)}#cards .card>small{display:block;min-height:22px}body.light .node16{background:#e8f4fa}body.light .source16,body.light .ups16{color:#036987}body.light .load16{color:#087b50}body.light .battery16{color:#956000}body.light .flow16[data-mode=battery] .source16{color:#b91c1c}body.light .tile16{background:#eef6fb}body.light .nav16 span{color:#075985}@media(max-width:600px){.flow16{grid-template-columns:minmax(0,1fr) 18px minmax(0,1fr) 18px minmax(0,1fr);gap:3px}.node16{min-height:100px;font-size:11px}.node16 svg{width:32px;height:32px}.duration16 strong{font-size:15px}.flow16>span{font-size:17px}.nav16 span{margin-left:0}.brand16{font-size:20px}.tile16 strong{font-size:19px}}\n\n/* V2.0 RC1 Universal navigation */\nmain{max-width:1440px;padding:24px 26px 24px 240px;min-height:100vh}main>header{min-height:80px} .nav20{position:fixed;left:0;top:0;bottom:0;width:215px;margin:0;display:flex;flex-direction:column;align-items:stretch;justify-content:flex-start;padding:24px 12px;background:#0c192a;border-right:1px solid #29465c;z-index:10;overflow:auto}.nav20:before{content:"ANDHARA UPS";font-weight:800;color:#22d3ee;letter-spacing:.08em;padding:12px 8px 24px}.nav20 a{background:transparent;padding:12px 14px;color:#a9bed0}.nav20 a.active20{background:#16435b;color:#67e8f9;font-weight:700}.nav20 span{margin:24px 0 0;text-align:center}.nav20 button{margin:4px 0}.nav20 a:hover{background:#17354b}.light .nav20{background:#e5eef5;border-color:#b8d0e0}.light .nav20 a{color:#29465c}.light .nav20 a.active20{background:#c6e4f4;color:#075985}#universalCards20{display:grid;grid-template-columns:repeat(auto-fit,minmax(240px,1fr));gap:12px}#universalCards20 .card{padding:14px;box-shadow:none}#universalCards20 dl{display:grid;grid-template-columns:1fr 1fr;gap:5px;margin:8px 0}#universalCards20 dd{margin:0;text-align:right;overflow-wrap:anywhere}#universalCards20 dt{color:inherit;opacity:.7}#title20{font-size:22px;margin-top:24px} [hidden]{display:none!important}#hosts20 textarea{background:transparent;color:inherit;border:1px solid #64748b;border-radius:6px;padding:8px} @media(max-width:700px){main{padding:12px}.nav20{position:static;width:auto;display:grid;grid-template-columns:repeat(2,minmax(0,1fr));padding:8px;margin:12px 0;border-radius:10px}.nav20:before{display:none}.nav20 span{margin:8px 0}.nav20 a{padding:9px}}\n/* RC2 Professional UI */\nmain{max-width:none;margin:0;padding:24px 34px 32px 250px}body::before{opacity:.055}main>header{min-height:72px}#title20{font-size:26px;margin:24px 0 16px}.nav20{width:222px;padding:24px 12px}.nav20 a{display:flex;align-items:center;gap:11px}.nav20 a svg{width:18px;height:18px;flex:none;stroke:currentColor;fill:none;stroke-width:1.7}.nav20 button{min-height:34px}.rc2grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(155px,1fr));gap:12px;margin:0 0 16px}.rc2grid .card{min-height:100px}.rc2grid strong{display:block;font-size:26px;margin-top:8px;font-variant-numeric:tabular-nums}.rc2bar{display:flex;gap:10px;align-items:center;flex-wrap:wrap;margin:0 0 14px}.rc2bar>*{max-width:100%}.rc2table{overflow-x:auto}.rc2table table{min-width:550px}.rc2table td{vertical-align:middle}.rc2table small{display:block}.rc2badge{font-weight:700;font-size:12px}.rc2tabs{display:flex;gap:8px;flex-wrap:wrap;margin:0 0 18px}.rc2tabs button.active{background:#16435b;color:#67e8f9}.rc2panel{padding:16px;border:1px solid #31516b;border-radius:10px;margin:12px 0}.rc2panel label{display:block;margin-bottom:9px}.rc2panel input:not([type=checkbox]){width:100%}.rc2muted{color:#9caec5}.rc2empty{padding:24px;text-align:center}.rc2danger{color:#fb7185}.rc2form{display:grid;grid-template-columns:repeat(auto-fit,minmax(200px,1fr));gap:12px}.rc2form label{display:grid;gap:6px}.rc2form input{width:100%}.rc2split{display:grid;grid-template-columns:minmax(0,1.3fr) minmax(0,1fr);gap:16px}.rc2split>section{margin:0}.rc2collapsed .nav20{width:64px}.rc2collapsed .nav20:before,.rc2collapsed .nav20 a span,.rc2collapsed #clock16,.rc2collapsed #full16{display:none}.rc2collapsed main{padding-left:94px}.rc2collapsed .nav20 a{justify-content:center;padding:12px 0}.light .rc2muted{color:#475569}.light .rc2panel{border-color:#b8d0e0}#cards .card{min-width:0}#rc2root section{margin:12px 0}#rc2root button{cursor:pointer}#rc2root input,#rc2root select{max-width:100%}@media(max-width:850px){main,.rc2collapsed main{padding:14px}.nav20,.rc2collapsed .nav20{position:static;width:auto;display:grid;grid-template-columns:repeat(2,minmax(0,1fr));margin:12px 0;padding:8px}.rc2collapsed .nav20 a span{display:inline}.rc2split{grid-template-columns:1fr}.rc2grid{grid-template-columns:repeat(2,minmax(0,1fr))}.rc2grid .card{padding:12px}.rc2grid strong{font-size:21px}}\n\n.nav20 a span{margin:0;text-align:left;color:inherit}.nav20 #clock16{margin:18px 0 0}.rc2table td:nth-child(2){overflow-wrap:anywhere}.rc2table td{white-space:normal}\n/* RC4 Professional UPS Wizard */\n#rc2root .wizard44{position:fixed;inset:0;z-index:10000;background:#020817bd;display:flex;align-items:center;justify-content:center;padding:18px}#rc2root .wizard44[hidden]{display:none!important}#rc2root .wizard44>section{width:min(800px,100%);max-height:90vh;overflow:auto;background:var(--panel,#152238);padding:24px;box-shadow:0 20px 80px #0008}#rc2root .wizard44 .rc2form{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:14px}#rc2root .wizard44 .wide44{grid-column:1/-1}#rc2root .wizard44 label[hidden]{display:none!important}#rc2root .wizard44 button:disabled{opacity:.45;cursor:not-allowed}#rc2root .wizard44 pre{white-space:pre-wrap;overflow-wrap:anywhere;font:inherit;line-height:1.6;padding:12px;border:1px solid #64748b66;border-radius:8px}@media(max-width:600px){#rc2root .wizard44 .rc2form{grid-template-columns:1fr}}\n#rc2root form.rc2form{align-items:start}#rc2root form.rc2form label{display:grid;gap:8px}#rc2root form.rc2form select,#rc2root form.rc2form input{width:100%}#rc2root form.rc2form p{grid-column:1/-1} /* RC5 Neon Professional — local CSS, live data unchanged */\n:root{--side5:clamp(242px,17.5vw,292px)}\nbody{background:#041121;background-image:radial-gradient(ellipse at 34% 0%,#07436565,transparent 53%),linear-gradient(145deg,#051c30,#03101f 64%);background-attachment:fixed;font:15px/1.45 system-ui,sans-serif;color:#eef7ff}body::before{display:none}main{max-width:none;margin:0;padding:12px 26px 28px calc(var(--side5) + 34px)}main>header{padding:0 0 10px;min-height:94px;border-bottom:1px solid #23506b;position:relative;background:radial-gradient(circle at 88% 5%,#145d8530,transparent 55%)}main>header h1{font-size:clamp(20px,1.7vw,28px);font-weight:800;letter-spacing:.015em}main>header p{margin:5px 0 0;color:#a9c5d9}main>header small{font-size:12px}#status{padding:8px 16px;border:1px solid currentColor;border-radius:13px;background:#031a2044;font-size:14px;white-space:nowrap}.brand16 svg{border:0;background:none;color:#00e5ff;width:35px;height:35px;filter:drop-shadow(0 0 5px #00c9f255)}\n.nav20{width:var(--side5);padding:24px 23px 22px;gap:4px;display:flex;flex-direction:column;align-items:stretch;overflow-y:auto;background:radial-gradient(ellipse at 5% 0%,#0b3851 0%,transparent 30%),linear-gradient(180deg,#041625,#041221 65%,#061c30);border-right:1px solid #175079;box-shadow:inset -1px 0 #00b9ff14}.nav20:before{display:none!important;content:none}.brand5{display:flex;align-items:center;gap:12px;padding:0 0 23px;margin:0 0 17px;border-bottom:1px solid #23506b;min-height:74px}.brand5 .logo5{color:#00e5ff;width:46px;height:49px;flex:none;filter:drop-shadow(0 0 7px #00bfff88)}.brand5 .brandtext5{flex:1;min-width:0}.brand5 strong{display:block;color:#f4f9ff;font-size:18px;font-weight:800;white-space:nowrap;letter-spacing:-.4px}.brand5 small{display:block;color:#adc9dc;font-size:13px;white-space:nowrap}.nav20 .collapse5{margin:0;padding:0;min-height:32px;width:32px;flex:none;border:1px solid #2e536f;border-radius:8px;font-size:21px;line-height:1;background:#13344c;color:#e1f5ff}.nav20 a{height:48px;min-height:48px;padding:0 16px;gap:17px;border:1px solid transparent;border-radius:12px;font-size:15px;color:#e2effb;transition:background .15s,border-color .15s}.nav20 a svg{width:23px;height:23px;color:#9dc4df;stroke-width:1.8}.nav20 a.active20{color:#f6feff;border-color:#00cde9;background:linear-gradient(110deg,#055477,#07334a);box-shadow:inset 0 0 18px #00ccee30,0 0 14px #00a8db17;font-weight:700}.nav20 a.active20 svg{color:#00e5ff}.nav20 a:hover{border-color:#2687ab;background:#0a334d}.nav20 a:focus-visible,button:focus-visible{outline:2px solid #22d3ee;outline-offset:2px}.sidewave5{flex:1;min-height:35px;position:relative;overflow:hidden;pointer-events:none}.sidewave5 svg{position:absolute;left:-24px;bottom:8%;width:calc(100% + 48px);height:115px;opacity:.75}.foot5{margin-top:auto;padding-top:20px;border-top:1px solid #23506b;display:grid;gap:15px}.timebox5{display:flex;align-items:center;gap:14px;padding:11px 15px;border:1px solid #235c7c;border-radius:13px;background:linear-gradient(120deg,#06314a,#0a1c30)}.timebox5 svg{width:27px;height:27px;color:#00dfff;flex:none}.nav20 #clock16{display:block;color:#f0f8ff;margin:0;text-align:left;font-weight:750;font-size:16px;white-space:nowrap}.date5{font-size:12px;color:#b9d5e7;margin-top:3px}.nav20 #full16{width:100%;margin:0;padding:12px;border:1px solid #347192;border-radius:10px;background:linear-gradient(120deg,#114661,#0c2339);color:#f0f8ff;font-weight:700;min-height:45px}.nav20 #full16:before{content:\'⛶\';font-size:21px;margin-right:13px;vertical-align:middle}.rc2collapsed .nav20{width:70px;padding:18px 8px}.rc2collapsed main{padding-left:94px}.rc2collapsed .brand5{flex-direction:column;gap:8px;padding-bottom:14px}.rc2collapsed .brandtext5,.rc2collapsed .timebox5,.rc2collapsed .sidewave5 svg{display:none}.rc2collapsed .brand5 .logo5{width:34px;height:36px}.rc2collapsed .nav20 a{padding:0;justify-content:center}.rc2collapsed .nav20 #full16{display:block;font-size:0;padding:7px}.rc2collapsed .nav20 #full16:before{margin:0;font-size:21px}\n#title20{display:flex;align-items:center;gap:12px;font-size:26px;margin:17px 0 13px;font-weight:800}#title20 svg{width:28px;height:28px;color:#00dfff;flex:none}section,.card{background:linear-gradient(135deg,#0b2b45,#071b30 70%,#0b2740);border:1px solid #275c84;border-radius:15px;box-shadow:none}section{padding:16px 18px}section h3{font-size:19px;margin:0 0 14px;font-weight:750;display:flex;align-items:center;gap:10px}section h3 svg,#flow20 header b svg{width:25px;height:25px;color:#40cce9;flex:none}#rc2root .dashkpi5{grid-template-columns:repeat(4,minmax(0,1fr));gap:14px;margin:0 0 20px}.dashkpi5 .card{display:flex;align-items:center;gap:18px;min-height:92px;padding:14px 22px;position:relative;overflow:hidden;border-color:var(--tint5);background:radial-gradient(ellipse at 95% 100%,color-mix(in srgb,var(--tint5) 21%,transparent),transparent 65%),linear-gradient(125deg,#0b2c45,#071a2e)}.dashkpi5 .card:before{content:\'\';position:absolute;right:-14%;bottom:-35%;width:75%;height:58%;border-radius:50%;border:1px solid var(--tint5);opacity:.14;transform:rotate(-15deg);pointer-events:none}.dashkpi5 .kpiicon5{flex:none;width:44px;height:48px;color:var(--tint5);padding-right:12px;border-right:1px solid #40718c;box-sizing:content-box}.dashkpi5 .card small{color:#edf6ff;font-size:14px}.dashkpi5 strong{font-size:30px!important;margin:1px 0 0;line-height:1.1}.rc2table{border:1px solid #204968;border-radius:11px;overflow-x:auto;background:#071d31}.rc2table table{margin:0}.rc2table th{background:#10344f;color:#eff9ff;font-weight:700}.rc2table td,.rc2table th{padding:10px 18px;border-color:#204968}.rc2table a,.rc2table button{border:1px solid #2877a2;background:#0d3554;color:#70dfff;border-radius:7px;text-decoration:none;padding:6px 13px}.rc2badge{display:inline-block;border:1px solid currentColor;border-radius:8px;padding:4px 10px;white-space:nowrap}.device5{display:flex;align-items:center;gap:13px}.device5 svg{width:38px;height:38px;color:#43c9e9;flex:none}.device5 strong{font-size:14px}.device5 small{font-weight:400}.tablehint5{display:block;padding:9px 14px;margin-top:0;background:#0c2d47;border-radius:0 0 10px 10px;color:#bfdaec}\n#updated{display:block;margin:8px 0 10px;font-size:13px;color:#bed9ea}#cards{grid-template-columns:repeat(6,minmax(0,1fr));gap:12px;margin:0 0 18px}#cards .card{position:relative;min-height:136px;padding:17px 15px 12px;border-color:var(--metric5,#287bab);background:radial-gradient(ellipse at 100% 100%,color-mix(in srgb,var(--metric5,#287bab) 15%,transparent),transparent 75%),linear-gradient(130deg,#0d304b,#071b2f);overflow:hidden}#cards .card:after,#cards .card:before{content:none!important}#cards .card>small{display:flex;align-items:center;gap:10px;color:#eff8ff;font-size:12px;min-height:29px;white-space:normal}#cards .metricicon5{width:25px;height:25px;color:var(--metric5);flex:none}#cards .val{font-size:clamp(23px,1.8vw,31px);margin:8px 0 0;color:#f5faff;white-space:nowrap}#cards .val small{color:var(--metric5)!important;font-size:.8em}#cards .arc{height:46px;width:100%;margin:2px 0 0}#cards .arc path:last-child{stroke:var(--metric5)}#cards .wave5{width:100%;height:32px;display:block;margin-top:5px;color:var(--metric5);opacity:.6}#flow20{background:radial-gradient(ellipse at 15% 100%,#005f8a35,transparent 40%),radial-gradient(ellipse at 88% 95%,#005f8a28,transparent 40%),linear-gradient(135deg,#0a2d48,#061a2e);position:relative;overflow:hidden}#flow20 header b{font-size:19px;display:flex;align-items:center;gap:10px}#flow20 .flow16{max-width:680px;margin:16px auto 12px;grid-template-columns:minmax(0,1fr) 40px minmax(0,1fr) 40px minmax(0,1fr);grid-template-rows:auto 25px auto}.flow16 .node16{min-height:106px;padding:10px 6px;background:linear-gradient(140deg,#0b3955,#062339);border-radius:15px;box-shadow:inset 0 0 15px #00bfff18,0 5px 13px #00a7db15}.flow16 .node16 svg{width:38px;height:38px}.flow16 .source16,.flow16 .ups16{color:#00d9fa}.flow16 .load16{color:#2ce1b2}.flow16 .node16 small{color:#e2f2ff}.flow16[data-mode=battery] .source16{color:#fb7185}.flow16[data-mode=unknown] .node16{color:#94a3b8}.flow16 .battery16{color:#fbbf24}.flow16[data-mode=online] #wire1,.flow16[data-mode=online] #wire2{color:#34e6b4}#theme{border:1px solid #376987;background:#153953;border-radius:10px}.flow16 .duration16{align-self:center}.flow16 .duration16 strong{font-size:19px}\nbody.light{background:#edf5fa;color:#172d42}body.light main>header{background:none}body.light .nav20{background:#e4f1f9;border-color:#aecbdc;box-shadow:none}body.light .brand5 strong,body.light .nav20 a{color:#16334d}body.light .brand5 small,body.light .date5{color:#42637d}body.light .nav20 a svg{color:#39749c}body.light .nav20 a.active20{color:#075985;background:#c9eaf6;border-color:#58b4d8;box-shadow:none}body.light .timebox5{background:#f3f9fc}body.light .nav20 #clock16{color:#16334d}body.light .card,body.light section,body.light #cards .card,body.light #flow20,body.light .flow16 .node16{background:#fff;color:#172d42;box-shadow:none}body.light #cards .val,body.light #cards .card>small,body.light .dashkpi5 small,body.light .flow16 .node16 small{color:#172d42}body.light .rc2table{background:#fff}body.light .rc2table th,body.light .tablehint5{background:#e2eef5;color:#213c54}body.light #updated,body.light main>header p{color:#42637d}body.light .dashkpi5 .card{border-color:#b4d0e3}body.light .dashkpi5 strong{filter:brightness(.65)}body.light .rc2badge{filter:brightness(.65)}\n@media(max-width:1250px){#cards{grid-template-columns:repeat(3,minmax(0,1fr))}.dashkpi5 .card{padding:12px;gap:9px}.dashkpi5 .kpiicon5{width:27px;height:34px;padding-right:8px}.brand5 strong{font-size:15px}.nav20{padding-left:15px;padding-right:15px}}@media(max-width:850px){main,.rc2collapsed main{padding:14px}.nav20,.rc2collapsed .nav20{position:static;width:auto;display:grid;grid-template-columns:repeat(2,minmax(0,1fr));padding:12px;margin:14px 0;gap:5px;border-radius:12px}.brand5,.foot5{grid-column:1/-1}.brand5{padding-bottom:10px;margin:0;min-height:55px}.rc2collapsed .brand5{flex-direction:row}.rc2collapsed .brandtext5{display:block}.sidewave5{display:none}.foot5{display:flex;align-items:center;padding-top:8px;gap:8px}.timebox5{flex:1;padding:7px}.nav20 #full16{width:auto}.rc2collapsed .nav20 a span{display:inline}.rc2collapsed .nav20 a{justify-content:flex-start;padding:0 12px}.rc2collapsed .timebox5{display:flex}.rc2collapsed .nav20 #full16{font-size:13px}.nav20 .collapse5{display:none}#rc2root .dashkpi5{grid-template-columns:repeat(2,minmax(0,1fr));gap:9px}#cards{grid-template-columns:repeat(2,minmax(0,1fr))}#title20{font-size:22px}#flow20 .flow16{grid-template-columns:minmax(0,1fr) 17px minmax(0,1fr) 17px minmax(0,1fr);gap:3px}.flow16 .node16{font-size:11px;min-height:85px}.flow16 .node16 svg{width:30px;height:30px}.flow16 .duration16 strong{font-size:13px}}@media(prefers-reduced-motion:reduce){*{animation:none!important;transition:none!important}}\n\n/* RC6 Precision UI */\n#title20 svg,#title20 svg path{fill:none!important;stroke:#00dfff!important;stroke-width:1.8!important}\n#cards .card>small{font-size:14px;line-height:1.35}#cards .val{font-size:clamp(25px,1.9vw,34px)}#cards .card{min-height:150px}#cards .wave5{opacity:.85;height:36px}#cards .wave5 text{color:#a9c5d9}\n.dashkpi5 .card small{font-size:15px} .dashkpi5 strong{font-size:32px!important}.rc2table th,.rc2table td{font-size:14px}.device5 strong{font-size:15px}.device5 small{font-size:12px}#updated{font-size:14px}\n#flow20 .flow16{max-width:min(100%,940px);grid-template-columns:minmax(0,1fr) 52px minmax(0,1fr) 52px minmax(0,1fr);grid-template-rows:auto 30px auto;gap:9px;margin:22px auto 16px}#flow20 .node16{min-height:130px;padding:15px 8px;gap:8px}#flow20 .node16 svg{width:48px;height:48px}#flow20 .node16 strong{font-size:16px}#flow20 .node16 small{font-size:14px}#flow20 .duration16 strong{font-size:22px}#flow20 .duration16 small{font-size:13px}\nbody.light #title20 svg,body.light #title20 svg path{stroke:#087eaa!important}body.light #cards .wave5 text{color:#42637d}\n@media(max-width:850px){#flow20 .flow16{grid-template-columns:minmax(0,1fr) 17px minmax(0,1fr) 17px minmax(0,1fr);gap:3px}#flow20 .node16{min-height:90px;padding:8px 3px;gap:4px}#flow20 .node16 svg{width:29px;height:29px}#flow20 .node16 strong,#flow20 .node16 small{font-size:11px}#flow20 .duration16 strong{font-size:13px}#flow20 .duration16 small{font-size:10px}#cards .card>small{font-size:12px}#cards .val{font-size:23px}.dashkpi5 .card small{font-size:12px}.dashkpi5 strong{font-size:26px!important}}\n\n</style><main><header><div><small>POWER OPERATIONS / UNIVERSAL EDITION · V2.0 RC6 Universal Installer</small><h1 class="brand16"><svg viewBox="0 0 48 48" aria-hidden="true"><g fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="12" y="3" width="24" height="42" rx="4"/><rect x="17" y="9" width="14" height="9" rx="2"/><circle cx="24" cy="27" r="3"/><path d="M18 36h12m-12 4h12"/></g></svg>ANDHARA UPS MONITORING</h1><p id="upsname">Belum ada UPS terdaftar</p></div><div id="status">Memuat...</div></header><nav class="nav16 nav20" aria-label="Menu utama"><a href="/dashboard">Dashboard</a><a href="/devices">Perangkat UPS</a><a href="/monitoring">Monitoring</a><a href="/history">Riwayat</a><a href="/reports">Laporan</a><a href="/notifications">Notifikasi</a><a href="/settings">Pengaturan</a><a href="/system">Sistem</a><span id="clock16"></span><button id="full16" type="button">Fullscreen</button></nav><h2 id="title20"></h2><div id="rc2root"></div><section id="universal20"><h3>Ringkasan UPS terdeteksi</h3><p id="count20"></p><div id="universalCards20">Memuat...</div><p id="universalErrors20"></p></section><section id="hosts20"><h3>Penemuan UPS NUT</h3><p>UPS lokal yang sudah memiliki driver NUT terdeteksi otomatis. Untuk lokasi lain, masukkan IP server NUT pada LAN/VPN, satu per baris. Port standar 3493.</p><textarea id="hostlist20" rows="4" style="width:100%" placeholder="192.168.1.20"></textarea><p><button id="savehosts20">Simpan host dan deteksi</button></p><small id="hostmsg20"></small></section><section id="notify20"><h3>Status Telegram</h3><p id="notify20status">Memuat...</p><a href="/settings">Buka pengaturan notifikasi</a></section><section id="secondaryHistory20"><h3>Riwayat UPS tambahan</h3><select id="target20"></select><div id="secondaryRows20"></div></section><small id="updated"></small><div class="grid" id="cards"></div><section id="flow20"><header><b>Aliran daya</b><button id="theme">Light / Dark</button></header><div class="flow16"><div class="node16 source16"><svg viewBox="0 0 48 48" aria-hidden="true"><g fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M24 3 8 43h32L24 3M12 31h24M16 20h16M4 16h40M8 24h32M12 31l24 12M36 31 12 43"/></g></svg><strong id="pln">PLN</strong><small id="vin16">—</small></div><span id="wire1">➜</span><div class="node16 ups16"><svg viewBox="0 0 48 48" aria-hidden="true"><g fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="12" y="3" width="24" height="42" rx="4"/><rect x="17" y="9" width="14" height="9" rx="2"/><circle cx="24" cy="27" r="3"/><path d="M18 36h12m-12 4h12"/></g></svg><strong>UPS</strong><small id="vout16">—</small></div><span id="wire2">➜</span><div class="node16 load16"><svg viewBox="0 0 48 48" aria-hidden="true"><g fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="4" y="5" width="40" height="10" rx="2"/><rect x="4" y="19" width="40" height="10" rx="2"/><rect x="4" y="33" width="40" height="10" rx="2"/><path d="M10 10h3m-3 14h3m-3 14h3m9-28h16m-16 14h16m-16 14h16"/></g></svg><strong>BEBAN</strong><small id="load16">—</small></div><span id="flow">↑</span><div class="node16 battery16"><svg viewBox="0 0 48 48" aria-hidden="true"><g fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="12" width="39" height="25" rx="4"/><path d="M42 20h4v9h-4M10 18v13m8-13v13m8-13v13m8-13v13"/></g></svg><strong id="bat">BATERAI</strong><small id="charge16">—</small></div><div class="duration16"><small>Durasi mode baterai</small><strong id="timer">00:00:00</strong></div></div><small>Durasi mode baterai teramati, bukan estimasi runtime.</small></section><div class="grid" id="stats"></div><section id="system20"><header><b>Resource Server</b></header><div id="resources" class="resource16">Memuat...</div></section><section id="chart20"><header><b>Grafik historis UPS utama</b><select id="metric"></select><select id="period"><option value="0.083333">5 menit</option><option value="0.25">15 menit</option><option value="1" selected>1 jam</option><option value="24">24 jam</option><option value="168">7 hari</option><option value="720">30 hari</option></select><a href="/export.csv">Export CSV</a></header><div class="resource16" id="chartstats16"></div><canvas id="chart"></canvas><small>Sampel disimpan setiap menit. Celah data tidak dianggap sebagai pemadaman.</small></section><section id="history16"><h3>Riwayat perubahan status (24 jam)</h3><p id="summary"></p><table><thead><tr><th>Waktu WIB</th><th>Status</th><th>Durasi teramati</th></tr></thead><tbody id="events"></tbody></table></section><section id="settings16"><h3>Pengaturan</h3><form id="settings"><div class="grid"><label>Nama UPS<input name="name" required maxlength="80"></label><label>Lokasi<input name="location" required maxlength="80"></label><label>Username<input name="username" required maxlength="40"></label><label>Password baru (kosong = tetap)<input name="password" type="password" minlength="8" autocomplete="new-password"></label><label>Ambang baterai (%)<input name="low" type="number" min="5" max="90" required></label></div><p><label><input type="checkbox" name="telegram"> Aktifkan Telegram</label></p><div class="grid"><label>Bot token (kosong = tetap)<input name="bot" type="password"></label><label>Chat ID<input name="chat"></label></div><p><label><input type="checkbox" name="whatsapp"> Aktifkan WhatsApp webhook</label></p><div class="grid"><label>URL HTTPS webhook<input name="webhook" type="url"></label><label>Bearer token (kosong = tetap)<input name="token" type="password"></label></div><h4>Pengaturan notifikasi</h4><p><label><input type="checkbox" name="off"> Mode baterai</label></p><p><label><input type="checkbox" name="on"> PLN kembali normal</label></p><p><label><input type="checkbox" name="lowbat"> Baterai lemah</label></p><p><label><input type="checkbox" name="lost"> Data UPS terputus</label></p><p><label><input type="checkbox" name="restored"> Data UPS pulih</label></p><p><label><input type="checkbox" name="boot"> Service dimulai</label></p><p><label><input type="checkbox" name="reminder"> Pengingat mode baterai</label></p><p><label><input type="checkbox" name="daily"> Laporan harian 21:00 WIB</label></p><label>Interval pengingat (menit)<input name="interval" type="number" min="5" max="1440" required></label><p id="botresult"></p><button type="submit">Simpan pengaturan</button> <button type="button" id="testtg">Tes Telegram</button> <button type="button" id="testwa">Tes WhatsApp</button><p id="settingmsg"></p><p id="notifyresult"></p></form><small>Webhook menerima JSON {message: teks}; gateway harus mendukung format ini. Gunakan LAN tepercaya/VPN.</small></section><footer>Monitoring read-only • NUT lokal • Tidak mengirim perintah shutdown</footer></main><script>\nfunction tiles16(id,items){let root=document.getElementById(id);root.replaceChildren();for(let [symbol,label,value,unit] of items){let card=document.createElement(\'div\');card.className=\'tile16\';let i=document.createElement(\'span\');i.className=\'symbol16\';i.textContent=symbol;let l=document.createElement(\'small\');l.textContent=label;let v=document.createElement(\'strong\');v.textContent=value===null||value===undefined?\'—\':(typeof value===\'number\'?Number(value.toFixed(2)):value)+unit;card.append(i,l,v);root.append(card)}}\nconst fields=[[\'input.voltage\',\'Tegangan PLN\',\'V\'],[\'output.voltage\',\'Output UPS\',\'V\'],[\'battery.voltage\',\'Tegangan baterai\',\'V\'],[\'battery.charge\',\'Kapasitas baterai\',\'%\'],[\'ups.load\',\'Beban UPS\',\'%\'],[\'output.frequency\',\'Frekuensi output\',\'Hz\']];const el=x=>document.getElementById(x);const date=t=>new Date(t*1000).toLocaleString(\'id-ID\',{timeZone:\'Asia/Jakarta\'});const dur=s=>Math.floor(s/3600)+\'j \'+Math.floor(s%3600/60)+\'m \'+s%60+\'d\';const label=s=>s===\'OL\'?\'PLN normal\':s===\'OB\'?\'Mode baterai\':\'Data tidak tersedia\';fields.forEach(f=>el(\'metric\').add(new Option(f[1],f[0])));async function live(){try{let d=await(await fetch(\'/api/live\')).json();let s=d.ok?d.status.split(\' \'):[];el(\'status\').textContent=s.includes(\'OB\')?\'● UPS MODE BATERAI\':s.includes(\'OL\')?\'● PLN NORMAL\':\'● DATA TIDAK TERSEDIA\';el(\'status\').style.color=s.includes(\'OL\')?\'#4ade80\':\'#fbbf24\';el(\'updated\').textContent=d.t?\'Update: \'+date(d.t):\'Menunggu data\';el(\'cards\').innerHTML=fields.map(f=>\'<div class="card"><small>\'+f[1]+\'</small><div class="val">\'+(d.ok&&Number.isFinite(d[f[0]])?d[f[0]]:\'—\')+\' <small>\'+f[2]+\'</small></div>\'+((f[2]===\'%\'&&d.ok&&Number.isFinite(d[f[0]]))?\'<svg class="arc" viewBox="0 0 120 65"><path d="M10 60 A50 50 0 0 1 110 60" fill="none" stroke="#64748b55" stroke-width="9"/><path d="M10 60 A50 50 0 0 1 110 60" fill="none" stroke="#38bdf8" stroke-width="9" pathLength="100" stroke-dasharray="\'+Math.max(0,Math.min(100,d[f[0]]))+\' 100"/></svg>\':\'\')+\'</div>\').join(\'\');let ob=s.includes(\'OB\'),ol=s.includes(\'OL\');el(\'pln\').textContent=ob?\'PLN / tidak menyuplai\':ol?\'PLN NORMAL\':\'PLN ?\';el(\'wire1\').className=ob?\'off\':ol?\'flowing\':\'\';el(\'wire1\').textContent=ob?\'✕\':\'➜\';el(\'wire2\').className=ob||ol?\'flowing\':\'\';el(\'bat\').className=ob?\'battery\':\'\';el(\'flow\').className=ob?\'flowing\':\'\';el(\'flow\').textContent=ob?\'↑\':\'—\';for(let [id,key,unit] of [[\'vin16\',\'input.voltage\',\' V\'],[\'vout16\',\'output.voltage\',\' V\'],[\'load16\',\'ups.load\',\'%\'],[\'charge16\',\'battery.charge\',\'%\']])el(id).textContent=d.ok&&Number.isFinite(d[key])?d[key]+unit:\'—\';document.querySelector(\'.flow16\').dataset.mode=ob?\'battery\':ol?\'online\':\'unknown\';window.onBattery=ob;window.batterySince=d.since; if(!ob)el(\'timer\').textContent=\'00:00:00\';}catch(e){window.onBattery=false;el(\'timer\').textContent=\'—\';el(\'status\').textContent=\'Koneksi dashboard terputus\';el(\'cards\').textContent=\'Data tidak tersedia\';document.querySelector(\'.flow16\').dataset.mode=\'unknown\';for(let id of [\'vin16\',\'vout16\',\'load16\',\'charge16\'])el(id).textContent=\'—\';for(let id of [\'wire1\',\'wire2\',\'flow\',\'bat\'])el(id).className=\'\';el(\'pln\').textContent=\'PLN ?\'}}\nasync function history(){try{let r=await(await fetch(\'/api/history?h=\'+el(\'period\').value)).json(),k=el(\'metric\').value,cv=el(\'chart\'),w=cv.clientWidth,h=230;cv.width=w;cv.height=h;let c=cv.getContext(\'2d\'),a=r.samples.map(x=>[x.t,x.data[k]]),valid=a.filter(x=>Number.isFinite(x[1]));window.upsHistory6=r;window.dispatchEvent(new Event(\'ups-history6\'));tiles16(\'chartstats16\',[[\'↓\',\'Minimum\',valid.length?Math.min(...valid.map(x=>x[1])):null,fields.find(f=>f[0]===k)[2]],[\'≈\',\'Rata-rata\',valid.length?valid.reduce((a,x)=>a+x[1],0)/valid.length:null,fields.find(f=>f[0]===k)[2]],[\'↑\',\'Maksimum\',valid.length?Math.max(...valid.map(x=>x[1])):null,fields.find(f=>f[0]===k)[2]]]);c.fillStyle=\'#9caec5\';if(!valid.length){c.fillText(\'Belum ada data historis\',20,30)}else{let lo=Math.min(...valid.map(x=>x[1]))-1,hi=Math.max(...valid.map(x=>x[1]))+1,start=r.now-r.hours*3600;for(let i=0;i<5;i++){let y=15+i*45;c.fillText((hi-(hi-lo)*i/4).toFixed(1),0,y);c.strokeStyle=\'#263a53\';c.beginPath();c.moveTo(45,y);c.lineTo(w-8,y);c.stroke()}c.strokeStyle=\'#38bdf8\';c.lineWidth=2;c.beginPath();let prev=null;for(let [t,v] of a){if(!Number.isFinite(v)){prev=null;continue}let x=45+(w-53)*(t-start)/(r.now-start),y=15+180*(hi-v)/(hi-lo);if(prev&&t-prev<=Math.max(130,r.hours*3600/1000*2))c.lineTo(x,y);else c.moveTo(x,y);c.fillRect(x-1,y-1,3,3);prev=t}c.stroke();let grad=c.createLinearGradient(0,15,0,195);grad.addColorStop(0,\'#38bdf844\');grad.addColorStop(1,\'#38bdf800\');let seg=[];function fillseg(){if(seg.length>1){c.beginPath();c.moveTo(seg[0][0],195);for(let [x,y] of seg)c.lineTo(x,y);c.lineTo(seg[seg.length-1][0],195);c.closePath();c.fillStyle=grad;c.fill()}seg=[]}let last=null;for(let [t,v] of a){if(!Number.isFinite(v)){fillseg();last=null;continue}if(last!==null&&t-last>Math.max(130,r.hours*3600/1000*2))fillseg();seg.push([45+(w-53)*(t-start)/(r.now-start),15+180*(hi-v)/(hi-lo)]);last=t}fillseg();c.fillStyle=\'#9caec5\';c.fillText(date(start),45,222);c.fillText(date(r.now),Math.max(45,w-145),222)}let total=0,count=0;let rows=r.events.map((e,i)=>{let end=r.events[i+1]?.t??r.now,seconds=Math.max(0,end-Math.max(e.t,r.now-86400));if(e.state===\'OB\'){total+=seconds;if(e.t>=r.now-86400)count++}return \'<tr><td>\'+date(e.t)+\'</td><td>\'+label(e.state)+\'</td><td>\'+dur(seconds)+\'</td></tr>\'});el(\'events\').innerHTML=rows.reverse().join(\'\');el(\'summary\').textContent=\'Peralihan ke baterai: \'+count+\' | Durasi mode baterai teramati: \'+dur(total)}catch(e){window.upsHistory6=null;window.dispatchEvent(new Event(\'ups-history6\'));el(\'summary\').textContent=\'Gagal memuat riwayat\'}}el(\'theme\').onclick=()=>{document.body.classList.toggle(\'light\');localStorage.setItem(\'upsTheme\',document.body.classList.contains(\'light\')?\'light\':\'dark\')};if(localStorage.getItem(\'upsTheme\')===\'light\')document.body.classList.add(\'light\');setInterval(()=>{if(window.onBattery&&window.batterySince){let n=Math.max(0,Math.floor(Date.now()/1000-window.batterySince));el(\'timer\').textContent=[Math.floor(n/3600),Math.floor(n%3600/60),n%60].map(x=>String(x).padStart(2,\'0\')).join(\':\')}},1000);async function extras(){try{let x=await(await fetch(\'/api/stats\')).json();el(\'stats\').innerHTML=x.periods.map(p=>\'<div class="card"><small>\'+p.label+\'</small><div class="val">\'+p.count+\' kali</div><small>\'+dur(p.seconds)+\'</small></div>\').join(\'\');tiles16(\'resources\',[[\'▤\',\'RAM tersedia\',x.ram,\' MiB\'],[\'▣\',\'HDD tersedia\',x.disk,\' GiB\'],[\'◈\',\'CPU load 1 menit\',x.load,\'\'],[\'♨\',\'Suhu Server\',x.temp,\' °C\']])}catch(e){el(\'resources\').textContent=\'Data resource tidak tersedia\'}}extras();setInterval(extras,10000);el(\'metric\').onchange=history;el(\'period\').onchange=history;live();history();setInterval(live,2000);setInterval(history,60000);const form=el(\'settings\');async function loadSettings(){let c=await(await fetch(\'/api/settings\')).json();for(let k of [\'name\',\'location\',\'username\',\'low\',\'chat\',\'webhook\',\'interval\'])form.elements[k].value=c[k];for(let k of [\'telegram\',\'whatsapp\',\'off\',\'on\',\'lowbat\',\'lost\',\'restored\',\'boot\',\'reminder\',\'daily\'])form.elements[k].checked=c[k];if(!window.primaryIdentity6)el(\'upsname\').textContent=c.name+\' · \'+c.location}async function post(path,data){let r=await fetch(path,{method:\'POST\',headers:{\'Content-Type\':\'application/json\',\'X-UPS-Action\':\'1\'},body:JSON.stringify(data)});let x=await r.json();if(!r.ok)throw Error(x.error||\'Gagal\');return x}form.onsubmit=async e=>{e.preventDefault();let d=Object.fromEntries(new FormData(form));d.telegram=form.elements.telegram.checked;d.whatsapp=form.elements.whatsapp.checked;for(let k of [\'off\',\'on\',\'lowbat\',\'lost\',\'restored\',\'boot\',\'reminder\',\'daily\'])d[k]=form.elements[k].checked;try{let x=await post(\'/api/settings\',d);el(\'settingmsg\').textContent=x.changed?\'Akun berubah. Buka ulang dashboard di tab Incognito dengan akun baru.\':\'Pengaturan tersimpan\';for(let k of [\'password\',\'bot\',\'token\'])form.elements[k].value=\'\';if(!x.changed)loadSettings()}catch(e){el(\'settingmsg\').textContent=e.message}};for(let [id,channel] of [[\'testtg\',\'telegram\'],[\'testwa\',\'whatsapp\']])el(id).onclick=async()=>{try{await post(\'/api/test\',{channel});el(\'settingmsg\').textContent=\'Tes masuk antrean\'}catch(e){el(\'settingmsg\').textContent=e.message}};loadSettings();setInterval(async()=>{try{let x=await(await fetch(\'/api/notify\')).json();el(\'notifyresult\').textContent=x.result;el(\'botresult\').textContent=x.bot}catch(e){}},5000);;function clock16(){el(\'clock16\').textContent=new Date().toLocaleTimeString(\'id-ID\',{timeZone:\'Asia/Jakarta\'})+\' WIB\'}clock16();setInterval(clock16,1000);el(\'full16\').onclick=async()=>{try{if(document.fullscreenElement)await document.exitFullscreen();else await document.documentElement.requestFullscreen()}catch(e){el(\'full16\').textContent=\'Fullscreen tidak tersedia\'}};document.addEventListener(\'fullscreenchange\',()=>{el(\'full16\').textContent=document.fullscreenElement?\'Keluar fullscreen\':\'Fullscreen\'});\n;(()=>{\nconst p=location.pathname.slice(1)||\'dashboard\',root=el(\'rc2root\');\nconst titles={dashboard:\'Dashboard\',devices:\'Perangkat UPS\',monitoring:\'Monitoring UPS\',history:\'Riwayat kelistrikan\',reports:\'Laporan\',notifications:\'Notifikasi\',settings:\'Pengaturan\',system:\'Sistem\'};\nconst legacy={dashboard:[\'updated\',\'cards\',\'flow20\',\'chart20\'],devices:[\'hosts20\'],monitoring:[\'updated\',\'cards\',\'flow20\',\'chart20\'],history:[],reports:[\'stats\',\'chart20\'],notifications:[\'notify20\'],settings:[\'settings16\'],system:[\'system20\']};\nel(\'title20\').textContent=titles[p]||\'Dashboard\';el(\'status\').title=\'Status UPS utama\';for(const id of [\'universal20\',\'hosts20\',\'secondaryHistory20\',\'notify20\',\'updated\',\'cards\',\'flow20\',\'chart20\',\'history16\',\'stats\',\'settings16\',\'system20\'])el(id).hidden=!(legacy[p]||[]).includes(id);\nconst paths=[\'M3 3h7v7H3zM14 3h7v7h-7zM3 14h7v7H3zM14 14h7v7h-7z\',\'M3 7h16v10H3zM19 10h2v4h-2\',\'M2 12h5l3-8 4 16 3-8h5\',\'M3 12a9 9 0 1 0 3-7M3 3v6h6M12 7v6l4 2\',\'M4 20V10h4v10M10 20V4h4v16M16 20v-7h4v7\',\'M5 17h14l-2-3V8a5 5 0 0 0-10 0v6zM10 20h4\',\'M12 3v3m0 12v3M3 12h3m12 0h3M5 5l2 2m10 10 2 2M5 19l2-2M17 7l2-2M12 8a4 4 0 1 0 0 8 4 4 0 0 0 0-8\',\'M3 4h18v7H3zM3 13h18v7H3zM6 7h2m-2 9h2\'];\ndocument.querySelectorAll(\'.nav20 a\').forEach((a,i)=>{const n=a.textContent; a.innerHTML=\'<svg viewBox="0 0 24 24"><path d="\'+paths[i]+\'"/></svg><span></span>\';a.querySelector(\'span\').textContent=n;a.title=n;if(a.getAttribute(\'href\')===\'/\'+p){a.classList.add(\'active20\');a.setAttribute(\'aria-current\',\'page\')}});\nfunction node(tag,txt,cls){let e=document.createElement(tag);if(txt!==undefined)e.textContent=txt;if(cls)e.className=cls;return e}function btn(t,f){let b=node(\'button\',t);b.type=\'button\';b.onclick=f;return b}function section(title){let s=node(\'section\');s.append(node(\'h3\',title));root.append(s);return s}function grid(parent,items){let g=node(\'div\',undefined,\'rc2grid\');for(let [k,v,c] of items){let a=node(\'div\',undefined,\'card\');a.append(node(\'small\',k));let n=node(\'strong\',v);if(c)n.style.color=c;a.append(n);g.append(a)}parent.append(g);return g}function table(parent,heads,rows){let wrap=node(\'div\',undefined,\'rc2table\'),t=node(\'table\'),h=node(\'thead\'),tr=node(\'tr\');for(let x of heads)tr.append(node(\'th\',x));h.append(tr);t.append(h);let b=node(\'tbody\');for(let row of rows){let tr=node(\'tr\');for(let v of row){let td=node(\'td\');td.append(v instanceof Node?v:document.createTextNode(String(v)));tr.append(td)}b.append(tr)}t.append(b);wrap.append(t);parent.append(wrap);return wrap}\nconst collapse=btn(\'☰\',()=>{document.body.classList.toggle(\'rc2collapsed\');localStorage.setItem(\'upsCollapse\',document.body.classList.contains(\'rc2collapsed\')?\'1\':\'0\')});document.querySelector(\'.nav20\').prepend(collapse);if(localStorage.getItem(\'upsCollapse\')===\'1\')document.body.classList.add(\'rc2collapsed\');\nconst labelState={OL:\'PLN NORMAL\',OB:\'MODE BATERAI\',UNKNOWN:\'DATA TIDAK TERSEDIA\'},colors={OL:\'#34d399\',OB:\'#fbbf24\',UNKNOWN:\'#fb7185\'};function state(d){let e=node(\'span\',labelState[d.state]||\'UNKNOWN\',\'rc2badge\');e.style.color=colors[d.state]||colors.UNKNOWN;return e}\nconst metrics=[[\'input.voltage\',\'Tegangan PLN\',\'V\'],[\'output.voltage\',\'Output UPS\',\'V\'],[\'battery.charge\',\'Kapasitas baterai\',\'%\'],[\'ups.load\',\'Beban UPS\',\'%\'],[\'battery.voltage\',\'Tegangan baterai\',\'V\'],[\'output.frequency\',\'Frekuensi output\',\'Hz\'],[\'input.frequency\',\'Frekuensi input\',\'Hz\'],[\'ups.realpower\',\'Daya aktif\',\'W\'],[\'ups.power\',\'Daya semu\',\'VA\'],[\'ups.temperature\',\'Suhu UPS\',\'°C\'],[\'battery.temperature\',\'Suhu baterai\',\'°C\'],[\'battery.runtime\',\'Runtime dari UPS\',\'detik\'],[\'battery.health\',\'Kesehatan baterai\',\'\']];\nfunction value(d,k,u){let v=d.data[k];return v===undefined||v===null?\'—\':v+\' \'+u}let data={devices:[],hidden:[],hosts:[]},selected=\'\',editing=false,ready=false;const get=async path=>{let r=await fetch(path,{cache:\'no-store\'});if(!r.ok)throw Error(\'HTTP \'+r.status);return r.json()};let msg=node(\'p\',\'\',\'rc2muted\');function picker(parent,change){let s=node(\'select\');parent.append(s);s.onchange=()=>{selected=s.value;change()};return s}function options(sel){const old=selected;sel.replaceChildren(...data.devices.map(d=>new Option(d.name+\' · \'+d.location,d.target)));selected=data.devices.some(d=>d.target===old)?old:data.devices[0]?.target||\'\';sel.value=selected}\nlet sel,body,search,editor,historyFrom,historyTo,historyState;const primary=()=>!!data.primary&&selected===data.primary;\nfunction renderDashboard(){root.replaceChildren();let ds=data.devices;grid(root,[[\'Total UPS\',ds.length,\'#38bdf8\'],[\'PLN normal\',ds.filter(d=>d.state===\'OL\').length,\'#34d399\'],[\'Mode baterai\',ds.filter(d=>d.state===\'OB\').length,\'#fbbf24\'],[\'Data tidak tersedia\',ds.filter(d=>d.state===\'UNKNOWN\').length,\'#fb7185\']]);let sec=section(\'Status perangkat\');table(sec,[\'Perangkat\',\'Lokasi\',\'Status\',\'Baterai\',\'Beban\',\'\'],ds.map(d=>{let name=node(\'div\',d.name);name.append(node(\'small\',d.model));let link=node(\'a\',\'Detail\');link.href=\'/monitoring?target=\'+encodeURIComponent(d.target);return [name,d.location,state(d),value(d,\'battery.charge\',\'%\'),value(d,\'ups.load\',\'%\'),link]}));sec.append(node(\'small\',\'Detail aliran daya dan grafik UPS utama berada di bawah setelah perangkat ditambahkan.\'));}\nfunction renderDevices(){if(editing)return;body.replaceChildren();const q=search.value.toLowerCase();const ds=data.devices.filter(d=>[d.name,d.model,d.location,d.target].join(\' \').toLowerCase().includes(q));table(body,[\'Nama / Model\',\'Lokasi\',\'Driver\',\'Status\',\'Aksi\'],ds.map(d=>{let name=node(\'div\',d.name);name.append(node(\'small\',d.model),node(\'small\',d.target));let a=node(\'div\',undefined,\'rc2bar\');let l=node(\'a\',\'Monitor\');l.href=\'/monitoring?target=\'+encodeURIComponent(d.target);a.append(l,btn(\'Edit\',()=>edit(d)),btn(\'Tes\',async()=>{try{let r=await post(\'/api/rc2/test\',{target:d.target});msg.textContent=r.ok?\'Koneksi NUT berhasil\':\'Tidak ada respons\'}catch(e){msg.textContent=e.message}}));if(d.target!==data.primary)a.append(btn(\'Hapus\',async()=>{if(confirm(\'Sembunyikan perangkat dari monitoring? Riwayat tetap tersimpan.\')){try{await post(\'/api/rc2/device\',{target:d.target,action:\'hide\'});await refresh()}catch(e){msg.textContent=e.message}}}));return [name,d.location,d.data[\'driver.name\']||\'—\',state(d),a]}));for(let d of data.hidden){let line=node(\'p\',d.name+\' (disembunyikan) \');line.append(btn(\'Pulihkan\',async()=>{try{await post(\'/api/rc2/device\',{target:d.target,action:\'restore\'});await refresh()}catch(e){msg.textContent=e.message}}));body.append(line)}}\nfunction edit(d){editing=true;editor.hidden=false;editor.replaceChildren(node(\'h3\',\'Edit identitas perangkat\'));let f=node(\'form\',undefined,\'rc2form\');for(let [k,l] of [[\'name\',\'Nama\'],[\'location\',\'Lokasi\'],[\'model\',\'Model\']]){let a=node(\'label\',l),i=node(\'input\');i.name=k;i.value=d[k]||\'\';i.maxLength=80;i.required=k===\'name\';a.append(i);f.append(a)}let save=node(\'button\',\'Simpan\');save.type=\'submit\';f.append(save,btn(\'Batal\',()=>{editing=false;editor.hidden=true;renderDevices()}));f.onsubmit=async e=>{e.preventDefault();try{await post(\'/api/rc2/device\',{target:d.target,action:\'edit\',...Object.fromEntries(new FormData(f))});editing=false;editor.hidden=true;await refresh()}catch(e){msg.textContent=e.message}};editor.append(f)}\nfunction renderMonitoring(){body.replaceChildren();let d=data.devices.find(x=>x.target===selected);for(let id of [\'cards\',\'flow20\',\'chart20\',\'updated\'])el(id).hidden=!primary();if(!d){body.append(node(\'p\',\'Belum ada UPS\'));return}let s=node(\'section\');s.append(node(\'h3\',d.name+\' · \'+d.location),state(d),node(\'p\',d.model+\' | \'+(d.t?date(d.t):\'Belum ada pembacaan\')));if(!primary()){grid(s,metrics.filter(x=>x[0] in d.data).map(([k,n,u])=>[n,value(d,k,u),\'#22d3ee\']));s.append(node(\'small\',\'Grafik historis sensor tersedia untuk UPS utama; riwayat status tersedia untuk semua UPS.\'))}else{let extra=metrics.filter(x=>!fields.some(f=>f[0]===x[0])&&x[0] in d.data);if(extra.length)grid(s,extra.map(([k,n,u])=>[n,value(d,k,u),\'#22d3ee\']))}body.append(s);if(primary()&&!ready)history()}\nasync function loadEvents(){if(!selected)return;try{let q=new URLSearchParams({target:selected,from:historyFrom.value,to:historyTo.value});let r=await get(\'/api/rc2/events?\'+q);if(r.error)throw Error(r.error);body.replaceChildren();grid(body,[[\'Peralihan ke baterai\',r.count,\'#fbbf24\'],[\'Durasi teramati\',dur(r.seconds),\'#22d3ee\']]);let rows=r.rows.filter(x=>!historyState.value||x.state===historyState.value);table(body,[\'Waktu WIB\',\'Status\',\'Durasi teramati\'],rows.map(x=>[date(x.t),state(x),dur(x.seconds)]));if(!rows.length)body.append(node(\'p\',\'Tidak ada riwayat pada filter ini.\'));body.append(btn(\'Export hasil CSV\',()=>{let csv=\'Waktu WIB,Status,Durasi detik\\n\'+rows.map(x=>\'"\'+date(x.t)+\'",\'+x.state+\',\'+x.seconds).join(\'\\n\'),url=URL.createObjectURL(new Blob([csv],{type:\'text/csv\'})),a=node(\'a\');a.href=url;a.download=\'riwayat-ups.csv\';a.click();setTimeout(()=>URL.revokeObjectURL(url),1000)}))}catch(e){body.textContent=e.message}}\nasync function notifications(){try{let [r,status]=await Promise.all([get(\'/api/rc2/notifications\'),get(\'/api/notify\')]);el(\'notify20status\').textContent=[status.result,status.bot].filter(Boolean).join(\' | \');body.replaceChildren();table(body,[\'Waktu\',\'Pesan\',\'Hasil\'],r.map(x=>[date(x.t),x.message,x.result]));if(!r.length)body.append(node(\'p\',\'Riwayat mulai dicatat setelah upgrade RC2.\'))}catch(e){body.textContent=e.message}}\nfunction settingsTabs(){const f=el(\'settings\'),tabs=node(\'div\',undefined,\'rc2tabs\'),groups={Umum:[\'name\',\'location\'],Keamanan:[\'username\',\'password\'],Telegram:[\'telegram\',\'bot\',\'chat\',\'testtg\',\'botresult\',\'notifyresult\'],Alarm:[\'low\',\'off\',\'on\',\'lowbat\',\'lost\',\'restored\',\'boot\',\'reminder\',\'daily\',\'interval\'],Tampilan:[],Lainnya:[\'whatsapp\',\'webhook\',\'token\',\'testwa\']};f.before(tabs);let panels={};for(let [name,keys] of Object.entries(groups)){let panel=node(\'div\',undefined,\'rc2panel\');panels[name]=panel;f.prepend(panel);for(let k of keys){let x=f.elements.namedItem(k)||el(k);if(!x)continue;let item=x.closest(\'label\')||x;panel.append(item)}if(name===\'Tampilan\')panel.append(btn(\'Ubah tema terang / gelap\',()=>el(\'theme\').click()));tabs.append(btn(name,()=>show(name)))}function show(name){for(let [k,v] of Object.entries(panels))v.hidden=k!==name;for(let b of tabs.children)b.classList.toggle(\'active\',b.textContent===name)}for(let x of [...f.children]){if(Object.values(panels).includes(x)||x.id===\'settingmsg\'||x.tagName===\'BUTTON\'&&x.type===\'submit\')continue;if(x.matches(\'div.grid,p,h4\'))x.hidden=true}show(\'Umum\')}\nfunction setupWizard33(){\n if(document.querySelector(\'.wizard44\'))return;\n editing=true;let overlay=node(\'div\',undefined,\'wizard44\'),panel=node(\'section\'),f=node(\'form\',undefined,\'rc2form\');overlay.setAttribute(\'role\',\'dialog\');overlay.setAttribute(\'aria-modal\',\'true\');overlay.setAttribute(\'aria-label\',\'Tambah UPS\');panel.append(node(\'h2\',\'Tambah perangkat UPS\'),node(\'p\',\'1. Identitas & koneksi → 2. Uji komunikasi → 3. Simpan\'));overlay.append(panel);panel.append(f);root.append(overlay);\n function field(key,label,kind=\'text\'){let l=node(\'label\',label),i=node(kind===\'select\'?\'select\':\'input\');i.name=key;if(kind!==\'select\')i.type=kind;l.append(i);f.append(l);return i}\n function choices(i,items){i.replaceChildren(...items.map(x=>{let o=new Option(x[1],x[0]);o.disabled=!!x[2];return o}))}\n let name=field(\'name\',\'Nama UPS\');name.required=true;let loc=field(\'location\',\'Lokasi\'),brand=field(\'model\',\'Merek / model\');for(let i of [name,loc,brand])i.maxLength=80;brand.placeholder=\'Contoh: APC BX650\';let hints=node(\'datalist\');hints.id=\'brands44\';for(let b of [\'PROLINK\',\'APC\',\'EATON\',\'CyberPower\',\'ICA\',\'Vertiv\',\'Riello\',\'Delta\',\'Santak\',\'Generic\'])hints.append(new Option(b,b));brand.setAttribute(\'list\',\'brands44\');panel.append(hints);\n let mode=field(\'mode\',\'Metode koneksi\',\'select\');choices(mode,__LOCAL_SETUP__?[[\'usb\',\'USB langsung\'],[\'serial\',\'Serial / RS232\'],[\'snmp\',\'LAN / SNMP\'],[\'nut\',\'Remote NUT\']]:[[\'nut\',\'Remote NUT\']]);let device=field(\'device\',\'Perangkat fisik\',\'select\'),driver=field(\'driver\',\'Driver\',\'select\'),host=field(\'host\',\'IP Address LAN\'),version=field(\'version\',\'Versi SNMP\',\'select\'),community=field(\'community\',\'Community read-only\',\'password\'),remote=field(\'remote\',\'Nama UPS remote (opsional)\');choices(version,[[\'v2c\',\'SNMP v2c\'],[\'v1\',\'SNMP v1\']]);host.placeholder=\'192.168.1.20\';community.autocomplete=\'new-password\';\n let note=node(\'p\',undefined,\'wide44\'),result=node(\'pre\',\'Belum diuji\',\'wide44\'),actions=node(\'div\',undefined,\'rc2bar wide44\'),scan=btn(\'Pindai ulang\',scan44),test=btn(\'Uji koneksi\',()=>submit44(\'test\')),save=btn(\'Simpan UPS\',()=>submit44(\'add\')),cancel=btn(\'Batal\',close44);actions.append(scan,test,save,cancel);f.append(note,result,actions);let inventory=null,working=false,passed=null;save.disabled=true;\n function close44(){if(working)return;community.value=\'\';overlay.remove();editing=false;renderDevices()}\n function invalidate(){passed=null;save.disabled=true;result.textContent=\'Belum diuji / konfigurasi berubah\'}\n function fill(){let rows=mode.value===\'usb\'?(inventory?.usb||[]).map(x=>[x.id,x.label+\' · \'+x.vid+\':\'+x.pid+(x.used?\' — sudah digunakan\':\'\'),x.used]):(inventory?.serial||[]).map(x=>[x,x]);choices(device,[[\'\',\'Pilih perangkat\'],...rows]);invalidate()}\n function update(){let m=mode.value;for(let i of [device,driver,host,version,community,remote])i.parentElement.hidden=true;scan.hidden=!(m===\'usb\'||m===\'serial\');if(m===\'usb\'||m===\'serial\'){device.parentElement.hidden=false;driver.parentElement.hidden=false;choices(driver,m===\'usb\'?[[\'auto\',\'Otomatis\'],[\'usbhid-ups\',\'USB HID\'],[\'nutdrv_qx\',\'Qx / Megatec\'],[\'blazer_usb\',\'Blazer USB\']]:[[\'nutdrv_qx\',\'Qx serial\'],[\'blazer_ser\',\'Blazer serial\'],[\'apcsmart\',\'APC Smart serial\'],[\'bcmxcp\',\'BCM/XCP\'],[\'riello_ser\',\'Riello serial\']]);fill()}else{host.parentElement.hidden=false;if(m===\'snmp\'){version.parentElement.hidden=false;community.parentElement.hidden=false}else remote.parentElement.hidden=false}note.textContent=m===\'usb\'?\'Penyimpanan USB disaring. Identitas yang sama atau tidak dapat dibedakan dari UPS aktif akan ditolak.\':m===\'serial\'?\'Pilih port yang belum digunakan dan driver sesuai protokol.\':m===\'snmp\'?\'Gunakan community read-only; SNMP v1/v2c.\':\'Masukkan server NUT aktif pada jaringan privat.\';invalidate()}\n device.onchange=()=>{if(mode.value===\'usb\'){let x=inventory?.usb?.find(a=>a.id===device.value);driver.value=x?.recommended||\'auto\'}invalidate()};mode.onchange=update;f.addEventListener(\'input\',invalidate);f.onsubmit=e=>e.preventDefault();\n function busy(v){working=v;for(let i of f.querySelectorAll(\'input,select,button\'))i.disabled=v;save.disabled=v||!passed}\n async function scan44(){if(working)return;invalidate();busy(true);result.textContent=\'Memindai perangkat…\';try{let r=await post(\'/api/rc3/setup\',{action:\'scan\'});if(!r.ok)throw Error(r.error);inventory=r;fill();result.textContent=\'Pemindaian selesai. Pilih perangkat.\'}catch(e){result.textContent=e.message}finally{busy(false)}}\n function payload(){return Object.fromEntries(new FormData(f))}\n async function submit44(action){if(working||!f.reportValidity())return;let d=payload();if((d.mode===\'usb\'||d.mode===\'serial\')&&!d.device){result.textContent=\'Pilih perangkat dahulu.\';return}if(action===\'add\'&&passed!==JSON.stringify(d)){invalidate();return}if(d.mode!==\'nut\'&&!confirm(action===\'test\'?\'Uji driver sementara dan reload NUT? Konfigurasi lama akan dipulihkan setelah tes.\':\'Simpan driver baru dan uji ulang komunikasi?\'))return;passed=null;busy(true);result.textContent=action===\'test\'?\'Menguji komunikasi…\':\'Menyimpan dan menguji ulang…\';try{let r=await post(\'/api/rc3/setup\',{action,...d});if(!r.ok)throw Error(r.error+(r.choices?\' : \'+r.choices.join(\', \'):\'\'));if(action===\'test\'){passed=JSON.stringify(d);result.textContent=[\'✓ Komunikasi berhasil\',\'Driver: \'+r.driver,...Object.entries(r.sensors||{}).map(([k,v])=>k+\' : \'+v),\'Konfigurasi belum disimpan. Klik Simpan UPS untuk mendaftarkan perangkat.\'].join(String.fromCharCode(10))}else{busy(false);close44();msg.textContent=\'UPS berhasil ditambahkan: \'+r.target;await refresh()}}catch(e){result.textContent=e.message}finally{busy(false)}}\n update();if(__LOCAL_SETUP__)scan44();name.focus();\n}\nif(p===\'devices\'){let bar=node(\'div\',undefined,\'rc2bar\');search=node(\'input\');search.placeholder=\'Cari UPS, model, lokasi\';search.oninput=renderDevices;bar.append(search,btn(\'+ Tambah UPS\',setupWizard33));root.append(bar,msg);editor=node(\'section\');editor.hidden=true;root.append(editor);body=section(\'Daftar perangkat\');el(\'hosts20\').hidden=true;el(\'savehosts20\').onclick=async()=>{try{await post(\'/api/universal/hosts\',{hosts:el(\'hostlist20\').value.split(/\\s+/).filter(Boolean)});el(\'hostmsg20\').textContent=\'Host disimpan; deteksi pada siklus berikutnya.\'}catch(e){el(\'hostmsg20\').textContent=e.message}}}\nif(p===\'monitoring\'){selected=new URLSearchParams(location.search).get(\'target\')||selected;let bar=node(\'div\',undefined,\'rc2bar\');sel=picker(bar,()=>{ready=false;renderMonitoring();ready=true});root.append(bar);body=node(\'div\');root.append(body)}\nif(p===\'history\'){let bar=node(\'div\',undefined,\'rc2bar\');sel=picker(bar,loadEvents);historyFrom=node(\'input\');historyFrom.type=\'date\';historyFrom.setAttribute(\'aria-label\',\'Tanggal mulai\');historyTo=node(\'input\');historyTo.type=\'date\';historyTo.setAttribute(\'aria-label\',\'Tanggal akhir\');historyState=node(\'select\');for(let [k,v] of [[\'\',\'Semua status\'],[\'OL\',\'PLN normal\'],[\'OB\',\'Mode baterai\'],[\'UNKNOWN\',\'Tidak tersedia\']])historyState.add(new Option(v,k));bar.append(historyFrom,historyTo,historyState,btn(\'Terapkan\',loadEvents));root.append(bar);body=section(\'Riwayat perangkat\');}\nif(p===\'notifications\'){body=section(\'Riwayat pengiriman\');notifications();setInterval(notifications,15000)}if(p===\'settings\')settingsTabs();if(p===\'reports\')root.append(node(\'p\',\'Statistik UPS utama berdasarkan periode kalender WIB. Celah komunikasi tidak dianggap sebagai PLN padam.\'));if(p===\'system\')root.append(node(\'p\',\'Monitoring lokal read-only · NUT · SQLite · Armbian\'));\nlet busy=false;async function refresh(){if(busy)return;busy=true;try{data=await get(\'/api/universal\');let identity=data.devices.find(d=>d.target===data.primary);if(!identity){window.primaryIdentity6=true;el(\'upsname\').textContent=\'Belum ada UPS utama · Tambahkan perangkat melalui menu Perangkat UPS\'}if(identity){window.primaryIdentity6=true;el(\'upsname\').textContent=[identity.name,identity.model!==identity.name?identity.model:\'\',identity.location].filter(Boolean).join(\' · \')}if(p===\'dashboard\'){renderDashboard();for(let id of [\'cards\',\'flow20\',\'chart20\',\'updated\'])el(id).hidden=!data.primary;}if(p===\'devices\'){if(!ready)el(\'hostlist20\').value=data.hosts.filter(x=>x!==\'localhost\').join(\'\\n\');renderDevices()}if(p===\'monitoring\'||p===\'history\'){options(sel);if(p===\'monitoring\')renderMonitoring();else if(!ready)loadEvents()}ready=true}catch(e){msg.textContent=\'Gagal membaca UPS: \'+e.message;if(p===\'dashboard\')root.textContent=msg.textContent}finally{busy=false}}\nif([\'dashboard\',\'devices\',\'monitoring\',\'history\'].includes(p)){refresh();setInterval(refresh,p===\'devices\'?15000:5000)}else{refresh();}if([\'dashboard\',\'monitoring\',\'reports\'].includes(p))history();\n})();\n;(()=>{\n const S=\'http://www.w3.org/2000/svg\';\n const paths={ups:\'M7 2h10a2 2 0 0 1 2 2v16a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2z M9 5h6 M13 7l-4 6h4l-2 5 5-7h-4z M9 20h6\',dashboard:\'M3 3h7v7H3z M14 3h7v7h-7z M3 14h7v7H3z M14 14h7v7h-7z\',server:\'M3 4h18v7H3z M3 14h18v7H3z M6 7h2 M6 17h2 M16 7h2 M16 17h2\',pln:\'M12 2 4 22h16L12 2 M7 15h10 M9 9h6 M3 9h18 M5 13h14 M7 15l13 7 M17 15 4 22\',battery:\'M3 6h17v12H3z M20 10h2v4h-2 M13 8l-4 5h4l-2 4\',alert:\'M12 3 2 21h20z M12 9v5 M12 17v1\',zap:\'M13 2 4 14h7l-1 8 10-13h-7z\',output:\'M4 3h16v18H4z M8 8v3 M16 8v3 M9 16q3-4 6 0\',charge:\'M2 6h18v12H2z M20 10h2v4h-2 M6 9v6 M10 9v6 M14 9v6 M17 9v6\',gauge:\'M3 18a9 9 0 0 1 18 0 M12 17l5-6 M6 12l1 1 M12 8v2 M18 12l-1 1\',wave:\'M2 12c4 0 3-9 7-9s3 18 7 18 3-9 6-9\',layers:\'M12 2 2 7l10 5 10-5z M2 12l10 5 10-5 M2 17l10 5 10-5\',flow:\'M12 3l4 4-4 4-4-4z M12 11v4 M5 15h14 M5 15v3 M19 15v3 M2 18h6v4H2z M16 18h6v4h-6z\',clock:\'M12 2a10 10 0 1 0 0 20 10 10 0 0 0 0-20 M12 5v7l4 3\'};\n function icon(k,cls){let v=document.createElementNS(S,\'svg\');v.setAttribute(\'viewBox\',\'0 0 24 24\');v.setAttribute(\'aria-hidden\',\'true\');v.setAttribute(\'fill\',\'none\');v.setAttribute(\'stroke\',\'currentColor\');v.setAttribute(\'stroke-width\',\'1.7\');v.setAttribute(\'stroke-linecap\',\'round\');v.setAttribute(\'stroke-linejoin\',\'round\');if(cls)v.setAttribute(\'class\',cls);let p=document.createElementNS(S,\'path\');p.setAttribute(\'d\',paths[k]||paths.dashboard);v.append(p);return v}\n function e(t,c,txt){let n=document.createElement(t);if(c)n.className=c;if(txt!==undefined)n.textContent=txt;return n}\n const nav=document.querySelector(\'.nav20\'),collapse=nav.querySelector(\'button:not(#full16)\');if(!collapse)return;\n let brand=e(\'div\',\'brand5\'),bt=e(\'div\',\'brandtext5\');bt.append(e(\'strong\',null,\'ANDHARA UPS\'),e(\'small\',null,\'Power Monitoring\'));collapse.classList.add(\'collapse5\');collapse.setAttribute(\'aria-label\',\'Perkecil atau perluas sidebar\');brand.append(icon(\'ups\',\'logo5\'),bt,collapse);nav.prepend(brand);\n function collapseLabel(){let c=document.body.classList.contains(\'rc2collapsed\');collapse.textContent=c?\'»\':\'«\';collapse.setAttribute(\'aria-expanded\',String(!c))}collapse.addEventListener(\'click\',collapseLabel);collapseLabel();\n let wave=e(\'div\',\'sidewave5\');wave.setAttribute(\'aria-hidden\',\'true\');wave.innerHTML=\'<svg viewBox="0 0 300 100" preserveAspectRatio="none"><defs><linearGradient id="sideglow5" x1="0" x2="1"><stop stop-color="#00bfff" stop-opacity="0"/><stop offset=".65" stop-color="#00caff"/><stop offset="1" stop-color="#007fb8" stop-opacity=".5"/></linearGradient></defs><path d="M-10 75 C70 12 91 94 177 43S251 12 310 0 L310 40 C234 48 186 76 126 85S30 92 -10 100Z" fill="#0878b3" opacity=".16"/><path d="M-10 75 C70 12 91 94 177 43S251 12 310 0 M-10 100 C80 55 137 94 207 49S270 35 310 27" fill="none" stroke="url(#sideglow5)" stroke-width="1.2"/></svg>\';nav.append(wave);\n let foot=e(\'div\',\'foot5\'),clockBox=e(\'div\',\'timebox5\'),time=e(\'div\'),dt=e(\'div\',\'date5\');time.append(document.getElementById(\'clock16\'),dt);clockBox.append(icon(\'clock\'),time);foot.append(clockBox,document.getElementById(\'full16\'));nav.append(foot);\n function day(){dt.textContent=new Date().toLocaleDateString(\'id-ID\',{timeZone:\'Asia/Jakarta\',weekday:\'long\',day:\'numeric\',month:\'short\',year:\'numeric\'})}day();setInterval(day,60000);\n let title=document.getElementById(\'title20\'),page=location.pathname.slice(1)||\'dashboard\';let active=nav.querySelector(\'a.active20 svg\');if(active){let svg=active.cloneNode(true);svg.setAttribute(\'aria-hidden\',\'true\');svg.setAttribute(\'fill\',\'none\');svg.setAttribute(\'stroke\',\'currentColor\');svg.setAttribute(\'stroke-width\',\'1.8\');svg.setAttribute(\'stroke-linejoin\',\'round\');title.prepend(svg)}else title.prepend(icon(\'dashboard\'));\n document.querySelector(\'#flow20 header b\').prepend(icon(\'flow\'));\n const metricKeys=[\'zap\',\'output\',\'battery\',\'charge\',\'gauge\',\'wave\'],metricColors=[\'#00c8f5\',\'#20e1ab\',\'#ffc83d\',\'#00d9f5\',\'#b5a1ff\',\'#38bdf8\'];\nfunction drawTrend6(v,i){\n v.replaceChildren();const r=window.upsHistory6,k=fields[i][0];\n const rows=Array.isArray(r?.samples)?r.samples.filter(x=>Number.isFinite(x.t)).slice().sort((a,b)=>a.t-b.t):[];\n const valid=rows.filter(x=>Number.isFinite(x.data?.[k]));\n function empty(msg){let t=document.createElementNS(S,\'text\');t.setAttribute(\'x\',\'80\');t.setAttribute(\'y\',\'19\');t.setAttribute(\'text-anchor\',\'middle\');t.setAttribute(\'font-size\',\'10\');t.setAttribute(\'fill\',\'currentColor\');t.textContent=msg;v.append(t);v.setAttribute(\'aria-label\',msg)}\n if(valid.length<2||!Number.isFinite(r?.hours)||!Number.isFinite(r?.now)){empty(\'Data belum cukup\');return}\n const span=r.hours*3600,start=r.now-span;if(span<=0){empty(\'Data belum cukup\');return}\n const vals=valid.map(x=>x.data[k]),lo=Math.min(...vals),hi=Math.max(...vals),range=hi-lo||1;let d=\'\',prev=null,segments=0;\n const gap=Math.max(130,span/1000*2);\n for(const row of rows){let value=row.data?.[k];if(!Number.isFinite(value)||row.t<start||row.t>r.now){prev=null;continue}let x=3+154*(row.t-start)/span,y=hi===lo?16:28-24*(value-lo)/range;let connected=prev!==null&&row.t-prev<=gap;if(connected)segments++;d+=(connected?\'L\':\'M\')+x.toFixed(2)+\' \'+y.toFixed(2)+\' \';prev=row.t;}\n if(!segments){empty(\'Data terputus\');return}\n let line=document.createElementNS(S,\'path\');line.setAttribute(\'d\',d);line.setAttribute(\'fill\',\'none\');line.setAttribute(\'stroke\',\'currentColor\');line.setAttribute(\'stroke-width\',\'1.6\');line.setAttribute(\'stroke-linejoin\',\'round\');v.append(line);\n let label=\'Riwayat aktual \'+Math.round(r.hours*60)+\' menit · min \'+lo+\' / maks \'+hi+\' \'+fields[i][2];let tt=document.createElementNS(S,\'title\');tt.textContent=label;v.prepend(tt);v.setAttribute(\'aria-label\',label);\n}\nwindow.addEventListener(\'ups-history6\',()=>document.querySelectorAll(\'#cards .card\').forEach((c,i)=>{let v=c.querySelector(\'.wave5\');if(v)drawTrend6(v,i)}));\n function metrics(){document.querySelectorAll(\'#cards .card\').forEach((c,i)=>{if(c.querySelector(\'.metricicon5\'))return;let label=c.querySelector(\':scope > small\');if(!label)return;c.style.setProperty(\'--metric5\',metricColors[i%6]);label.prepend(icon(metricKeys[i%6],\'metricicon5\'));/* RC6: history only, no synthetic waveform. */if(!c.querySelector(\'.arc\')&&[0,1,2,5].includes(i)){let v=document.createElementNS(S,\'svg\');v.setAttribute(\'viewBox\',\'0 0 160 32\');v.setAttribute(\'class\',\'wave5\');v.setAttribute(\'aria-hidden\',\'true\');v.setAttribute(\'role\',\'img\');v.removeAttribute(\'aria-hidden\');v.setAttribute(\'aria-label\',\'Riwayat sensor\');c.append(v);drawTrend6(v,i);}})}\n const cards=document.getElementById(\'cards\');new MutationObserver(metrics).observe(cards,{childList:true});metrics();\n function dashboard(){if(page!==\'dashboard\')return;let g=document.querySelector(\'#rc2root > .rc2grid\');if(g&&!g.classList.contains(\'dashkpi5\')){g.classList.add(\'dashkpi5\');let ks=[\'server\',\'pln\',\'battery\',\'alert\'],cs=[\'#38bdf8\',\'#34d399\',\'#fbbf24\',\'#fb7185\'];Array.from(g.children).forEach((c,i)=>{c.style.setProperty(\'--tint5\',cs[i]);let wrap=e(\'div\');while(c.firstChild)wrap.append(c.firstChild);c.append(icon(ks[i],\'kpiicon5\'),wrap)})}let sec=document.querySelector(\'#rc2root > section\');if(sec&&!sec.classList.contains(\'dashdev5\')){sec.classList.add(\'dashdev5\');sec.querySelector(\'h3\')?.prepend(icon(\'layers\'));for(let td of sec.querySelectorAll(\'tbody tr td:first-child\')){let old=td.firstElementChild;if(!old)continue;let name=e(\'div\',\'device5\'),txt=e(\'div\'),strong=e(\'strong\',null,old.firstChild?.textContent||\'\');txt.append(strong);let small=old.querySelector(\'small\');if(small)txt.append(small);name.append(icon(\'server\'),txt);td.replaceChildren(name)}let hint=sec.querySelector(\':scope > small\');if(hint)hint.classList.add(\'tablehint5\')}}\n if(page===\'dashboard\'){new MutationObserver(dashboard).observe(document.getElementById(\'rc2root\'),{childList:true});dashboard()}\n})();\n\n</script></html>'

# Universal NUT read-only collector. Existing primary collector remains unchanged.
universal_lock=threading.Lock()
universal_cache={"devices":[],"errors":[],"updated":None}
HOSTS_FILE=D/'db/universal-hosts.json'
with db() as c:
    c.execute('CREATE TABLE IF NOT EXISTS universal_events(target TEXT,t INTEGER,state TEXT,PRIMARY KEY(target,t))')
def get_hosts():
    try: return json.loads(HOSTS_FILE.read_text())
    except FileNotFoundError: return ['localhost']
def save_hosts(hosts):
    import ipaddress
    if not isinstance(hosts,list) or len(hosts)>8: raise ValueError('Maksimal 8 host NUT')
    out=['localhost']
    for host in hosts:
        if not isinstance(host,str): raise ValueError('Host tidak valid')
        host=host.strip()
        if host=='localhost': continue
        try: addr=ipaddress.ip_address(host)
        except ValueError: raise ValueError('Gunakan IPv4 LAN/VPN')
        if addr.version!=4 or not addr.is_private or addr.is_loopback or addr.is_link_local or addr.is_unspecified or addr.is_multicast: raise ValueError('Gunakan IPv4 LAN/VPN yang valid')
        if host not in out: out.append(host)
    with universal_lock:
        tmp=HOSTS_FILE.with_suffix('.tmp'); tmp.write_text(json.dumps(out)); os.chmod(tmp,0o600); os.replace(tmp,HOSTS_FILE)
def universal_snapshot():
    with universal_lock: result={**universal_cache,'hosts':get_hosts()}
    c=config(); v=snapshot(); raw=v.get('telemetry',{})
    status=v.get('status','UNKNOWN').split()
    state='OB' if 'OB' in status else 'OL' if 'OL' in status else 'UNKNOWN'
    primary={'target':primary_target(),'state':state,'data':raw if v.get('ok') else {},'t':v.get('t',0)}
    devices=([primary] if primary_target() else [])+[d for d in result['devices'] if d['target']!=primary_target() and d['target'].rsplit('@',1)[-1] in result['hosts']]
    if not result.get('updated') or time.time()-result['updated']>180:
        devices=[d if d['target']==primary_target() else {**d,'state':'UNKNOWN','data':{}} for d in devices]
    with db() as conn:
        meta={r['target']:dict(r) for r in conn.execute('SELECT * FROM device_meta22')}
    out=[]; hidden=[]
    for item in devices:
        d=dict(item); m=meta.get(d['target'],{}); primary=d['target']==primary_target()
        d['name']=m.get('name') or (c['name'] if primary else d['target'].split('@')[0]); d['location']=m.get('location') or (c['location'] if primary else 'Belum diatur')
        d['model']=m.get('model') or ' '.join(filter(None,[d['data'].get('device.mfr') or d['data'].get('ups.mfr'),d['data'].get('device.model') or d['data'].get('ups.model')])) or (c['name'] if primary else 'Model tidak dilaporkan')
        (hidden if m.get('hidden') and not primary else out).append(d)
    return {**result,'devices':out,'hidden':hidden,'primary':primary_target(),'local_setup':LOCAL_SETUP}
with db() as c:
    c.execute('CREATE TABLE IF NOT EXISTS device_meta22(target TEXT PRIMARY KEY,name TEXT,location TEXT,model TEXT,hidden INTEGER DEFAULT 0)')
def edit_device22(d):
    target=d.get('target',''); current=universal_snapshot()
    if target not in [x['target'] for x in current['devices']+current['hidden']]: raise ValueError('UPS tidak ditemukan')
    action=d.get('action','edit')
    if action=='hide' and target==primary_target(): raise ValueError('UPS utama tidak dapat dihapus')
    if action not in ('edit','hide','restore'): raise ValueError('Aksi tidak valid')
    with db() as conn:
        if action=='edit':
            vals=[str(d.get(k,'')).strip() for k in ('name','location','model')]
            if not vals[0] or any(len(x)>80 or any(ord(ch)<32 for ch in x) for x in vals): raise ValueError('Identitas tidak valid')
            conn.execute('INSERT INTO device_meta22 VALUES(?,?,?,?,0) ON CONFLICT(target) DO UPDATE SET name=excluded.name,location=excluded.location,model=excluded.model',(target,*vals))
        else:
            conn.execute('INSERT INTO device_meta22 VALUES(?,NULL,NULL,NULL,?) ON CONFLICT(target) DO UPDATE SET hidden=excluded.hidden',(target,int(action=='hide')))
def events22(q):
    target=q.get('target',[primary_target()])[0]; now=int(time.time())
    def day(k,default):
        value=q.get(k,[''])[0]
        return int(datetime.strptime(value,'%Y-%m-%d').replace(tzinfo=TZ).timestamp()) if value else default
    start=day('from',now-86400); end=min(now,day('to',now)+86400)
    if start>=end or end-start>91*86400: raise ValueError('Rentang maksimal 90 hari')
    with db() as conn:
        if target==primary_target():
            rows=list(conn.execute('SELECT t,state FROM events WHERE t<=? AND (t>=? OR t=(SELECT MAX(t) FROM events WHERE t<?)) ORDER BY t',(end,start,start)))
        else:
            rows=list(conn.execute('SELECT t,state FROM universal_events WHERE target=? AND t<=? AND (t>=? OR t=(SELECT MAX(t) FROM universal_events WHERE target=? AND t<?)) ORDER BY t',(target,end,start,target,start)))
    out=[]
    for i,r in enumerate(rows):
        seconds=max(0,(rows[i+1]['t'] if i+1<len(rows) else end)-max(start,r['t']))
        out.append({'t':r['t'],'state':r['state'],'seconds':seconds})
    return {'rows':out[::-1],'count':sum(r['state']=='OB' and r['t']>=start for r in out),'seconds':sum(r['seconds'] for r in out if r['state']=='OB')}
def nut_read(*args):
    return subprocess.check_output(['/usr/bin/upsc',*args],stderr=subprocess.DEVNULL,text=True,timeout=3)
def universal_collect():
    global universal_cache
    with db() as c:
        previous={r[0]:'UNKNOWN' for r in c.execute('SELECT DISTINCT target FROM universal_events')}
        for target in previous:
            c.execute('INSERT OR REPLACE INTO universal_events VALUES (?,?,?)',(target,int(time.time()),'UNKNOWN'))
    while True:
        devices=[]; errors=[]; t=int(time.time())
        try:
            hosts=get_hosts()
            with db() as c:
                c.execute('CREATE TABLE IF NOT EXISTS universal_events(target TEXT,t INTEGER,state TEXT,PRIMARY KEY(target,t))')
                c.execute('DELETE FROM universal_events WHERE t<?',(t-90*86400,))
            for host in hosts:
                try: names=nut_read('-l',host).splitlines()
                except Exception: errors.append(host+': NUT tidak dapat diakses'); continue
                for name in names[:16-len(devices)]:
                    if not re.fullmatch(r'[A-Za-z0-9_.-]{1,64}',name): continue
                    target=name+'@'+host
                    if target==primary_target():
                        v=snapshot(); raw=v.get('telemetry',{}) if v.get('ok') else {}
                        status=v.get('status','UNKNOWN').split(); state='OB' if 'OB' in status else 'OL' if 'OL' in status else 'UNKNOWN'
                    else:
                        try:
                            raw=dict(x.split(': ',1) for x in nut_read(target).splitlines() if ': ' in x)
                            status=raw.get('ups.status','UNKNOWN').split(); state='OB' if 'OB' in status else 'OL' if 'OL' in status else 'UNKNOWN'
                        except Exception: raw={}; state='UNKNOWN'
                    # Never return driver credentials or serials; only telemetry and model.
                    keys=('input.voltage','output.voltage','battery.voltage','battery.charge','ups.load','input.frequency','output.frequency','ups.realpower','ups.power','ups.temperature','battery.temperature','battery.runtime','battery.health','ups.status','device.mfr','device.model','ups.mfr','ups.model','driver.name')
                    devices.append({'target':target,'state':state,'data':{k:raw[k] for k in keys if k in raw},'t':int(time.time())})
                    if len(devices)>=16: break
                if len(devices)>=16: break
            seen={x['target']:x['state'] for x in devices}
            # Retain last-known targets when communications fail, without claiming PLN failure.
            for target in previous:
                if target not in seen and target.rsplit('@',1)[-1] in hosts and len(devices)<16:
                    seen[target]='UNKNOWN'; devices.append({'target':target,'state':'UNKNOWN','data':{},'t':int(time.time())})
            with db() as c:
                for target,state in seen.items():
                    if target==primary_target(): continue
                    if previous.get(target)!=state:
                        c.execute('INSERT OR REPLACE INTO universal_events VALUES (?,?,?)',(target,t,state))
            previous=seen
            with universal_lock: universal_cache={'devices':devices,'errors':errors,'updated':int(time.time())}
        except Exception as e: print('Universal collector:',type(e).__name__,flush=True)
        time.sleep(15)

def setup33(d):
    import socket,ipaddress
    action=d.get('action'); mode=d.get('mode')
    if action not in ('scan','add','test'): raise ValueError('Aksi tidak valid')
    if action in ('add','test'):
        vals=[str(d.get(k,'')).strip() for k in ('name','location','model')]
        if not vals[0] or any(len(v)>80 or any(ord(x)<32 for x in v) for v in vals): raise ValueError('Identitas UPS tidak valid')
        if mode=='nut':
            try: a=ipaddress.ip_address(d.get('host',''))
            except ValueError: raise ValueError('IPv4 tidak valid')
            if a.version!=4 or not a.is_private or a.is_loopback or a.is_multicast or a.is_unspecified or a.is_link_local: raise ValueError('Gunakan IPv4 LAN privat')
            host=str(a)
            try: names=[n for n in nut_read('-l',host).splitlines() if re.fullmatch(r'[A-Za-z0-9_.-]{1,64}',n)]
            except Exception: raise ValueError('Server NUT tidak merespons')
            if not names: raise ValueError('Tidak ada UPS pada host')
            selected=d.get('remote','')
            if not selected and len(names)>1: return {'ok':False,'error':'Pilih nama UPS pada server tersebut','choices':names}
            selected=selected or names[0]
            if selected not in names: raise ValueError('UPS tidak ditemukan pada host')
            target=selected+'@'+host
            try: r=nut_read(target)
            except Exception: raise ValueError('UPS remote tidak merespons')
            if not any(x.startswith('ups.status: ') and set(x.split(': ',1)[1].split()) & {'OL','OB'} for x in r.splitlines()): raise ValueError('Status UPS remote tidak valid')
            if action=='add': save_hosts(list(dict.fromkeys([x for x in get_hosts() if x!='localhost']+[host])))
            result={'ok':True,'target':target,'driver':'Remote NUT','sensors':{k:v for k,v in (x.split(': ',1) for x in r.splitlines() if ': ' in x) if k in ('ups.status','input.voltage','output.voltage','battery.charge','ups.load','battery.runtime','battery.voltage','ups.model','device.model')}}
        else: result=None
    else: result=None
    if result is None:
        if not LOCAL_SETUP: raise ValueError('Setup driver lokal tidak aktif pada versi NUT ini; gunakan Remote NUT.')
        try:
            with socket.socket(socket.AF_UNIX,socket.SOCK_STREAM) as sock:
                sock.settimeout(100); sock.connect('/run/andhara-ups-setup.sock'); sock.sendall((json.dumps(d)+'\n').encode()); sock.shutdown(socket.SHUT_WR)
                with sock.makefile('rb') as f: result=json.loads(f.readline(65536))
        except Exception: raise ValueError('Layanan setup UPS tidak merespons; jangan mengulang sampai status perangkat diperiksa')
    if action=='add' and result.get('ok'):
        with db() as c:
            c.execute('INSERT INTO device_meta22 VALUES(?,?,?,?,0) ON CONFLICT(target) DO UPDATE SET name=excluded.name,location=excluded.location,model=excluded.model,hidden=0',(result['target'],*vals))
        if not primary_target():
            cfg=config(); cfg['name']=vals[0]; cfg['location']=vals[1] or 'Belum diatur'; save_config(cfg)
            select_first_primary(result['target'])
    return result
class Handler(BaseHTTPRequestHandler):
    def log_message(self,*a): pass
    def send(self,data,ctype='application/json'):
        self.send_response(200); self.send_header('Content-Type',ctype); self.send_header('Cache-Control','no-store'); self.send_header('Content-Length',str(len(data))); self.end_headers(); self.wfile.write(data)
    def authorized(self):
        c=config(); valid=False
        try:
            prefix,encoded=self.headers.get('Authorization','').split(' ',1)
            if prefix.lower()=='basic' and len(encoded)<1024:
                user,password=base64.b64decode(encoded,validate=True).decode('utf-8').split(':',1)
                valid=hmac.compare_digest(user.encode(),c['username'].encode()) and password_matches(password,c['password'])
        except (ValueError,UnicodeError): pass
        if not valid:
            self.send_response(401); self.send_header('WWW-Authenticate','Basic realm="UPS Monitoring"'); self.end_headers(); return False
        return True
    def do_GET(self):
        if not self.authorized(): return
        u=urlparse(self.path); now=int(time.time())
        if u.path in ('/','/dashboard','/devices','/monitoring','/history','/reports','/notifications','/settings','/system'): self.send(PAGE.replace('__LOCAL_SETUP__','true' if LOCAL_SETUP else 'false').encode(),'text/html; charset=utf-8')
        elif u.path=='/api/universal':
            self.send(json.dumps(universal_snapshot()).encode())
        elif u.path=='/api/rc2/events':
            try: self.send(json.dumps(events22(parse_qs(u.query))).encode())
            except ValueError: self.send(b'{"error":"Rentang tanggal tidak valid"}')
        elif u.path=='/api/rc2/notifications':
            with db() as c:
                rows=[dict(r) for r in c.execute('SELECT t,message,result FROM notification_log22 ORDER BY id DESC LIMIT 200')]
            self.send(json.dumps(rows).encode())
        elif u.path=='/api/universal/history':
            target=parse_qs(u.query).get('target',[''])[0]
            with db() as c:
                rows=[dict(r) for r in c.execute('SELECT t,state FROM universal_events WHERE target=? ORDER BY t DESC LIMIT 100',(target,))]
            self.send(json.dumps(rows).encode())
        elif u.path=='/api/settings':
            c=config(); self.send(json.dumps({k:v for k,v in c.items() if k not in ('password','bot','token')}).encode())
        elif u.path=='/api/notify': self.send(json.dumps({**notify_state,"bot":bot_state["result"]}).encode())
        elif u.path=='/api/live':
            d=snapshot()
            with db() as c:
                row=c.execute('SELECT t,state FROM events ORDER BY t DESC LIMIT 1').fetchone()
            d['since']=row['t'] if row and row['state']=='OB' else None
            self.send(json.dumps(d).encode())
        elif u.path=='/api/stats':
            import datetime,shutil
            from zoneinfo import ZoneInfo
            local=datetime.datetime.now(ZoneInfo('Asia/Jakarta')); day=local.replace(hour=0,minute=0,second=0,microsecond=0)
            periods=[]
            with db() as c:
                for label,start in [('Hari ini',day),('Minggu ini',day-datetime.timedelta(days=day.weekday())),('Bulan ini',day.replace(day=1))]:
                    t=int(start.timestamp()); rows=list(c.execute('SELECT * FROM events WHERE t>=? OR t=(SELECT MAX(t) FROM events WHERE t<?) ORDER BY t',(t,t))); seconds=0; count=0
                    for i,r in enumerate(rows):
                        if r['state']=='OB':
                            seconds+=max(0,(rows[i+1]['t'] if i+1<len(rows) else now)-max(t,r['t'])); count+=int(r['t']>=t)
                    periods.append(dict(label=label,count=count,seconds=seconds))
            ram=int(next(x.split()[1] for x in Path('/proc/meminfo').read_text().splitlines() if x.startswith('MemAvailable:')))//1024
            temp=None
            try: temp=round(int(Path('/sys/class/thermal/thermal_zone0/temp').read_text())/1000,1)
            except Exception: pass
            self.send(json.dumps(dict(periods=periods,ram=ram,disk=round(shutil.disk_usage(D).free/2**30,1),load=round(os.getloadavg()[0],2),temp=temp)).encode())
        elif u.path=='/api/history':
            try: hours=max(5/60,min(720,float(parse_qs(u.query).get('h',['24'])[0])))
            except ValueError: hours=24
            with db() as c:
                rows=c.execute('SELECT * FROM samples WHERE t>=? ORDER BY t',(now-hours*3600,)).fetchall()
                step=max(1,len(rows)//1000); samples=[{'t':r['t'],'data':json.loads(r['data'])} for r in rows[::step]]
                events=[dict(r) for r in c.execute('SELECT * FROM events WHERE t>=? OR t=(SELECT MAX(t) FROM events WHERE t<?) ORDER BY t',(now-86400,now-86400))]
            self.send(json.dumps(dict(samples=samples,events=events,now=now,hours=hours)).encode())
        elif u.path=='/export.csv':
            out=io.StringIO(); w=csv.writer(out); w.writerow(['epoch','status']+KEYS)
            with db() as c:
                for r in c.execute('SELECT * FROM samples ORDER BY t'):
                    d=json.loads(r['data']); w.writerow([r['t'],d.get('status')]+[d.get(k) for k in KEYS])
            self.send(out.getvalue().encode(),'text/csv; charset=utf-8')
        else: self.send_error(404)
    def do_POST(self):
        if not self.authorized(): return
        try:
            if self.headers.get('X-UPS-Action')!='1' or self.headers.get('Content-Type')!='application/json': raise ValueError('Permintaan tidak valid')
            n=int(self.headers.get('Content-Length','0'))
            if not 0<n<=8192: raise ValueError('Ukuran tidak valid')
            d=json.loads(self.rfile.read(n)); c=config()
            if self.path=='/api/rc3/setup':
                self.send(json.dumps(setup33(d)).encode()); return
            if self.path=='/api/rc2/device':
                edit_device22(d); self.send(b'{"ok":true}'); return
            if self.path=='/api/rc2/test':
                target=d.get('target','')
                if target not in [x['target'] for x in universal_snapshot()['devices']]: raise ValueError('UPS tidak ditemukan')
                try: result=nut_read(target)
                except Exception: raise ValueError('NUT tidak merespons')
                self.send(json.dumps({'ok':bool(result.strip())}).encode()); return
            if self.path=='/api/universal/hosts':
                save_hosts(d.get('hosts')); self.send(b'{"ok":true}'); return
            if self.path=='/api/test':
                channel=d.get('channel');
                if channel not in ('telegram','whatsapp'): raise ValueError('Kanal tidak valid')
                if not c[channel]: raise ValueError('Aktifkan dan simpan kanal dahulu')
                enqueue('Tes ANDHARA UPS MONITORING | '+c['location'],channel); self.send(b'{"ok":true}'); return
            if self.path!='/api/settings': raise ValueError('Rute tidak valid')
            old=(c['username'],c['password'])
            for k in ('name','location','username'):
                v=str(d[k]).strip()
                if not v or len(v)>80 or any(ord(x)<32 for x in v) or (k=='username' and (':' in v or not v.isascii())): raise ValueError('Nama atau username tidak valid')
                c[k]=v
            if d.get('password'):
                if not 8<=len(d['password'])<=128 or not d['password'].isascii(): raise ValueError('Password 8–128 karakter ASCII')
                c['password']=password_hash(d['password'])
            c['low']=int(d['low'])
            if not 5<=c['low']<=90: raise ValueError('Ambang 5–90%')
            for k in ('bot','token'):
                if d.get(k): c[k]=str(d[k]).strip()
            for k in ('chat','webhook'): c[k]=str(d.get(k,'')).strip()
            for k in ('telegram','whatsapp'): c[k]=d.get(k) is True
            if c['telegram'] and (not c['bot'] or not c['chat']): raise ValueError('Token dan Chat ID wajib')
            if c['whatsapp'] and (urlparse(c['webhook']).scheme!='https' or not urlparse(c['webhook']).hostname): raise ValueError('Webhook HTTPS wajib')
            for k in FLAGS: c[k]=d.get(k) is True
            c['interval']=int(d.get('interval',15))
            if not 5<=c['interval']<=1440: raise ValueError('Interval 5–1440 menit')
            save_config(c); self.send(json.dumps({'changed':old!=(c['username'],c['password'])}).encode())
        except (ValueError,KeyError,TypeError) as e:
            data=json.dumps({'error':str(e)}).encode(); self.send_response(400); self.send_header('Content-Type','application/json'); self.send_header('Content-Length',str(len(data))); self.end_headers(); self.wfile.write(data)
threading.Thread(target=collect,daemon=True).start()
threading.Thread(target=universal_collect,daemon=True).start()
threading.Thread(target=bot_worker,daemon=True).start()
ThreadingHTTPServer((os.environ.get('ANDHARA_BIND','0.0.0.0'),PORT),Handler).serve_forever()
ANDHARA_APP_RC6
cat > "$TMP/helper.py" <<'ANDHARA_HELPER_RC6'
import os,sys,json,re,subprocess,time,fcntl,shutil,stat,tempfile,ipaddress,uuid
from pathlib import Path
CONF=Path('/etc/nut/ups.conf')
BACK=Path('/var/lib/andhara-ups-setup')
USB={'usbhid-ups','nutdrv_qx','blazer_usb'}
SER={'nutdrv_qx','blazer_ser','apcsmart','genericups','bcmxcp','riello_ser'}
# No genericups: cable-specific shutdown signalling is not suitable for unattended setup.
SER.discard('genericups')
def run(*args,timeout=10):
    return subprocess.check_output(args,stderr=subprocess.DEVNULL,text=True,timeout=timeout).strip()
def ctl(*args,timeout=15):
    return run('/usr/bin/systemctl',*args,timeout=timeout)
def upsc(*args):
    return run('/usr/bin/upsc',*args,timeout=4)
def raw(name):
    return dict(x.split(': ',1) for x in upsc(name+'@localhost').splitlines() if ': ' in x)
def usb_inventory():
    out=[]
    for p in Path('/sys/bus/usb/devices').glob('*'):
        try:
            v=(p/'idVendor').read_text().strip().lower(); q=(p/'idProduct').read_text().strip().lower()
            if v=='1d6b': continue
            def read(k):
                try: return (p/k).read_text().strip()[:100]
                except OSError: return ''
            classes=[]
            for iface in p.parent.glob(p.name+':*'):
                try: classes.append((iface/'bInterfaceClass').read_text().strip().lower())
                except OSError: pass
            if read('bDeviceClass') in ('08','09') or any(c in ('08','09') for c in classes): continue
            # Known mass-storage bridge on this installation; never probe it as an UPS.
            if (v,q)==('8888','7777'): continue
            hint='usbhid-ups' if v in {'051d','0463','0764','09ae','050d'} else 'nutdrv_qx' if (v,q) in {('0665','5161'),('0001','0000')} else ''
            out.append(dict(id=p.name,vid=v,pid=q,label=' '.join(filter(None,[read('manufacturer'),read('product')])) or v+':'+q,recommended=hint,used=False))
        except OSError: continue
    return out[:64]
def serial_inventory():
    return sorted(str(p) for p in Path('/dev').glob('ttyUSB*'))+sorted(str(p) for p in Path('/dev').glob('ttyACM*'))+sorted(str(p) for p in Path('/dev').glob('ttyS*'))+sorted(str(p) for p in Path('/dev/serial/by-id').glob('*'))
def valid_ip(v):
    a=ipaddress.ip_address(v)
    if a.version!=4 or not a.is_private or a.is_loopback or a.is_multicast or a.is_link_local or a.is_unspecified: raise ValueError('Gunakan IPv4 LAN privat yang valid')
    return str(a)
def install(d):
    mode=d.get('mode'); driver=d.get('driver'); name='andhara_'+uuid.uuid4().hex[:12]
    old=CONF.read_text(); existing=re.findall(r'^\s*\[([^\]\r\n]+)\]\s*(?:#.*)?$',old,re.M)
    if len(existing)>=16: raise ValueError('Batas 16 UPS lokal')
    # Refuse preexisting unavailable drivers; do not risk disturbing them.
    readings={n:raw(n) for n in existing}
    if any(not (set(r.get('ups.status','').split()) & {'OL','OB'}) for r in readings.values()): raise ValueError('UPS lama belum sehat; penambahan dibatalkan')
    params={}
    if mode=='usb':
        matches=[x for x in usb_inventory() if x['id']==d.get('device')]
        if len(matches)!=1: raise ValueError('USB tidak ditemukan; pindai ulang')
        x=matches[0]; v,q=x['vid'],x['pid']
        if len([a for a in usb_inventory() if (a['vid'],a['pid'])==(v,q)])!=1: raise ValueError('USB dengan VID/PID sama belum didukung demi menghindari salah perangkat')
        for n,r in readings.items():
            port=r.get('driver.parameter.port','')
            if port and port!='auto': continue
            ov=r.get('ups.vendorid') or r.get('driver.parameter.vendorid'); oq=r.get('ups.productid') or r.get('driver.parameter.productid')
            if not ov or not oq: raise ValueError('Identitas USB UPS lama belum tersedia; tidak aman mencoba driver baru')
            if (ov.lower(),oq.lower())==(v,q): raise ValueError('USB ini sudah digunakan UPS lama')
        if driver=='auto':
            # Conservative hints only; communication must be verified before commit.
            driver='usbhid-ups' if v in {'051d','0463','0764','09ae','050d'} else 'nutdrv_qx' if (v,q) in {('0665','5161'),('0001','0000')} else ''
            if not driver: raise ValueError('Driver tidak bisa dipastikan otomatis; pilih driver sesuai model UPS')
        if driver not in USB: raise ValueError('Driver USB tidak diizinkan')
        params={'port':'auto','vendorid':v,'productid':q}
    elif mode=='serial':
        p=d.get('device','')
        if p not in serial_inventory() or not re.fullmatch(r'/dev/[A-Za-z0-9_./:+-]+',p): raise ValueError('Port serial tidak ditemukan')
        if not stat.S_ISCHR(os.stat(p).st_mode): raise ValueError('Port bukan perangkat karakter')
        for r in readings.values():
            oldport=r.get('driver.parameter.port','')
            if oldport.startswith('/dev/') and os.path.realpath(oldport)==os.path.realpath(p): raise ValueError('Port sudah digunakan')
        for oldport in re.findall(r'^\s*port\s*=\s*[\"\']?(/dev/[^\s\"\']+)',old,re.M):
            if os.path.realpath(oldport)==os.path.realpath(p): raise ValueError('Port sudah dikonfigurasi')
        if driver not in SER: raise ValueError('Pilih driver serial sesuai model')
        params={'port':p}
    elif mode=='snmp':
        driver='snmp-ups'; host=valid_ip(d.get('host','')); version=d.get('version'); community=d.get('community','')
        if version not in {'v1','v2c'} or not re.fullmatch(r'[A-Za-z0-9_.@!$%+-]{1,80}',community): raise ValueError('Versi atau community SNMP tidak valid')
        if any(r.get('driver.parameter.port')==host for r in readings.values()) or re.search(r'^\s*port\s*=\s*[\"\']?'+re.escape(host)+r'(?=[\s\"\']|$)',old,re.M): raise ValueError('Alamat UPS sudah dikonfigurasi')
        params={'port':host,'snmp_version':version,'community':community}
    else: raise ValueError('Jenis koneksi tidak valid')
    if not any((Path(p)/driver).is_file() for p in ('/lib/nut','/usr/lib/nut','/usr/libexec/nut')): raise ValueError('Driver belum terpasang pada NUT server: '+driver)
    # Only named driver is started/stopped. No global driver restart and no shutdown action.
    unit='nut-driver@'+name+'.service'
    templ=any(Path(p).is_file() for p in ('/lib/systemd/system/nut-driver@.service','/usr/lib/systemd/system/nut-driver@.service','/etc/systemd/system/nut-driver@.service'))
    drvctl=next((x for x in ('/usr/sbin/upsdrvctl','/sbin/upsdrvctl','/usr/bin/upsdrvctl') if Path(x).is_file()),None)
    if not templ and not drvctl: raise ValueError('upsdrvctl tidak ditemukan')
    if ctl('show','-p','CanReload','--value','nut-server.service')!='yes': raise ValueError('NUT server tidak mendukung reload aman; konfigurasi tidak diubah')
    BACK.mkdir(mode=0o700,exist_ok=True); b=BACK/(name+'.conf'); shutil.copy2(CONF,b); os.chmod(b,0o600)
    st=CONF.stat()
    if mode=='snmp' and st.st_mode & 0o007: raise ValueError('Izin ups.conf terlalu terbuka untuk menyimpan community SNMP')
    def write(content):
        fd,tmp=tempfile.mkstemp(prefix='.andhara-',dir=CONF.parent)
        try:
            os.fchmod(fd,stat.S_IMODE(st.st_mode)); os.fchown(fd,st.st_uid,st.st_gid)
            with os.fdopen(fd,'w') as f: f.write(content); f.flush(); os.fsync(f.fileno())
            os.replace(tmp,CONF)
        finally:
            if os.path.exists(tmp): os.unlink(tmp)
    started=False
    try:
        if CONF.read_text()!=old: raise ValueError('Konfigurasi berubah; ulangi')
        write(old.rstrip()+'\n\n['+name+']\n    driver = '+driver+'\n'+''.join('    '+k+' = '+v+'\n' for k,v in params.items()))
        started=True
        if templ: ctl('start',unit,timeout=25)
        else: run(drvctl,'start',name,timeout=25)
        ctl('reload','nut-server.service')
        for i in range(8):
            try:
                r=raw(name)
                if set(r.get('ups.status','').split()) & {'OL','OB'}: break
            except Exception: pass
            time.sleep(1)
        else: raise ValueError('UPS baru tidak memberikan status valid')
        for n in existing:
            if not set(raw(n).get('ups.status','').split()) & {'OL','OB'}: raise ValueError('UPS lama kehilangan komunikasi')
        sensors={k:r[k] for k in ('ups.status','input.voltage','output.voltage','battery.charge','ups.load','battery.runtime','battery.voltage','ups.model','device.model') if k in r}
        if d.get('action')=='test':
            if templ: ctl('stop',unit)
            else: run(drvctl,'stop',name)
            write(old); ctl('reload','nut-server.service')
            for n in existing:
                if not set(raw(n).get('ups.status','').split()) & {'OL','OB'}: raise ValueError('UPS lama kehilangan komunikasi setelah tes')
            started=False
            return {'ok':True,'target':'temporary','driver':driver,'sensors':sensors}
        if templ:
            try: ctl('enable',unit)
            except Exception:
                if subprocess.run(['/usr/bin/systemctl','is-active','--quiet','nut-driver-enumerator.path']).returncode!=0: raise
        return {'ok':True,'target':name+'@localhost','driver':driver,'sensors':sensors}
    except Exception:
        if started:
            try:
                if templ: ctl('stop',unit); ctl('disable',unit)
                else: run(drvctl,'stop',name)
            except Exception: pass
            write(old)
            try: ctl('reload','nut-server.service')
            except Exception: raise ValueError('Rollback file berhasil, reload NUT gagal; periksa service NUT')
        raise ValueError('Penambahan gagal; konfigurasi lama dipulihkan. Periksa driver, kabel atau akses SNMP.')
def main():
    d=json.loads(sys.stdin.readline(8193)); action=d.get('action')
    if action=='scan':
        usb=usb_inventory(); occupied=set(); serial_used=set()
        try:
            for n in upsc('-l','localhost').splitlines():
                try:
                    r=raw(n); v=r.get('ups.vendorid') or r.get('driver.parameter.vendorid'); q=r.get('ups.productid') or r.get('driver.parameter.productid')
                    if v and q: occupied.add((v.lower(),q.lower()))
                    port=r.get('driver.parameter.port','')
                    if port.startswith('/dev/'): serial_used.add(os.path.realpath(port))
                except Exception: pass
        except Exception: pass
        for x in usb: x['used']=(x['vid'],x['pid']) in occupied
        return {'ok':True,'usb':usb,'serial':[p for p in serial_inventory() if os.path.realpath(p) not in serial_used][:80]}
    if action not in ('add','test'): raise ValueError('Aksi tidak valid')
    with open('/run/andhara-ups-setup.lock','a') as f:
        try: fcntl.flock(f,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError: raise ValueError('Penambahan UPS sedang berlangsung')
        return install(d)
if __name__=='__main__':
    try: result=main()
    except ValueError as e: result={'ok':False,'error':str(e)}
    except Exception: result={'ok':False,'error':'Setup gagal atau UPS lama belum dapat diverifikasi'}
    print(json.dumps(result),flush=True)
ANDHARA_HELPER_RC6
python3 -m py_compile "$TMP/app.py" "$TMP/helper.py"
LOCAL=0
NUT_BACKUP=''
if [[ $MODE == 1 ]]; then
 # NUT >=2.8 supports an empty device list. Older distributions use remote mode.
 NUTVER=$(dpkg-query -W -f='${Version}' nut-server)
 if dpkg --compare-versions "$NUTVER" ge 2.8~; then
  NUT_BACKUP=$(mktemp -d /var/backups/andhara-nut.XXXXXXXX)
  cp -a /etc/nut/. "$NUT_BACKUP/"
  # Do not activate upsmon; this is read-only monitoring, no shutdown automation.
  systemctl stop nut-monitor.service 2>/dev/null || true
  systemctl mask nut-monitor.service
  printf 'MODE=standalone\n' > /etc/nut/nut.conf
  printf 'LISTEN 127.0.0.1 3493\nALLOW_NO_DEVICE true\n' > /etc/nut/upsd.conf
  printf '# Add UPS via ANDHARA dashboard.\n' > /etc/nut/ups.conf
  chown root:nut /etc/nut/ups.conf /etc/nut/upsd.conf /etc/nut/nut.conf
  chmod 640 /etc/nut/ups.conf /etc/nut/upsd.conf /etc/nut/nut.conf
  if systemctl enable --now nut-server.service && systemctl is-active --quiet nut-server.service && [[ $(systemctl show -p CanReload --value nut-server.service) == yes ]]; then
   LOCAL=1
  else
   echo 'NUT lokal tidak mendukung start/reload aman. Instalasi diteruskan dalam mode Remote NUT.'
   systemctl disable --now nut-server.service 2>/dev/null || true
   cp -a "$NUT_BACKUP/." /etc/nut/
   systemctl unmask nut-monitor.service 2>/dev/null || true
  fi
 else
  echo "NUT $NUTVER belum mendukung mode kosong; hanya Remote NUT tersedia."
 fi
fi
useradd --system --user-group --home-dir "$DATA" --shell /usr/sbin/nologin andharaups
install -d -o root -g root -m 755 "$APP"
install -d -o andharaups -g andharaups -m 700 "$DATA" "$DATA/db"
install -o root -g root -m 644 "$TMP/app.py" "$APP/app.py"
install -o andharaups -g andharaups -m 600 "$TMP/settings.json" "$DATA/db/settings-v12.json"
if [[ $LOCAL == 1 ]]; then
 install -d -m 755 /usr/local/libexec
 install -o root -g root -m 700 "$TMP/helper.py" /usr/local/libexec/andhara-ups-setup.py
 cat >/etc/systemd/system/andhara-ups-setup.socket <<'UNIT'
[Unit]
Description=ANDHARA UPS restricted local configuration socket
[Socket]
ListenStream=/run/andhara-ups-setup.sock
SocketUser=root
SocketGroup=andharaups
SocketMode=0660
Accept=yes
MaxConnections=4
RemoveOnStop=yes
[Install]
WantedBy=sockets.target
UNIT
 cat >/etc/systemd/system/andhara-ups-setup@.service <<'UNIT'
[Unit]
Description=ANDHARA UPS local device setup
[Service]
Type=exec
User=root
Group=root
ExecStart=/usr/bin/python3 /usr/local/libexec/andhara-ups-setup.py
StandardInput=socket
StandardOutput=socket
StandardError=journal
UMask=0077
NoNewPrivileges=yes
UNIT
fi
cat >"/etc/systemd/system/$SERVICE.service" <<UNIT
[Unit]
Description=ANDHARA UPS Monitoring Universal Center
After=network.target nut-server.service
[Service]
Type=simple
User=andharaups
Group=andharaups
WorkingDirectory=$APP
Environment=ANDHARA_HOME=$DATA
Environment=ANDHARA_PORT=$PORT
Environment=ANDHARA_LOCAL_SETUP=$LOCAL
Environment=PYTHONDONTWRITEBYTECODE=1
ExecStart=/usr/bin/python3 $APP/app.py
Restart=on-failure
RestartSec=5
UMask=0077
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ReadWritePaths=$DATA/db
MemoryMax=200M
[Install]
WantedBy=multi-user.target
UNIT
# On web service failure leave diagnostics, disable app and helper instead of claiming success.
failed(){
 trap - ERR
 systemctl disable --now "$SERVICE.service" 2>/dev/null || true
 if [[ $LOCAL == 1 ]]; then systemctl disable --now andhara-ups-setup.socket 2>/dev/null || true; fi
 echo 'Instalasi gagal pada tahap layanan. File dipertahankan untuk diagnosis; jangan jalankan ulang sebelum diperiksa.' >&2
 journalctl -u "$SERVICE.service" -n 20 --no-pager >&2 || true
 exit 1
}
trap failed ERR
systemctl daemon-reload
if [[ $LOCAL == 1 ]]; then systemctl enable --now andhara-ups-setup.socket; fi
systemctl enable --now "$SERVICE.service"
python3 - "$PORT" "$TMP/test-auth.json" <<'PYTEST'
import sys,time,urllib.request,urllib.error,json,base64
port=sys.argv[1]; c=json.load(open(sys.argv[2])); root='http://127.0.0.1:'+port
h={'Authorization':'Basic '+base64.b64encode((c['user']+':'+c['password']).encode()).decode()}
def get(path,headers=h):
    return urllib.request.urlopen(urllib.request.Request(root+path,headers=headers),timeout=8).read()
for i in range(15):
    try: get('/api/universal'); break
    except (OSError,urllib.error.URLError): time.sleep(1)
else: raise RuntimeError('Dashboard tidak tersedia')
for path in ['/dashboard','/devices','/monitoring','/history','/reports','/notifications','/settings','/system']:
    assert b'V2.0 RC6 Universal Installer' in get(path),path
assert json.loads(get('/api/universal'))['devices']==[],'Instalasi kosong diharapkan'
assert 'password' not in json.loads(get('/api/settings'))
try: get('/api/settings',{})
except urllib.error.HTTPError as e: assert e.code==401
else: raise RuntimeError('Endpoint tidak terlindungi')
print('PASS: 8 halaman, API, kondisi kosong dan autentikasi.')
PYTEST
rm -f "$TMP/test-auth.json"
trap - ERR
printf '\nINSTALASI BERHASIL\n'
printf 'Dashboard: http://%s:%s/dashboard\n' "$(hostname -I | awk '{print $1}')" "$PORT"
if [[ $LOCAL == 1 ]]; then echo 'Mode: Center + wizard UPS lokal'; else echo 'Mode: Center Remote NUT'; fi
printf 'Data: %s\nService: %s\n' "$DATA" "$SERVICE"
if [[ -n $NUT_BACKUP ]]; then printf 'Backup konfigurasi NUT: %s\n' "$NUT_BACKUP"; fi
echo 'Masuk dengan username/password yang dibuat saat instalasi. Gunakan LAN/VPN tepercaya atau reverse proxy HTTPS; HTTP Basic tidak terenkripsi.'
echo 'Tambahkan UPS melalui Perangkat UPS. Jangan membuka port 8090/3493 ke Internet publik.'

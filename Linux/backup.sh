#!/usr/bin/env bash
# WebDAV 备份管理。安装命令见 Linux/README.md。
# WDB_VERSION=2.0.0
set -eu
umask 077
(( EUID == 0 )) || { echo '请使用 root 运行'; exit 1; }
if ! command -v python3 >/dev/null; then
    if command -v apt-get >/dev/null; then apt-get update && apt-get install -y python3
    elif command -v dnf >/dev/null; then dnf install -y python3
    elif command -v yum >/dev/null; then yum install -y python3
    elif command -v apk >/dev/null; then apk add python3
    else echo '请安装 Python 3.8 或更新版本'; exit 1; fi
fi
exec python3 -I - "$0" "$@" 3<&0 <<'WDB_PY'
import sys, os, io, json, time, datetime, tempfile, shutil, tarfile, stat
import re, secrets, hashlib, base64, getpass, fcntl, subprocess, http.client
from pathlib import Path
from urllib.parse import urlsplit, quote, urljoin, urlencode, unquote
import xml.etree.ElementTree as ET

os.dup2(3,0)
os.close(3)
sys.stdin=open(0,encoding='utf8',closefd=False)
if sys.version_info < (3,8):
    sys.exit('需要 Python 3.8 或更新版本')
SOURCE=Path(sys.argv[1])
VERSION='2.0.0'
RAW='https://raw.githubusercontent.com/yeqiu233/config_template/main/Linux/backup.sh'
BIN=Path('/usr/local/bin/wdb')
STATE=Path('/etc/webdav-backup')
LOG=Path('/var/log/webdav_backup.log')
CRON=Path('/etc/cron.d/wdb')
CFG=STATE/'settings.json'
INDEX=STATE/'history.json'
STATUS=STATE/'status.json'
MARK='# WebDAV 备份管理。安装命令见 Linux/README.md。'
NAME=r'wdb-\d{8}_\d{6}-[a-f0-9]{12}'
STATE.mkdir(mode=0o700,parents=True,exist_ok=True)
STATE.chmod(0o700)

def require(val,msg):
    if not val: raise ValueError(msg)

def read(path,default):
    return json.loads(path.read_text()) if path.exists() else default

def atomic(path,data,mode=0o600):
    if not isinstance(data,bytes):
        data=json.dumps(data,ensure_ascii=False,indent=2).encode()
    with tempfile.NamedTemporaryFile(dir=path.parent,delete=False) as f:
        try:
            f.write(data)
            f.flush()
            os.fchmod(f.fileno(),mode)
            os.fsync(f.fileno())
            os.replace(f.name,path)
        finally:
            if os.path.exists(f.name): os.unlink(f.name)

def log(message):
    line=time.strftime('[%F %T] ')+str(message)
    print(line,flush=True)
    if LOG.exists() and LOG.stat().st_size>5*1024**2:
        LOG.replace(str(LOG)+'.1')
    with LOG.open('a') as f: print(line,file=f)

def lock():
    f=(STATE/'lock').open('a')
    try: fcntl.flock(f,fcntl.LOCK_EX|fcntl.LOCK_NB)
    except BlockingIOError: raise ValueError('其他操作正在执行，请稍后重试')
    return f

def valid_url(url):
    u=urlsplit(url)
    require(u.scheme in ('http','https') and u.hostname and not u.username and '@' not in u.netloc
            and not re.search(r'[\s]',u.netloc) and not re.search(r'[%?#\\\x00-\x1f]',url)
            and all(x not in ('','.','..') for x in u.path.split('/')[1:]) and u.path,'请填写专用子目录的完整地址，中文和空格直接输入')
    return u

def storage(c):
    url=input('WebDAV 专用目录地址：').strip().rstrip('/')
    u=valid_url(url)
    if u.scheme=='http': print('HTTP 会明文传输凭据和文件，请仅在可信网络使用')
    user=input('账号：')
    password=getpass.getpass('密码：')
    require(user and ':' not in user and password,'账号或密码无效')
    c.pop('test',None)
    c.update(url=url,user=user,password=password)

def source(s):
    p=Path(s)
    require(p.is_absolute() and p.is_dir() and p.resolve()==p and p!=Path('/')
            and STATE!=p and p not in STATE.parents and STATE not in p.parents,
            '目录无效、路径已改变或包含配置文件：'+s)
    return p

def add(c,s):
    require(Path(s).is_absolute(),'请使用绝对路径')
    p=source(str(Path(s).resolve()))
    require(str(p) not in c['dirs'],'目录已存在')
    c['dirs'].append(str(p))

def strategy(c):
    m=input('1 压缩上传  2 直接上传 [回车保持当前模式]：').strip()
    if m:
        require(m in ('1','2'),'模式无效')
        c['mode']='compressed' if m=='1' else 'direct'
    n=input('成功备份保留份数，0 永久保留，1 仅保留最新 [{}]：'.format(c['keep'])).strip()
    if n:
        require(n.isdecimal(),'份数必须为非负整数')
        c['keep']=int(n)

def configure(c):
    storage(c)
    c['dirs']=[]
    while True:
        s=input('本地绝对路径，空行结束：')
        if not s: break
        add(c,s)
    require(c['dirs'],'至少需要一个目录')
    strategy(c)

def dirs(c):
    for i,s in enumerate(c['dirs'],1): print(i,s)
    op=input('1 添加  2 移除  回车返回：')
    if op=='1': add(c,input('本地绝对路径：'))
    elif op=='2':
        i=int(input('移除编号：'))
        require(len(c['dirs'])>1 and 1<=i<=len(c['dirs']),'编号无效或只剩一个目录')
        c['dirs'].pop(i-1)

def settings():
    if CFG.exists(): return read(CFG,{})
    c=dict(dirs=[],mode='compressed',keep=7,owner=secrets.token_hex(16))
    old=STATE/'config'
    if old.exists():
        url,user,password,mode,policy,*paths=old.read_text().splitlines()
        valid_url(url)
        require(paths and mode in ('compressed','direct') and policy in ('keep','replace'),'旧版配置无效')
        c.update(url=url,user=user,password=password,mode=mode,dirs=paths,keep=int(policy=='replace'))
        atomic(CFG,c)
        print('已迁移旧配置，旧目录不参与清理。保留份数：',c['keep'])
    return c

def install(data):
    require(not BIN.exists() or MARK.encode() in BIN.read_bytes().splitlines()[:3],'wdb 已被其他程序占用')
    require(data.startswith(('#!/usr/bin/env bash\n'+MARK+'\n').encode()) and data.endswith(b'\nWDB_PY\n'),'无效的更新文件')
    subprocess.run(['bash','-n'],input=data,check=True)
    compile(data.split(b"<<'WDB_PY'\n",1)[1].rsplit(b'\nWDB_PY',1)[0],'<wdb>','exec')
    BIN.parent.mkdir(parents=True,exist_ok=True)
    atomic(BIN,data,0o755)
    print('已安装',BIN,'，输入 wdb 打开菜单')

def update():
    result=subprocess.run(['curl','-q','-fsSL','--proto','=https','--retry','2','--max-time','60',RAW],stdout=subprocess.PIPE,check=True)
    if result.stdout==BIN.read_bytes(): print('已经是最新版本')
    else: install(result.stdout)

def safe_path(s):
    require(isinstance(s,str) and not any(x in ('','.','..') for x in s.split('/'))
            and not re.search(r'[\\\x00-\x1f]',s),'文件路径无效或不安全')
    return s

class Dav:
    def __init__(self,c):
        self.u=valid_url(c['url'])
        self.auth='Basic '+base64.b64encode((c['user']+':'+c['password']).encode()).decode()
        self.key=hashlib.sha256((c['url']+'\n'+c['user']).encode()).hexdigest()

    def request(self,method,path='',body=None,out=None,depth=0,allow=()):
        target=quote(self.u.path+('/'+safe_path(path) if path else ''))
        u=self.u
        for hop in range(5):
            headers={} if hop else {'Authorization':self.auth}
            if method=='PROPFIND': headers['Depth']=str(depth)
            conn=(http.client.HTTPSConnection if u.scheme=='https' else http.client.HTTPConnection)(u.hostname,u.port,timeout=10)
            try:
                conn.connect()
                conn.sock.settimeout(300 if method in ('PUT','GET') else 60)
                if hasattr(body,'fileno'):
                    headers['Content-Length']=str(os.fstat(body.fileno()).st_size)
                conn.request(method,target,body,headers)
                r=conn.getresponse()
                if method=='GET' and r.status in (301,302,303,307,308):
                    u=urlsplit(urljoin(u.scheme+'://'+u.netloc+target,r.getheader('Location','')))
                    require(u.scheme=='https' or u.scheme==self.u.scheme=='http','拒绝不安全的下载跳转')
                    target=(u.path or '/')+('?'+u.query if u.query else '')
                    continue
                if r.status in allow: return None
                ok={'MKCOL':(201,200,204),'PUT':(200,201,204),'DELETE':(200,204),'GET':(200,),'PROPFIND':(207,200)}
                if r.status not in ok[method]:
                    reason={401:'账号或密码错误',403:'权限不足',404:'路径不存在',409:'父目录不存在',507:'空间不足'}.get(r.status,r.reason)
                    raise ValueError(f'{method} HTTP {r.status} {reason}')
                if out is not None:
                    shutil.copyfileobj(r,out,1024*1024)
                    return True
                if method in ('GET','PROPFIND'):
                    data=r.read(32*1024**2+1)
                    require(len(data)<=32*1024**2,'目录响应或清单过大')
                    return data
                return True
            finally: conn.close()
        raise ValueError('下载跳转过多')

    def check(self,create=False):
        if self.request('PROPFIND',allow=(404,)) is None:
            require(create,'目标目录不存在，备份时会尝试创建')
            self.request('MKCOL')
        log('WebDAV 连接正常')

    def manifest(self,name):
        require(re.fullmatch(NAME,name),'备份名称无效')
        m=json.loads(self.request('GET',name+'/manifest.json'))
        require(m.get('name')==name and m.get('format')==2 and m.get('files'),'无效的备份清单')
        return m

def retry(fn,delay):
    for i in range(3):
        try: return fn()
        except (OSError,http.client.HTTPException,ValueError) as e:
            if i==2: raise
            log(f'{e}，{delay} 秒后重试')
            time.sleep(delay)

def digest(f):
    h=hashlib.sha256()
    for block in iter(lambda:f.read(1024*1024),b''): h.update(block)
    return h.hexdigest()

def upload(d,m,p,rel):
    name=m['name']+'/'+safe_path(rel)
    def put():
        with p.open('rb') as f:
            before=os.fstat(f.fileno())
            require(stat.S_ISREG(before.st_mode),'不是普通文件')
            sha=digest(f)
            f.seek(0)
            d.request('PUT',name,f)
            after=os.fstat(f.fileno())
            require((before.st_size,before.st_mtime_ns)==(after.st_size,after.st_mtime_ns)
                    and f.tell()==before.st_size,'上传期间文件发生变化')
            return dict(path=rel,size=before.st_size,sha256=sha)
    item=retry(put,3)
    m['files'].append(item)
    print('已上传',rel,item['size'],'字节',flush=True)

def walk_error(e): raise e

def backup(c,d):
    paths=[source(s) for s in c['dirs']]
    require(paths,'没有备份目录')
    retry(lambda:d.check(True),30)
    name=time.strftime('wdb-%Y%m%d_%H%M%S-')+secrets.token_hex(6)
    m=dict(format=2,name=name,owner=c['owner'],mode=c['mode'],files=[],folders=[],sources={})
    log('开始备份 '+name)
    d.request('MKCOL',name)
    for i,p in enumerate(paths,1):
        root=safe_path(f'{i:02d}-{p.name}')
        m['sources'][root]=str(p)
        if c['mode']=='compressed':
            with tempfile.TemporaryDirectory(dir=STATE) as tmp:
                archive=Path(tmp)/'data.tar.gz'
                with tarfile.open(archive,'w:gz',dereference=False) as tar:
                    tar.add(p,arcname=root)
                upload(d,m,archive,root+'.tar.gz')
        else:
            for base,sub,files in os.walk(p,onerror=walk_error):
                rel=Path(root)/Path(base).relative_to(p)
                remote=safe_path(str(rel))
                d.request('MKCOL',name+'/'+remote)
                m['folders'].append(remote)
                for file in files:
                    fp=Path(base)/file
                    if not stat.S_ISREG(fp.lstat().st_mode): continue
                    upload(d,m,fp,str(rel/file))
    require(m['files'],'没有可上传的文件')
    data=json.dumps(m,ensure_ascii=False).encode()
    require(len(data)<=32*1024**2,'清单超过 32 MiB，建议改用压缩上传')
    idx=read(INDEX,{})
    entries=idx.setdefault(d.key,[])
    n=c['keep']
    if n>0 and len(entries)>=n:
        log('清理前回读新备份并校验 SHA-256')
        for item in m['files']:
            h=hashlib.sha256()
            class Sink:
                def write(self,block): h.update(block)
            d.request('GET',name+'/'+item['path'],out=Sink())
            require(h.hexdigest()==item['sha256'],'新备份校验失败')
    retry(lambda:d.request('PUT',name+'/manifest.json',data),3)
    require(d.manifest(name)==m,'远端清单校验失败，保留历史备份')
    entries.append(name)
    atomic(INDEX,idx)
    log('已提交备份 {}，共 {} 个文件'.format(name,len(m['files'])))
    if n>0 and len(entries)>n:
        try:
            while len(entries)>n:
                old=entries[0]
                require(old!=name and d.manifest(old)['owner']==c['owner'],'旧清单不属于当前安装')
                d.request('DELETE',old)
                entries.pop(0)
                atomic(INDEX,idx)
                log('已清理 '+old)
        except Exception as e:
            raise ValueError('已上传，校验或清理未完成：'+str(e)) from e
    return name

def history(d):
    data=d.request('PROPFIND',depth=1)
    names=set()
    for node in ET.fromstring(data).findall('{DAV:}response'):
        href=node.findtext('{DAV:}href','')
        name=unquote(urlsplit(href).path).rstrip('/').split('/')[-1]
        if re.fullmatch(NAME,name): names.add(name)
    result=[]
    for name in sorted(names,reverse=True):
        try: m=d.manifest(name)
        except (ValueError,OSError,http.client.HTTPException):
            print(name,'清单缺失或不可读，跳过')
            continue
        result.append(name)
        print(len(result),name,'压缩' if m['mode']=='compressed' else '直接',
              sum(i['size'] for i in m['files']),'字节')
    if not result: print('未找到可用的 v2 备份')
    return result

def extract(archive,dest):
    with tarfile.open(archive,'r:gz') as tar:
        for item in tar:
            p=dest/safe_path(item.name)
            if item.isdir(): p.mkdir(parents=True,exist_ok=True)
            elif item.isreg():
                p.parent.mkdir(parents=True,exist_ok=True)
                with tar.extractfile(item) as f,p.open('xb') as out: shutil.copyfileobj(f,out)
                p.chmod((item.mode & 0o700) | 0o600)
            else: print('跳过链接或特殊文件',item.name)

def restore(d,args):
    if args: name=args[0]
    else:
        items=history(d)
        if not items: return
        i=int(input('恢复编号：'))
        require(1<=i<=len(items),'编号无效')
        name=items[i-1]
    m=d.manifest(name)
    dest=Path(args[1] if len(args)>1 else input('恢复到新的绝对路径（不可已存在）：'))
    require(dest.is_absolute() and dest.parent.is_dir() and not dest.exists(),'请选择不存在的新目录，父目录须已存在')
    dest=dest.parent.resolve()/dest.name
    require(dest.parent.stat().st_mode & 0o022==0 or dest.parent.stat().st_mode & stat.S_ISVTX,'恢复父目录不能允许其他用户修改')
    require(dest.parent.stat().st_uid==0,'请选择 root 拥有的父目录')
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        root=Path(tmp)/'restore'
        root.mkdir()
        for folder in m['folders']: (root/safe_path(folder)).mkdir(parents=True,exist_ok=True)
        for item in m['files']:
            rel=safe_path(item['path'])
            p=Path(tmp)/'archive' if m['mode']=='compressed' else root/rel
            p.parent.mkdir(parents=True,exist_ok=True)
            with p.open('xb+') as f:
                d.request('GET',name+'/'+rel,out=f)
                f.seek(0)
                require(digest(f)==item['sha256'],'校验失败：'+rel)
            if m['mode']=='compressed':
                extract(p,root)
                p.unlink()
        require(not os.path.lexists(dest),'目标已存在')
        root.rename(dest)
    log('恢复完成 '+str(dest))

def schedule(c):
    require(not CRON.exists() or CRON.read_text().startswith('# managed by wdb\n'),'已有其他同名 cron 文件')
    value=input('每天执行时间 HH:MM（服务器时间），0 关闭：').strip()
    if value=='0':
        CRON.unlink(missing_ok=True)
        return
    require(re.fullmatch(r'([01]\d|2[0-3]):[0-5]\d',value),'时间无效')
    require(CRON.parent.is_dir(),'请先安装支持 /etc/cron.d 的 cron 服务')
    hour,minute=map(int,value.split(':'))
    atomic(CRON,f'# managed by wdb\n{minute} {hour} * * * root {BIN} run >/dev/null 2>&1\n'.encode(),0o644)
    print('已写入',CRON,'，需确保 cron 或 crond 服务正在运行')

def notify(c,text):
    if not c.get('token'): return
    conn=http.client.HTTPSConnection('api.telegram.org',timeout=15)
    try:
        conn.request('POST','/bot'+c['token']+'/sendMessage',urlencode(dict(chat_id=c['chat'],text=text)),
                     {'Content-Type':'application/x-www-form-urlencoded'})
        r=conn.getresponse()
        require(r.status==200 and json.loads(r.read()).get('ok'),'Telegram 通知失败，请检查配置')
    finally: conn.close()

def notification(c):
    token=getpass.getpass('Telegram Bot Token（输入 0 关闭）：')
    if token=='0':
        c.pop('token',None)
        c.pop('chat',None)
        return
    require(re.fullmatch(r'\d+:[\w-]+',token),'Token 格式错误')
    c.update(token=token,chat=input('Chat ID：').strip())
    notify(c,'wdb 测试通知')

def run(c,d):
    result='失败'
    try:
        name=backup(c,d)
        result='成功 '+name
    finally:
        stamp=time.strftime('%F %T')
        atomic(STATUS,dict(time=stamp,result=result))
        log('备份'+result)
        try: notify(c,stamp+' 备份'+result)
        except Exception: log('Telegram 通知发送失败')

def status(c):
    last=read(STATUS,{})
    job='未设置'
    if CRON.exists() and CRON.read_text().startswith('# managed by wdb\n'):
        mm,hh=CRON.read_text().splitlines()[1].split()[:2]
        job=f'每天 {hh.zfill(2)}:{mm.zfill(2)}'
    print('\nWebDAV 备份管理 v'+VERSION)
    print('存储地址',c.get('url','未配置'))
    print('最近连接测试',c.get('test','未测试'))
    print('模式','压缩' if c['mode']=='compressed' else '直接',' | 目录',len(c['dirs']),' | 保留',c['keep'] or '全部')
    print('定时',job,' | 通知','开启' if c.get('token') else '关闭')
    print('上次备份',last.get('time','暂无'),last.get('result',''))
    for s in c['dirs']: print(' ',s)

actions='run storage dirs policy cron check history restore log notify update uninstall'.split()
def execute(action,args):
    with lock():
        c=settings()
        if action=='install':
            install(SOURCE.read_bytes())
            if c['dirs']:
                print('已有配置已保留')
                return
            action='config'
        if action=='status': return status(c)
        if action=='version': return print(VERSION)
        if action=='update': return update()
        if action=='log':
            if LOG.exists(): print('\n'.join(LOG.read_text(errors='replace').splitlines()[-100:]))
            else: print('暂无日志')
            return
        if action=='uninstall':
            if input('输入 REMOVE 卸载程序和内置定时任务，保留配置、日志和备份：')=='REMOVE':
                if CRON.exists() and CRON.read_text().startswith('# managed by wdb\n'): CRON.unlink()
                if BIN.exists() and MARK.encode() in BIN.read_bytes().splitlines()[:3]: BIN.unlink()
                print('已卸载')
                return True
            return
        if action=='storage' and not c['dirs']: action='config'
        handlers=dict(config=configure,storage=storage,dirs=dirs,policy=strategy,notify=notification,cron=schedule)
        if action in handlers:
            handlers[action](c)
            atomic(CFG,c)
            print('已保存')
            return
        require(c.get('url') and c['dirs'],'请先执行 wdb config')
        d=Dav(c)
        if action=='run': run(c,d)
        elif action=='check':
            state='失败'
            try:
                d.check()
                state='正常'
            finally:
                c['test']=time.strftime('%F %T ')+state
                atomic(CFG,c)
        elif action=='history': history(d)
        elif action=='restore': restore(d,args)
        else: raise ValueError('用法：wdb [config|status|version|'+'|'.join(actions)+']')

def main():
    if len(sys.argv)>2:
        execute(sys.argv[2],sys.argv[3:])
        return
    while True:
        status(read(CFG,dict(dirs=[],mode='compressed',keep=7)))
        print(' 1. 立即备份     2. 存储配置     3. 备份目录管理')
        print(' 4. 备份策略     5. 定时任务     6. 连接测试')
        print(' 7. 历史备份     8. 恢复备份     9. 运行日志')
        print('10. 通知设置    11. 更新脚本    12. 卸载脚本')
        choice=input(' 0. 退出  请选择：').strip()
        if choice=='0': return
        if choice not in map(str,range(1,13)): continue
        try:
            if execute(actions[int(choice)-1],[]): return
            if choice=='11': return
        except Exception as e: log('操作失败：'+str(e))

try: main()
except (EOFError,KeyboardInterrupt): sys.exit('操作已取消')
except Exception as e:
    log('操作失败：'+str(e))
    sys.exit(1)
WDB_PY

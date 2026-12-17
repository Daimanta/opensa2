# Lists the rules a mission rules DLL (<mission>R.drl) registers, with the
# script-DLL variables and functions each condition and action uses.
#   python3 tools/re/rulemap.py <install>/missions/a2_fed01R.drl
# Needs objdump (binutils).
import struct,sys,subprocess,re
R=sys.argv[1]
d=open(R,'rb').read()
pe=struct.unpack_from('<I',d,0x3c)[0]; ns=struct.unpack_from('<H',d,pe+6)[0]; so=struct.unpack_from('<H',d,pe+20)[0]
base=struct.unpack_from('<I',d,pe+52)[0]
secs=[struct.unpack_from('<IIII',d,pe+24+so+i*40+8) for i in range(ns)]
def off(rva):
    for vs,v,rs,ro in secs:
        if v<=rva<v+max(vs,rs): return rva-v+ro
def va(o):
    for vs,v,rs,ro in secs:
        if ro<=o<ro+rs: return base+v+o-ro
imp={}
o=off(struct.unpack_from('<I',d,pe+24+104)[0])
while True:
    ilt,ts,fc,name,iat=struct.unpack_from('<IIIII',d,o)
    if name==0: break
    i=0
    while True:
        e=struct.unpack_from('<I',d,off(ilt or iat)+i*4)[0]
        if e==0: break
        if not e&0x80000000:
            n=d[off(e)+2:d.index(b'\0',off(e)+2)].decode()
            m=re.match(r'\?(?:p_)?([^@]+)',n); imp[base+iat+i*4]=m.group(1) if m else n
        i+=1
    o+=20
def target(a):
    o=off(a-base)
    if d[o]==0xe9: return a+5+struct.unpack_from('<i',d,o+1)[0]
    return a
def refs(a,n=0x300):
    a=target(a)
    out=subprocess.run(['objdump','-d','-M','intel','--no-show-raw-insn','--start-address=%#x'%a,'--stop-address=%#x'%(a+n),R],capture_output=True,text=True).stdout
    names=[]
    for l in out.splitlines():
        for h in re.findall(r'ds:0x([0-9a-f]+)',l):
            x=imp.get(int(h,16))
            if x and x not in names and x!='g_pSI': names.append(x)
        if re.search(r'\tret',l): break
    return names
# create_rule sites: push name; push act; push cond
for m in re.finditer(rb'\x68(....)\x68(....)\x68(....)',d):
    nm,act,cond=[struct.unpack('<I',g)[0] for g in m.groups()]
    no=off(nm-base) if base<=nm<base+0x100000 else None
    if no is None: continue
    s=d[no:d.find(b'\0',no)]
    if not s or len(s)>60 or not all(32<c<127 for c in s): continue
    print(s.decode(), '| cond:', ','.join(refs(cond)), '| act:', ','.join(refs(act)))

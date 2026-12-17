# Lists, over all mission DLLs, which ScriptInterface methods they call
# (calls through g_pSI) and in how many missions. Needs slots.txt: one
# line per interface slot, "<index> <mangled symbol> <arg bytes>".
# Needs objdump (binutils).
# For every mission DLL: which ScriptInterface slots are called (via g_pSI).
import struct,sys,subprocess,re,os,glob,collections
M=os.path.expanduser('~/mnt/Star Trek Armada II/missions')
slots={}
for l in open('slots.txt'):
    p=l.split()
    if len(p)>=2 and p[0].isdigit(): slots[int(p[0])]=p[1]
def pe_info(d):
    pe=struct.unpack_from('<I',d,0x3c)[0]; ns=struct.unpack_from('<H',d,pe+6)[0]; so=struct.unpack_from('<H',d,pe+20)[0]
    base=struct.unpack_from('<I',d,pe+52)[0]
    secs=[struct.unpack_from('<IIII',d,pe+24+so+i*40+8) for i in range(ns)]
    def off(rva):
        for vs,v,rs,ro in secs:
            if v<=rva<v+max(vs,rs): return rva-v+ro
    return pe,base,off
def gpsi_refs(path):
    d=open(path,'rb').read(); pe,base,off=pe_info(d); refs=set()
    ex=struct.unpack_from('<I',d,pe+24+96)[0]
    if ex:
        o=off(ex); n=struct.unpack_from('<I',d,o+24)[0]; fa,na,oa=struct.unpack_from('<III',d,o+28)
        for i in range(n):
            nm=struct.unpack_from('<I',d,off(na)+4*i)[0]; s=d[off(nm):d.index(b'\0',off(nm))]
            if s.startswith(b'?g_pSI@'):
                ordi=struct.unpack_from('<H',d,off(oa)+2*i)[0]; refs.add(base+struct.unpack_from('<I',d,off(fa)+4*ordi)[0])
    o=off(struct.unpack_from('<I',d,pe+24+104)[0])
    while True:
        ilt,ts,fc,name,iat=struct.unpack_from('<IIIII',d,o)
        if name==0: break
        i=0
        while True:
            e=struct.unpack_from('<I',d,off(ilt or iat)+i*4)[0]
            if e==0: break
            if not e&0x80000000 and d[off(e)+2:].startswith(b'?g_pSI@'): refs.add(base+iat+i*4)
            i+=1
        o+=20
    return refs
total=collections.Counter(); per={}
for path in sorted(glob.glob(M+'/*')):
    if not path.lower().endswith(('.dsl','.drl')): continue
    refs=gpsi_refs(path)
    out=subprocess.run(['objdump','-d','-M','intel','--no-show-raw-insn',path],capture_output=True,text=True).stdout.splitlines()
    used=collections.Counter(); recent=-100
    for k,l in enumerate(out):
        m=re.search(r'ds:0x([0-9a-f]+)',l)
        if m and int(m.group(1),16) in refs: recent=k
        m=re.search(r'call +DWORD PTR \[e[a-d]x\+0x([0-9a-f]+)\]',l)
        if m and k-recent<12:
            s=int(m.group(1),16)//4
            if s in slots: used[s]+=1
    stem=os.path.basename(path)[:-5].lower()
    per.setdefault(stem,collections.Counter()).update(used)
for stem,u in per.items():
    for s in u: total[s]+=1
print(len(per),'missions')
for s,n in total.most_common():
    m=re.match(r'\?([^@]+)',slots[s]).group(1)
    print(f'{n:3d} {s:3d} {m} {slots[s]}')

import re,struct,subprocess,sys,collections,bisect
b=sys.argv[1]; data=open(b,'rb').read()
nc=struct.unpack_from('<I',data,16)[0]; o=32; segs=[]
for _ in range(nc):
    c,s=struct.unpack_from('<2I',data,o)
    if c==0x19:
        va,vs,fo,fs=struct.unpack_from('<4Q',data,o+24); segs.append((va,vs,fo))
    o+=s
off=lambda a: next(fo+a-va for va,vs,fo in segs if va<=a<va+vs)
names=collections.defaultdict(list); addr={}
for l in subprocess.run(['nm','-n',b],capture_output=True,text=True).stdout.splitlines():
    p=l.split(' ',2)
    if len(p)==3 and p[0]: a=int(p[0],16); names[a].append(p[2]); addr.setdefault(p[2],a)
rec={}
for n,a in addr.items():
    if n.endswith('Tu'):
        r,sz=struct.unpack_from('<iI',data,off(a)); rec[n[:-2]]=(sz,a+r)
fun=re.compile(r'^(.*?)(TY\d+_|TQ\d+_)$')
own=collections.defaultdict(set)
entry=collections.defaultdict(list)
for n,(sz,t) in rec.items(): entry[t].append(n)
for a,ns in names.items():
    for n in ns:
        m=fun.match(n)
        if m and m[1] in rec: own[a].add((m[1],m[2][1]))
    for n in entry.get(a,()): own[a].add((n,'E'))
used=collections.defaultdict(lambda:(0,0)); code=set()
A=sorted(names)
cur=None; al={}
line=re.compile(r'^\s*([0-9a-f]+):\s+(\S+)\s*(.*)$')
sizeof=lambda op,r:4 if op.endswith('sw') else {'w':4,'x':8,'d':8,'s':4,'q':16,'b':1,'h':2}.get(r[0],8) if not op.endswith('b') and not op.endswith('h') else 1
p=subprocess.Popen(['xcrun','llvm-objdump','-d','--no-show-raw-insn',b],stdout=subprocess.PIPE,text=True,errors='replace')
norm=lambda r:'x'+r[1:] if r[0]=='w' else r
for l in p.stdout:
    m=line.match(l)
    if not m: continue
    a=int(m[1],16)
    if a in names:
        cur=own.get(a); al={}; first=True
        if cur:
            kinds={k for _,k in cur}; al={'x22':0} if 'Q' not in kinds else {'x22':'callee'}
            for n,_ in cur: code.add(n)
    if not cur: continue
    op=m[2]; args=m[3].split(';')[0].split('<')[0].strip()
    regs=[x.strip(' []!') for x in args.split(',')]
    mem=re.search(r'\[(x\d+|sp)(?:, #(-?0x[0-9a-f]+|-?\d+))?\](!)?(?:, #(-?0x[0-9a-f]+|-?\d+))?',args)
    if op[:2] in('ld','st') and mem:
        base=mem[1]; imm=int(mem[2] or '0',0); v=al.get(base)
        if base in('sp','x29') and not mem[3] and not mem[4]:
            for k,r in enumerate([r for r in regs if re.fullmatch(r'x(\d+|zr)',r) and r!=base][:2 if 'p' in op[2:4] else 1]):
                slot=(base,imm+8*k)
                if op[0]=='s':
                    al.pop(slot,None)
                    if r in al: al[slot]=al[r]
                else:
                    al.pop(r,None)
                    if slot in al: al[r]=al[slot]
            continue
        rs=[r for r in regs if re.fullmatch(r'[xwdsqbh](\d+|zr)|wzr|xzr',r)][:2 if 'p' in op[2:4] else 1]
        if isinstance(v,int):
            end=v+imm+sum(sizeof(op,r) for r in rs)
            for n,_ in cur:
                if end>used[n][0]: used[n]=(end,a)
        if op[0]=='l':
            for r in rs: al.pop(norm(r),None)
            if v=='callee' and imm==0 and rs: al[norm(rs[0])]=0
        if isinstance(v,int):
            if mem[3]: al[base]=v+imm
            elif mem[4]: al[base]=v+int(mem[4],0)
        continue
    if op=='mov' and len(regs)==2: 
        v=al.get(regs[1]); al.pop(norm(regs[0]) if regs[0][0] in'xw' else regs[0],None)
        if v is not None: al[regs[0]]=v
    elif op in('add','sub') and len(regs)==3 and regs[2].startswith('#') and isinstance(al.get(regs[1]),int):
        d=int(regs[2][1:],0); al[regs[0]]=al[regs[1]]+(d if op=='add' else -d)
    elif op in('bl','blr'):
        for i in range(19): al.pop(f'x{i}',None)
    elif op[0]!='b' and not op.startswith(('cb','tb','cmp','tst','ret','br','str','stp')) and regs and regs[0][:1] in('x','w'): al.pop(norm(regs[0]),None)
dm=lambda n:subprocess.run(['xcrun','swift-demangle','-compact',n.lstrip('_') if n.startswith('__') else n[1:]],capture_output=True,text=True).stdout.strip()[:170]
bad=[(n,rec[n][0],*used[n]) for n in rec if used[n][0]>rec[n][0]]
gap=collections.Counter(rec[n][0]-used[n][0] for n in rec if n in code and used[n][0])
print(b,'records',len(rec),'code found',len(code),'measured',sum(1 for n in rec if used[n][0]),'TOO SMALL',len(bad)); print('spare bytes',sorted(gap.items())[:12])
for n,s,u,a in bad[:25]: print(f'  size {s} uses {u} at {a:#x}',dm(n))
print('watch list')
for n in rec:
    if re.search(r'fA\w*_\w*U\w*_$|5sleep',n) and re.search('Recall|5sleep',n): print(f'  {rec[n][0]:4} uses {used[n][0]:4}',dm(n))

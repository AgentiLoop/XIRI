import sys
R=['?']*64
for i,n in enumerate('x0 x1 y0 y1 a0 b0 a2 b2 a1 b1 a b'.split()): R[4+i]=n
for i in range(8): R[16+i]='r%d'%i;R[24+i]='n%d'%i;R[32+i]='m%d'%i
for i,n in enumerate('sr omr sp ssh ssl la lc'.split()): R[57+i]=n
CC='cc ge ne pl nn ec lc gt cs lt eq mi nr es ls le'.split()
PER={0xffe0:'PBC',0xffe1:'PCC',0xffe2:'PBDDR',0xffe3:'PCDDR',0xffe4:'PBD',0xffe5:'PCD',0xffe8:'HCR',0xffe9:'HSR',0xffeb:'HTX',0xffec:'CRA',0xffed:'CRB',0xffee:'SSISR',0xffef:'RX/TX',0xfff0:'SCR',0xfff1:'SSR',0xfff2:'SCCR',0xfffe:'BCR',0xffff:'IPR'}
def disasm(mem,pc):
    w=mem.get(pc); used=[1]
    def nxt():
        used[0]=2; return mem.get(pc+1,0)
    def ad(s,a):
        if s=='x' and a in PER: return 'x:'+PER[a]
        return '%s:$%04x'%(s,a)
    def ea(f,s,imm=True):
        n=f&7;m=f>>3
        if m==6:
            v=nxt(); return '#$%06x'%v if n==4 else ad(s,v)
        return s+':'+['(r%d)-n%d'%(n,n),'(r%d)+n%d'%(n,n),'(r%d)-'%n,'(r%d)+'%n,'(r%d)'%n,'(r%d+n%d)'%(n,n),'','-(r%d)'%n][m]
    def alu(o):
        if o==0: return ''
        n='ab'[(o>>3)&1]; t='ba'[(o>>3)&1]
        if o&0x80:
            p=['x0,x0','y0,y0','x1,x0','y1,y0','x0,y1','y0,x0','x1,y0','y1,x1'][(o>>4)&7]
            return ['mpy','mpyr','mac','macr'][o&3]+' '+('-' if o&4 else '')+p+','+n
        k=o&0xf7; sp={0x13:'clr',0x03:'tst',0x11:'rnd',0x17:'not',0x22:'asr',0x23:'lsr',0x26:'abs',0x27:'ror',0x32:'asl',0x33:'lsl',0x36:'neg',0x37:'rol'}
        if k in sp: return sp[k]+' '+n
        if k in(2,6,0x12,0x16): return {2:'addr',6:'subr',0x12:'addl',0x16:'subl'}[k]+' '+t+','+n
        if k in(0x21,0x31,0x25,0x35): return ('adc ' if not k&4 else 'sbc ')+('xy'[(k>>4)&1])+','+n
        g=(o>>4)&7
        if g==0: src=t
        elif g==1: src=t
        elif g in(2,3): src='xy'[g-2]
        else: src=['x0','y0','x1','y1'][g-4]
        return ['add','tfr','or','eor','sub','cmp','and','cmpm'][o&7]+' '+src+','+n
    def par(w):
        if w&0x800000:
            xr=['x0','x1','a','b'][(w>>18)&3];yr=['y0','y1','a','b'][(w>>16)&3];xn=(w>>8)&7;yn=((w>>13)&3)|((xn^4)&4)
            f=lambda m,n:['(r%d)'%n,'(r%d)+n%d'%(n,n),'(r%d)-'%n,'(r%d)+'%n][m]
            x='x:'+f((w>>11)&3,xn);y='y:'+f((w>>20)&3,yn)
            return (x+','+xr if w&0x8000 else xr+','+x)+' '+(y+','+yr if w&0x400000 else yr+','+y)
        if w&0xffff00==0x200000: return ''
        if w&0xffe000==0x204000: return ea((w>>8)&31,'')[1:]
        if w&0xfc0000==0x200000: return R[(w>>13)&31]+','+R[(w>>8)&31]
        if w&0xe00000==0x200000: return '#$%02x,%s'%((w>>8)&255,R[(w>>16)&31])
        f=(w>>8)&63
        if w&0xf40000==0x400000:
            p=['a10','b10','x','y','a','b','ab','ba'][((w>>17)&4)|((w>>16)&3)]; e=ea(f,'l') if w&0x4000 else 'l:$%02x'%f
            return e+','+p if w&0x8000 else p+','+e
        if w&0xc00000==0x400000:
            r=R[((w>>17)&24)|((w>>16)&7)]; s='xy'[(w>>19)&1]; e=ea(f,s) if w&0x4000 else '%s:$%02x'%(s,f)
            return e+','+r if w&0x8000 else r+','+e
        if w&0xf00000==0x100000:
            s=(w>>14)&1
            if s==0: mr=['x0','x1','a','b'][(w>>18)&3];o='ab'[(w>>17)&1]+','+['y0','y1'][(w>>16)&1]
            else: mr=['y0','y1','a','b'][(w>>16)&3];o='ab'[(w>>19)&1]+','+['x0','x1'][(w>>18)&1]
            e=ea(f,'xy'[s]); return (e+','+mr if w&0x8000 else mr+','+e)+' '+o
        if w&0xfe4000==0x080000:
            c='ab'[(w>>16)&1]; return c+','+ea(f,'xy'[(w>>15)&1])+' '+['x0','y0'][(w>>15)&1]+','+c
        return '??'
    simple={0:'nop',4:'rti',5:'illegal',6:'swi',0xc:'rts',0x84:'reset',0x86:'wait',0x87:'stop',0x8c:'enddo'}
    hi=w>>16; f=(w>>8)&63
    if w in simple: s=simple[w]
    elif w&0xfe4000==0x084000 or w&0xfe0000==0x080000 and w&0x4000:
        ps='xy'[(w>>16)&1]; pa=ad(ps,0xffc0|(w&63)); form=(w>>6)&3
        if form==0: o=R[f]
        elif form==1: o=ea(f,'p')
        else: o=ea(f,'xy'[form&1])
        s='movep '+(o+','+pa if w&0x8000 else pa+','+o)
    elif w>=0x100000 or w&0xfe4000==0x080000:
        s=(alu(w&255) or 'move')+'  '+par(w)
    elif hi in(0xa,0xb) and not(w&0xfec0ff==0x0ac080) and not(w&0xfec0f0==0x0ac0a0):
        fm=(w>>14)&3; b=w&31; br=(w&0xc0==0) if fm==3 else w&0x80!=0; op=((w>>15)&2)|((w>>5)&1); sp='xy'[(w>>6)&1]
        o=[lambda:'%s:$%02x'%(sp,f),lambda:ea(f,sp),lambda:ad(sp,0xffc0|f),lambda:R[f]][fm]()
        if br: s=('js' if w&0x10000 else 'j')+('set' if w&0x20 else 'clr')+' #%d,%s,p:$%04x'%(b,o,nxt())
        else: s=['bclr','bset','bchg','btst'][op]+' #%d,%s'%(b,o)
    elif w&0xfe0000==0x0c0000: s=('jsr' if w&0x10000 else 'jmp')+' p:$%04x'%(w&0xfff)
    elif w&0xfe0000==0x0e0000: s=('js' if w&0x10000 else 'j')+CC[(w>>12)&15]+' p:$%04x'%(w&0xfff)
    elif w&0xfec0ff==0x0ac080: s=('jsr ' if w&0x10000 else 'jmp ')+ea(f,'p')
    elif w&0xfec0f0==0x0ac0a0: s=('js' if w&0x10000 else 'j')+CC[w&15]+' '+ea(f,'p')
    elif hi==6:
        if w&0x80: c='#$%03x'%(((w>>8)&255)|((w&15)<<8))
        elif w&0xc000==0xc000: c=R[f]
        else: c=ea(f,'xy'[(w>>6)&1]) if w&0x4000 else '%s:$%02x'%('xy'[(w>>6)&1],f)
        s='rep '+c if w&0x20 else 'do %s,p:$%04x'%(c,nxt()+1)
    elif w&0xffe0f0==0x044010: s='lua (r%d)%s,%s'%((w>>8)&7,['-n','+n','-','+'][(w>>11)&3],R[16+(w&15)])
    elif w&0xff00e0==0x0500a0: s='movec #$%02x,%s'%((w>>8)&255,R[(w&31)+32])
    elif w&0xff40e0==0x0440a0: a,b=R[(w&31)+32],R[f]; s='movec '+(b+','+a if w&0x8000 else a+','+b)
    elif w&0xff00a0==0x050020: r=R[(w&31)+32]; sp='xy'[(w>>6)&1]; e=ea(f,sp) if w&0x4000 else '%s:$%02x'%(sp,f); s='movec '+(e+','+r if w&0x8000 else r+','+e)
    elif w&0xff40c0==0x070000 or w&0xff40c0==0x074080: r=R[w&63]; e=ea(f,'p') if w&0x4000 else 'p:$%02x'%f; s='movem '+(e+','+r if w&0x8000 else r+','+e)
    elif w&0xff00fc in(0xf8,0xb8): s=('ori' if w&0x40 else 'andi')+' #$%02x,%s'%((w>>8)&255,['mr','ccr','omr','?'][w&3])
    elif w&0xffffc7==0x018040: s='div %s,%s'%(['x0','y0','x1','y1'][(w>>4)&3],'ab'[(w>>3)&1])
    elif w&0xfff8f7==0x01d815: s='norm r%d,%s'%((w>>8)&7,'ab'[(w>>3)&1])
    elif hi in(2,3):
        s='t'+CC[(w>>12)&15]+' '+alu(w&0x78|1)[4:]+(' r%d,r%d'%((w>>8)&7,w&7) if hi==3 else '')
    else: s='?? %06x'%w
    return s,used[0]
def lod(p):
    m={'P':{},'X':{},'Y':{},'L':{}};s=None
    for l in open(p):
        t=l.split()
        if not t: continue
        if t[0]=='_DATA': s=t[1];a=int(t[2],16)
        elif t[0][0]=='_': s=None
        elif s:
            if s=='L':
                for i in range(0,len(t),2): m['X'][a]=int(t[i],16);m['Y'][a]=int(t[i+1],16);a+=1
            else:
                for v in t: m[s][a]=int(v,16);a+=1
    return m
if __name__=='__main__':
    m=lod(sys.argv[1]);a=int(sys.argv[2],16);e=int(sys.argv[3],16)
    while a<e:
        if a not in m['P']: a+=1; continue
        s,n=disasm(m['P'],a); print('%04x  %s   %s'%(a,' '.join('%06x'%m['P'].get(a+i,0) for i in range(n)).ljust(13),s)); a+=n

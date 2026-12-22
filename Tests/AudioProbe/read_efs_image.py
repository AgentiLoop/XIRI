import struct,sys,os
class EFS:
    def __init__(s,p):
        s.f=open(p,'rb'); v=s.f.read(512); assert v[:4]==b'\x0b\xe5\xa9\x41'
        s.parts=[struct.unpack_from('>III',v,312+12*i) for i in range(16)]
        s.base=s.parts[0][1]; b=s.blk(1); s.size,s.fcg,s.cgf,s.cgi=struct.unpack_from('>IIIH',b)
        s.magic=struct.unpack_from('>I',b,28)
    def blk(s,n,c=1): s.f.seek((s.base+n)*512); return s.f.read(512*c)
    def inode(s,i):
        per=s.cgi*4; b=s.blk(s.fcg+(i//per)*s.cgf+(i%per)//4); r=b[(i%4)*128:][:128]
        mode,nl,uid,gid,size=struct.unpack_from('>HHHHI',r); ne=struct.unpack_from('>H',r,28)[0]
        def ex(d,n):
            o=[]
            for k in range(n):
                a,c=struct.unpack_from('>II',d,8*k); o.append((a&0xffffff,c>>24,c&0xffffff))
            return o
        if ne<=12: e=ex(r[32:],ne)
        else:
            nd=struct.unpack_from('>I',r[32:],4)[0]&0xffffff
            e=[]
            for bn,l,_ in ex(r[32:],nd): e+=ex(s.blk(bn,l),l*64)
            e=e[:ne]
        return mode,size,e,r
    def data(s,i):
        m,size,e,r=s.inode(i)
        if m>>12==0xa and not e: return r[32:32+size]
        o=bytearray(size+512*256)
        for bn,l,off in e: o[off*512:(off+l)*512]=s.blk(bn,l)
        return bytes(o[:size])
    def ls(s,i):
        d=s.data(i); o={}
        for b in range(0,len(d),512):
            k=d[b:b+512]
            if k[:2]!=b'\xbe\xef': continue
            for n in range(k[3]):
                p=k[4+n]*2
                if p: ino,l=struct.unpack_from('>IB',k,p); o[k[p+5:p+5+l].decode('latin1')]=ino
        return o
    def find(s,path):
        i=2
        for c in path.strip('/').split('/'):
            if c: 
                i=s.ls(i)[c]
        return i
    def walk(s,i=2,p=''):
        for n,j in sorted(s.ls(i).items()):
            if n in('.','..'): continue
            m,size,_,_=s.inode(j); yield p+'/'+n,j,m,size
            if m>>12==4: yield from s.walk(j,p+'/'+n)
if __name__=='__main__':
    e=EFS(sys.argv[1])
    if sys.argv[2]=='walk':
        for p,j,m,z in e.walk(): print(oct(m),z,p)
    else:
        for p in sys.argv[3:]:
            d=e.data(e.find(p)); open(sys.argv[2]+'/'+os.path.basename(p),'wb').write(d); print(p,len(d),d[:4].hex())

"""A few requests of the X protocol, enough to draw and read back."""
import socket,struct
class X:
    def __init__(s,port=6001):
        s.s=socket.create_connection(('127.0.0.1',port)); s.s.settimeout(15); s.q=0
        s.s.sendall(struct.pack('>BxHHHHxx',0x42,11,0,0,0)); h=s.rd(8); b=s.rd(struct.unpack('>H',h[6:8])[0]*4)
        assert h[0]==1,b
        s.base=struct.unpack('>I',b[4:8])[0]; s.n=0
        vl=struct.unpack('>H',b[16:18])[0]; o=32+(vl+3)//4*4+8*b[21]; s.root=struct.unpack('>I',b[o:o+4])[0]; s.depth=b[o+38]; s.visual=struct.unpack('>I',b[o+32:o+36])[0]
        s.black=struct.unpack('>I',b[o+12:o+16])[0]; s.white=struct.unpack('>I',b[o+8:o+12])[0]
    def rd(s,n):
        b=b''
        while len(b)<n:
            c=s.s.recv(n-len(b)); assert c; b+=c
        return b
    def id(s): s.n+=1; return s.base+s.n
    def req(s,op,d,body):
        body+=bytes(-len(body)%4); s.s.sendall(struct.pack('>BBH',op,d,len(body)//4+1)+body); s.q+=1
    def reply(s):
        while 1:
            h=s.rd(32)
            if h[0]==1: return h+s.rd(struct.unpack('>I',h[4:8])[0]*4)
            if h[0]==0: raise Exception('X error %d op %d'%(h[1],h[10]))
    def window(s,x,y,w,h,parent=None,override=1,bg=0):
        i=s.id(); s.req(1,0,struct.pack('>IIhhHHHHIIII',i,parent or s.root,x,y,w,h,0,1,0,2|512,bg,override)); s.req(8,0,struct.pack('>I',i)); return i
    def gc(s,d,**k):
        bits=dict(function=0,mask=1,fg=2,bg=3,width=4,style=5,cap=6,join=7,submode=15,dashoff=20,dashes=21); i=s.id(); m=0; v=b''
        for n in sorted(k,key=bits.get): m|=1<<bits[n]; v+=struct.pack('>I',k[n])
        s.req(55,0,struct.pack('>III',i,d,m)+v); return i
    def dashes(s,g,off,l): s.req(58,0,struct.pack('>IHH',g,off,len(l))+bytes(l))
    def points(s,d,g,p,rel=0): s.req(64,rel,struct.pack('>II',d,g)+b''.join(struct.pack('>hh',*q) for q in p))
    def line(s,d,g,p): s.req(65,0,struct.pack('>II',d,g)+b''.join(struct.pack('>hh',*q) for q in p))
    def segs(s,d,g,p): s.req(66,0,struct.pack('>II',d,g)+b''.join(struct.pack('>hhhh',*q) for q in p))
    def arcs(s,d,g,p): s.req(68,0,struct.pack('>II',d,g)+b''.join(struct.pack('>hhHHhh',*q) for q in p))
    def rect(s,d,g,p): s.req(70,0,struct.pack('>II',d,g)+b''.join(struct.pack('>hhHH',*q) for q in p))
    def pixmap(s,w,h,depth=None): i=s.id(); s.req(53,depth or s.depth,struct.pack('>IIHH',i,s.root,w,h)); return i
    def image(s,d,w,h):
        s.req(73,2,struct.pack('>IhhHHI',d,0,0,w,h,0xffffffff)); r=s.reply(); return r[1],r[32:]
    def sync(s): s.req(43,0,b''); s.reply()

"""Draws points, lines, dashes and arcs through the guest's X server and
compares the board's pixels with what the server draws itself into a pixmap,
then with the same picture cut around three windows.

Start XIRI with --forward 6001:6000 and a network address in IRIX, log in on
the desktop (that opens the X server to others), then: python3 drawing.py

Expected: "only board" is 0 but for a few pixels of lines past the edge, which
the server's own clipping loses. On the Entry board SGI's driver draws dashes
wrong that start in view and run under a window; the XS24 has 0 everywhere.
"""
import os, random, struct, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from x11 import X
x=X(); W,H=400,300
win=x.window(420,300,W,H,bg=0); ref=x.pixmap(W,H); g0=x.gc(win,fg=0); g=x.gc(win,fg=7)
bad=0
def clear(): 
    for d in(win,ref): x.req(70,0,struct.pack('>II',d,g0)+struct.pack('>hhHH',0,0,W,H))
def compare(name,draw):
    global bad
    clear(); draw(win); draw(ref); d1,a=x.image(win,W,H); d2,b=x.image(ref,W,H)
    st=len(a)//H; pa={(i%st,i//st) for i,v in enumerate(a) if v and i%st<W}; pb={(i%st,i//st) for i,v in enumerate(b) if v and i%st<W}
    print(f'{name}: board {len(pa)} pixels, server {len(pb)}, only board {len(pa-pb)}, only server {len(pb-pa)}',sorted(pa-pb)[:3],sorted(pb-pa)[:3]); return pa,pb
random.seed(1); P=lambda:(random.randrange(W),random.randrange(H)); O=lambda:(random.randrange(-300,W+300),random.randrange(-300,H+300))
p3=[P() for _ in range(3)]; compare('3 points',lambda d:x.points(d,g,p3))
p50=[P() for _ in range(50)]; compare('50 points',lambda d:x.points(d,g,p50))
compare('arcs',lambda d:x.arcs(d,g,[(20,20,150,100,0,360*64),(200,50,99,99,30*64,200*64),(100,150,61,122,0,360*64)]))
s=[(*P(),*P()) for _ in range(30)]; compare('30 lines inside',lambda d:x.segs(d,g,s))
o=[(*O(),*O()) for _ in range(40)]; compare('40 lines past the edge',lambda d:x.segs(d,g,o))
pl=[O() for _ in range(25)]; compare('polyline past the edge',lambda d:x.line(d,g,pl))
for n,st,ds in(('dash 4,4',1,[4,4]),('dash 1,1',1,[1,1]),('dash 5,3,2',1,[5,3,2]),('double dash',2,[6,2])):
    gd=x.gc(win,fg=7,bg=3,style=st); x.dashes(gd,0,ds)
    compare(n+' lines inside',lambda d:x.segs(d,gd,s[:10])); compare(n+' polyline',lambda d:x.line(d,gd,[P0 for P0 in pl[:8]])); 
    compare(n+' flat',lambda d:x.segs(d,gd,[(10,10,90,10),(90,20,10,20),(30,30,30,99),(40,99,40,30),(50,50,-20,50),(60,280,60,350)]))

# Cut around windows: the driver has to clip by itself.
random.seed(5); O=lambda:(random.randrange(-300,W+300),random.randrange(-300,H+300))
o=[(*O(),*O()) for _ in range(60)]; pl=[O() for _ in range(40)]; pt=[O() for _ in range(300)]
gd=x.gc(win,fg=7,bg=3,style=1); x.dashes(gd,0,[5,3]); gf=x.gc(win,fg=7,bg=3,style=2); x.dashes(gf,3,[7,2,1])
jobs={'lines':lambda:x.segs(win,g,o),'polyline':lambda:x.line(win,g,pl),'dashes':lambda:x.segs(win,gd,o),'dashed polyline':lambda:x.line(win,gd,pl),'two-colour dashes':lambda:x.line(win,gf,pl),'points':lambda:x.points(win,g,pt),
 'arcs':lambda:x.arcs(win,g,[(20,20,350,200,0,360*64),(120,100,99,99,30*64,200*64),(-60,150,361,222,0,360*64)])}
full={}
for n,j in jobs.items(): clear(); j(); full[n]=x.image(win,W,H)[1]
box=[(100,60,120,90),(250,150,60,100),(20,200,90,40)]
for b in box: x.window(*b,parent=win,bg=0)
x.sync(); st=len(full['lines'])//H
inside=lambda i:any(a<=i%st<a+w and b<=i//st<b+h for a,b,w,h in box)
for n,j in jobs.items():
    clear(); j(); p=x.image(win,W,H)[1]; f=full[n]
    d=[(i%st,i//st,f[i],p[i]) for i in range(len(p)) if f[i]!=p[i] and not inside(i)]
    print(f"{n}: {sum(1 for v in p if v)} pixels, {len(d)} differ",d[:4])

/* guest test: IRIS GL's pixmode and scrbox. Each line prints what came back
   and what SGI's manual pages lead one to expect. With an argument it also
   tests depths, for a board with the Z option. */
typedef int I; typedef float F; typedef unsigned U;
I winopen(char*); void RGBmode(void),gconfig(void),clear(void),prefposition(I,I,I,I),noborder(void),finish(void),ortho(F,F,F,F,F,F),cpack(U),mmode(I),loadmatrix(F*);
void pixmode(I,I),lrectwrite(I,I,I,I,U*),scrbox(I),getscrbox(I*,I*,I*,I*),rectzoom(F,F),linewidth(I),bgnpoint(void),endpoint(void),cmov2(F,F),charstr(char*);
void zbuffer(I),zclear(void),lsetdepth(I,I),zfunction(I),zsource(I);
void bgnpolygon(void),endpolygon(void),v3f(F*),bgnline(void),endline(void); I getgdesc(I),lrectread(I,I,I,I,U*); I sleep(I),printf(char*,...),fflush(void*); void exit(I);
enum { SHIFT, EXPAND, C0, C1, ADD24, SIZE, OFFSET, STRIDE, TTOB, RTOL, ZDATA };
static F id[]={1,0,0,0,0,1,0,0,0,0,1,0,0,0,0,1};
static U in[64], out[64], big[100*60]; static I wrong;
static void check(char*name,I n,U a,U b,U c,U d){U e[4]; I i,bad=0; e[0]=a;e[1]=b;e[2]=c;e[3]=d; for(i=0;i<n;i++) if((out[i]&0xffffff)!=e[i]) bad=1;
  wrong+=bad; printf("%s %s: %x %x %x %x, expected %x %x %x %x\n",bad?"WRONG":"ok",name,out[0],out[1],out[2],out[3],a,b,c,d); fflush(0);}
static void back(I y){I i; for(i=0;i<64;i++) out[i]=0; finish(); lrectread(10,y,13,y,out);}
static void reset(void){pixmode(SHIFT,0);pixmode(EXPAND,0);pixmode(ADD24,0);pixmode(SIZE,32);pixmode(OFFSET,0);pixmode(STRIDE,0);pixmode(TTOB,0);pixmode(RTOL,0);pixmode(ZDATA,0);}
static void box(char*name,I a,I b,I c,I d,I slack){I l,r,m,t,bad; getscrbox(&l,&r,&m,&t);
  bad=l>a||r<b||m>c||t<d||l<a-slack||r>b+slack||m<c-slack||t>d+slack; wrong+=bad;
  printf("%s box %s: %d %d %d %d, expected %d %d %d %d\n",bad?"WRONG":"ok",name,l,r,m,t,a,b,c,d); fflush(0);}
void main_(I n,char**v){ F a[3]; I i,hasz; a[2]=0;
  prefposition(100,299,100,299); noborder(); winopen("pixmode"); RGBmode(); gconfig(); mmode(2);
  ortho(-.5,199.5,-.5,199.5,-1.,1.); loadmatrix(id); cpack(0); clear(); hasz=n>1;
  reset(); pixmode(SIZE,1); pixmode(EXPAND,1); pixmode(C0,0x0000ff); pixmode(C1,0x00ff00); in[0]=0xa0000000; lrectwrite(10,10,13,10,in); reset(); back(10);
  check("1 bit, expanded",4,0xff00,0xff,0xff00,0xff);
  pixmode(SIZE,1); pixmode(EXPAND,1); pixmode(OFFSET,5); in[0]=0x05800000; lrectwrite(10,11,13,11,in); reset(); back(11);
  check("1 bit from bit 5",4,0xff00,0xff,0xff00,0xff00);
  in[0]=0x80818283; in[1]=0x84850000; pixmode(SIZE,8); pixmode(OFFSET,8); lrectwrite(10,12,13,12,in); reset(); back(12);
  check("8 bits from byte 1",4,0x81,0x82,0x83,0x84);
  in[0]=0x11112222; in[1]=0x33334444; in[2]=0x55550000; pixmode(SIZE,16); pixmode(OFFSET,16); lrectwrite(10,13,13,13,in); reset(); back(13);
  check("16 bits from half 1",4,0x2222,0x3333,0x4444,0x5555);
  in[0]=0x112233aa; in[1]=0xbbcc4455; in[2]=0x66778899; pixmode(SIZE,24); lrectwrite(10,14,13,14,in); reset(); back(14);
  check("24 bits",4,0x112233,0xaabbcc,0x445566,0x778899);
  in[0]=0x12;in[1]=0x34;in[2]=0x56;in[3]=0x78; pixmode(SHIFT,8); lrectwrite(10,15,13,15,in); reset(); back(15);
  check("shifted by 8",4,0x1200,0x3400,0x5600,0x7800);
  pixmode(ADD24,0x100); lrectwrite(10,16,13,16,in); reset(); back(16);
  check("0x100 added",4,0x112,0x134,0x156,0x178);
  pixmode(RTOL,1); lrectwrite(10,17,13,17,in); reset(); back(17);
  check("right to left",4,0x78,0x56,0x34,0x12);
  in[0]=1;in[1]=2;in[2]=3;in[3]=4;in[4]=5;in[5]=6;in[6]=7;in[7]=8; pixmode(TTOB,1); lrectwrite(10,18,13,19,in); reset(); back(18);
  check("top to bottom, lower row",4,5,6,7,8);
  pixmode(STRIDE,2); lrectwrite(10,20,11,21,in); reset(); back(21); check("stride",2,3,4,0,0);
  back(12); pixmode(SIZE,8); out[0]=0; lrectread(10,12,13,12,out); reset(); check("read as 8 bits",1,0x828384,0,0,0);
  wrong+=(out[0]!=0x81828384);
  if(hasz){ zbuffer(0); lsetdepth(0,0x7fffff); zclear(); in[0]=100;in[1]=200;in[2]=0x7ffff0;in[3]=0; pixmode(ZDATA,1); pixmode(ADD24,50); lrectwrite(10,10,13,10,in); reset();
    back(10); check("picture after depths",4,0xff00,0xff,0xff00,0xff); zsource(1); back(10); zsource(0); check("depths plus 50",3,150,250,0x800022,0);
    /* large ones go by DMA, and the library leaves the adding to the board */
    for(i=0;i<6000;i++) big[i]=1000+i; pixmode(ZDATA,1); pixmode(ADD24,50); lrectwrite(10,100,109,159,big); reset();
    zsource(1); back(100); check("depths by DMA",4,1050,1051,1052,1053); back(159); check("depths by DMA, top row",4,6950,6951,6952,6953); zsource(0); }
  for(i=0;i<6000;i++) big[i]=0x5a5a5a5a; pixmode(SIZE,1); pixmode(EXPAND,1); pixmode(C0,0x0000ff); pixmode(C1,0x00ff00); lrectwrite(10,100,109,159,big); reset();
  back(100); check("1 bit by DMA",4,0xff,0xff00,0xff,0xff00); back(159); check("1 bit by DMA, top row",4,0xff,0xff00,0xff,0xff00);
  scrbox(0); scrbox(1); cpack(0xffffff); a[0]=30;a[1]=40; bgnpoint(); v3f(a); endpoint(); box("point",30,30,40,40,1);
  a[0]=60;a[1]=90; bgnline(); v3f(a); a[0]=80;a[1]=50; v3f(a); endline(); box("line",30,80,40,90,1);
  bgnpolygon(); a[0]=100;a[1]=100; v3f(a); a[0]=150; v3f(a); a[1]=160; v3f(a); endpolygon(); box("triangle",30,149,40,159,1);
  lrectwrite(5,170,8,171,in); box("pixels",5,149,40,171,1);
  cmov2(20.,180.); charstr("H"); box("text",5,149,40,189,4);
  scrbox(2); clear(); lrectwrite(1,1,2,2,in); box("held",5,149,40,189,4);
  printf("wrong: %d\ndone\n",wrong); fflush(0); exit(0);
}

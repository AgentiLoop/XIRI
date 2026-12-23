/* guest test: the Z option through IRIS GL: depth, stencil, zdraw, pixel reads.
   Four pictures of 200 x 200 in one window, and what lrectread returns. */
typedef int I; typedef float F; typedef unsigned U;
I winopen(char*); void RGBmode(void),gconfig(void),clear(void),prefposition(I,I,I,I),noborder(void),finish(void),ortho(F,F,F,F,F,F),cpack(U),mmode(I),loadmatrix(F*);
void zbuffer(I),zclear(void),czclear(U,I),zfunction(I),lsetdepth(I,I),viewport(I,I,I,I),stensize(I),stencil(I,U,I,U,I,I,I),swritemask(U),sclear(U),wmpack(U),zdraw(I),frontbuffer(I),zsource(I),rectcopy(I,I,I,I,I,I),readsource(I);
void bgnpolygon(void),endpolygon(void),v3f(F*),bgnline(void),endline(void); I getgdesc(I),lrectread(I,I,I,I,U*); I sleep(I),printf(char*,...),fflush(void*); void exit(I);
static F id[]={1,0,0,0,0,1,0,0,0,0,1,0,0,0,0,1};
static U buf[16];
static void quad(U c,F x0,F y0,F x1,F y1,F zl,F zr){F v[3]; cpack(c); bgnpolygon(); v[0]=x0;v[1]=y0;v[2]=zl;v3f(v); v[0]=x1;v[2]=zr;v3f(v); v[1]=y1;v3f(v); v[0]=x0;v[2]=zl;v3f(v); endpolygon();}
static void pane(I n){viewport((n&1)*200,(n&1)*200+199,(n>>1)*200,(n>>1)*200+199); ortho(-1.,1.,-1.,1.,-1.,1.); loadmatrix(id);}
void main_(I n,char**v){
  I i; prefposition(100,499,100,499); noborder(); i=winopen("depth");
  RGBmode(); gconfig(); mmode(2);
  pane(0); cpack(0x404040); clear(); zbuffer(1); lsetdepth(0,0x7fffff); zclear(); zfunction(3);
  /* 0: two crossing planes and a line through both */
  quad(0xff0000ff,-.8,-.8,.8,.8,-.8,.8); quad(0xff00ff00,-.8,-.5,.8,.5,.8,-.8);
  {F a[3]; cpack(0xffffffff); bgnline(); a[0]=-.95;a[1]=0;a[2]=0;v3f(a); a[0]=.95;v3f(a); endline();}
  finish(); printf("pane0\n"); fflush(0);
  /* 1: greater-or-equal with the signed range */
  pane(1); lsetdepth((I)0xff800000,0x7fffff); zfunction(6); czclear(0xff303000,(I)0xff800000); quad(0xffff0000,-.8,-.8,.8,.8,.5,.5); quad(0xff00ffff,-.5,-.5,.5,.5,-.5,-.5); quad(0xff00ff00,-.3,-.3,.3,.3,.8,.8);
  finish(); printf("pane1\n"); fflush(0);
  /* 2: a hole cut with the stencil */
  stensize(4); gconfig(); mmode(2); pane(2); lsetdepth(0,0xfffff); /* stencil takes four of the 24 planes */ zfunction(3); cpack(0x202020); clear(); zclear(); sclear(0); stencil(1,1,7,15,0,0,2); wmpack(0); zbuffer(0); quad(0,-.4,-.4,.4,.4,0,0); wmpack(0xffffffff);
  stencil(1,1,5,15,0,0,0); quad(0xff00a0ff,-.8,-.8,.8,.8,0,0); stencil(0,0,0,0,0,0,0);
  finish(); printf("pane2\n"); fflush(0);
  /* 3: drawn into the Z planes, then copied out */
  stensize(0); gconfig(); mmode(2); pane(3); zdraw(1); frontbuffer(0); cpack(0xff600060); clear(); quad(0xff00ff00,-.6,-.6,.6,.6,0,0); zdraw(0); frontbuffer(1); finish();
  lrectread(300,300,301,301,buf); printf("before copy %x\n",buf[0]);
  zsource(1); viewport(0,399,0,399); ortho(-.5,399.5,-.5,399.5,-1.,1.); rectcopy(200,200,399,399,200,200); lrectread(300,300,301,301,buf); printf("z planes %x\n",buf[0]); zsource(0); finish();
  lrectread(300,300,301,301,buf); printf("after copy %x\n",buf[0]); printf("done\n"); fflush(0); sleep(200); exit(0);
}

/* guest test: NURBS through IRIS GL */
typedef int I; typedef float F; typedef double D;
extern char **_environ;
I winopen(char*); void RGBmode(void),gconfig(void),clear(void),prefposition(I,I,I,I),noborder(void),foreground(void),finish(void),exit(I),ortho(F,F,F,F,F,F),cpack(unsigned),linewidth(I);
void bgncurve(void),endcurve(void),nurbscurve(I,D*,I,D*,I,I),bgnsurface(void),endsurface(void),nurbssurface(I,D*,I,D*,I,I,D*,I,I,I),setnurbsproperty(I,F);
void lmdef(I,I,I,F*),lmbind(I,I),mmode(I),loadmatrix(F*); void lmcolor(I); I sleep(I),printf(char*,...),qtest(void);
void color(I); I fflush(void*); void rot(F,char); void translate(F,F,F);
#define N_V3D 0x4c
#define N_P2D 0x8
#define N_V3DR 0x51
#define N_C4D 0xd0
#define N_V2DR 0x4d
static D kc[]={0,0,0,.25,.25,.5,.5,.75,.75,1,1,1};
static D k4[]={0,0,0,0,1,1,1,1};
static D circ[9*3],s=.70710678118654752;
static D arc[]={-90,-10,0, -40,60,0, 40,-60,0, 90,10,0}, acol[]={1,0,0,1, 0,1,0,1, 0,0,1,1, 1,1,0,1};
static D surf[16*3];
static D sw[64], sc[64], tr[]={.15,.15, .85,.15, .85,.85, .15,.85, .15,.15}, hole[]={.4,.4, .4,.6, .6,.6, .6,.4, .4,.4};
void bgntrim(void),endtrim(void),pwlcurve(I,D*,I,I);
static F nul[]={0,0};
static F id[]={1,0,0,0,0,1,0,0,0,0,1,0,0,0,0,1};
static F mat[]={3/*DIFFUSE*/,.8,.6,.3, 2/*AMBIENT*/,.2,.2,.2, 4/*SPECULAR*/,.6,.6,.6, 5/*SHININESS*/,20, 0};
void main_(I n,char**v){
  static I cx[]={1,1,0,-1,-1,-1,0,1,1}, cy[]={0,1,1,1,0,-1,-1,-1,0}; I i,j;
  prefposition(100,599,100,599); noborder(); foreground(); i=winopen("nurbs"); printf("win %d\n",i);
  RGBmode(); gconfig(); mmode(2); ortho(-100,100,-100,100,-100,100); loadmatrix(id); cpack(0); clear();
  setnurbsproperty(1/*N_PIXEL_TOLERANCE*/, 5.); 
  for(i=0;i<9;i++){D w=(i&1)?s:1; circ[i*3]=(cx[i]*30-55)*w; circ[i*3+1]=(cy[i]*30+55)*w; circ[i*3+2]=w;}
  cpack(0xffffff); bgncurve(); nurbscurve(12,kc,24,circ,3,N_V2DR); endcurve();
  bgncurve(); nurbscurve(8,k4,32,acol,4,N_C4D); nurbscurve(8,k4,24,arc,4,N_V3D); endcurve();
  finish(); printf("curves\n"); fflush(0);
  for(i=0;i<4;i++)for(j=0;j<4;j++){surf[(i*4+j)*3]=15+i*25; surf[(i*4+j)*3+1]=-90+j*25; surf[(i*4+j)*3+2]=(i==1||i==2)&&(j==1||j==2)?70:0;}
  for(i=0;i<16;i++){D w=1+(i%3)*.5; for(j=0;j<3;j++)sw[i*4+j]=surf[i*3+j]*w; sw[i*4+3]=w; sc[i*4]=(i&1); sc[i*4+1]=(i>>2)/3.; sc[i*4+2]=1-(i&3)/3.; sc[i*4+3]=1;}
  lmdef(0,1,0,mat); lmdef(100,1,1,nul); lmdef(200,1,1,nul); lmbind(1000,1); lmbind(1100,1); lmbind(1200,1); if(n>1)lmcolor(5);
  bgnsurface(); nurbssurface(8,k4,8,k4,128,32,sc,4,4,N_C4D); nurbssurface(8,k4,8,k4,128,32,sw,4,4,N_V3DR);
  bgntrim(); pwlcurve(5,tr,16,N_P2D); endtrim(); bgntrim(); pwlcurve(5,hole,16,N_P2D); endtrim(); endsurface();
  lmbind(1000,0); finish(); printf("surface\n"); fflush(0); sleep(120); exit(0);
}

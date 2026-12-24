// Simple-rounding test of 3- and 4-bit trellis experts (64 states): reads a q8s/q8s experts file (rotated weights,
// KL ~floor), rounds each expert and stores the values as q8s codes in OUT, so the existing kernels run them.
// usage: mix3 SRC OUT HOT BITS   HOT: 40 x 256 bytes, 1 = 4 bits for that expert, else 3; BITS: 3, 4 or 34, the ones
// to write in this run; OUT: absent, or the file of an earlier run (experts of the other size stay as they are)
// cc -O3 -march=native -fopenmp -o mix3 mix3.c -lm   (AVX-512)
#define _GNU_SOURCE
#include <stdint.h>
#include <immintrin.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/mman.h>
#include <sys/stat.h>
enum { L=40, E=256, R=1024, C=2048, G=128 };
#define GP (2097152ul)
#define GS (32768ul)
#define LB ((GP+GS+1048576ul+16384ul)*E)
static float lv16[16], lv32[32]; static int NL=32;
static void lloyd(float *l, int n){ // Gaussian Lloyd-Max
  for(int i=0;i<n;i++) l[i]=-3+6*(i+.5f)/n;
  for(int it=0;it<3000;it++){ double a[64]={0},b[64]={0};
    for(int k=-6000;k<=6000;k++){ double x=k*.001,p=exp(-x*x/2); int j=0; while(j<n-1&&x>(l[j]+l[j+1])/2) j++; a[j]+=p*x; b[j]+=p; }
    for(int i=0;i<n;i++) if(b[i]>0) l[i]=a[i]/b[i]; } }
static float q8log(float s){ return s>0?exp2f(roundf(log2f(s)*32)/32):0; } // an 8-bit log scale, 8 octaves
static float r16(float s){ return _cvtsh_ss(_cvtss_sh(s,0)); }
static __m512 nearest(__m512 z,const float*l,int n){ __m512 b=_mm512_set1_ps(l[0]),e=_mm512_abs_ps(_mm512_sub_ps(z,b));
  for(int i=1;i<n;i++){ __m512 q=_mm512_set1_ps(l[i]),d=_mm512_abs_ps(_mm512_sub_ps(z,q)); __mmask16 m=_mm512_cmp_ps_mask(d,e,_CMP_LT_OQ); b=_mm512_mask_mov_ps(b,m,q); e=_mm512_min_ps(e,d);} return b; }
static __m512 even(__m512 z){ __m512 h=_mm512_set1_ps(.5f); z=_mm512_min_ps(_mm512_max_ps(z,_mm512_set1_ps(-7.5f)),_mm512_set1_ps(7.5f)); // k-7.5
  return _mm512_min_ps(_mm512_sub_ps(_mm512_roundscale_ps(_mm512_add_ps(z,h),0),h),_mm512_set1_ps(7.5f)); }
static void grid(const float*w,float*o,int g,int ev,int s8){ // one group: scan the scale, least-squares refit, keep the best
  float ss=0; for(int i=0;i<g;i++) ss+=w[i]*w[i]; if(ss<=0){ memset(o,0,g*4); return; }
  float rms=sqrtf(ss/g), be=1e30f, bs=0, base=ev?.335f:1.f;
  for(int c=0;c<13;c++){ float s=rms*base*(.70f+.05f*c);
    for(int r=0;r<2;r++){ if(r){ float a=0,b=0; __m512 A=_mm512_setzero_ps(),B=A,is=_mm512_set1_ps(1/s); for(int i=0;i<g;i+=16){ __m512 x=_mm512_loadu_ps(w+i),z=_mm512_mul_ps(x,is),q=ev?even(z):nearest(z,lv16,16); A=_mm512_fmadd_ps(x,q,A); B=_mm512_fmadd_ps(q,q,B);} a=_mm512_reduce_add_ps(A); b=_mm512_reduce_add_ps(B); if(b<=0||a<=0) break; s=a/b; }
      float t=s8?q8log(s):r16(s); __m512 T=_mm512_set1_ps(t),I=_mm512_set1_ps(1/t),e=_mm512_setzero_ps();
      for(int i=0;i<g;i+=16){ __m512 x=_mm512_loadu_ps(w+i),z=_mm512_mul_ps(x,I),d=_mm512_fnmadd_ps(ev?even(z):nearest(z,lv16,16),T,x); e=_mm512_fmadd_ps(d,d,e);} float er=_mm512_reduce_add_ps(e); if(er<be){be=er;bs=t;} } }
  __m512 T=_mm512_set1_ps(bs),I=_mm512_set1_ps(1/bs); for(int i=0;i<g;i+=16){ __m512 z=_mm512_mul_ps(_mm512_loadu_ps(w+i),I); _mm512_storeu_ps(o+i,_mm512_mul_ps(ev?even(z):nearest(z,lv16,16),T)); } }
static int sub(int st,int m){ int k=m==8?2:0x16, h=m==8?2:5; return (2*(__builtin_popcount(st&k)&1)+((st>>h)&1))%4; }
static float sf[3]={.95f,1.f,1.05f};
static void tcq(const float*w,float*o,int m){ // 16 rows x 128 (row-major); 32 levels in 4 subsets; a scale per 64
   float be[16]; for(int i=0;i<16;i++) be[i]=1e30f;
  float x[128][16] __attribute__((aligned(64))),q[128][16] __attribute__((aligned(64))); for(int r=0;r<16;r++) for(int k=0;k<128;k++) x[k][r]=w[r*128+k];
  int S[64]; for(int s=0;s<m;s++) S[s]=sub(s,m);
  for(int f=0;f<3;f++){ float t[2][16] __attribute__((aligned(64)));
    for(int h=0;h<2;h++) for(int r=0;r<16;r++){ float a=1e-20f; for(int k=0;k<64;k++) a+=x[h*64+k][r]*x[h*64+k][r]; t[h][r]=q8log(sqrtf(a/64)*sf[f]); }
    __m512 cost[64],nx[64],val[128][4]; __mmask16 tb[128][64]; for(int s=0;s<m;s++) cost[s]=_mm512_setzero_ps();
    for(int k=0;k<128;k++){ __m512 X=_mm512_load_ps(x[k]),T=_mm512_load_ps(t[k/64]),d[4];
      for(int a=0;a<4;a++){ __m512 b=_mm512_setzero_ps(),e=_mm512_set1_ps(1e30f); for(int i=a;i<NL;i+=4){ __m512 v=_mm512_mul_ps(T,_mm512_set1_ps(lv32[i])),z=_mm512_sub_ps(X,v); z=_mm512_mul_ps(z,z); __mmask16 c=_mm512_cmp_ps_mask(z,e,_CMP_LT_OQ); b=_mm512_mask_mov_ps(b,c,v); e=_mm512_min_ps(e,z);} val[k][a]=b; d[a]=e; }
      for(int n=0;n<m;n++){ int p0=n>>1,p1=p0+m/2,b=(n&1)*2; __m512 c0=_mm512_add_ps(cost[p0],d[(S[p0]+b)&3]),c1=_mm512_add_ps(cost[p1],d[(S[p1]+b)&3]); tb[k][n]=_mm512_cmp_ps_mask(c1,c0,_CMP_LT_OQ); nx[n]=_mm512_min_ps(c0,c1);} memcpy(cost,nx,m*64); }
    float cs[64][16] __attribute__((aligned(64))); memcpy(cs,cost,m*64); for(int k=0;k<1;k++);
    for(int r=0;r<16;r++){ int s=0; for(int i=1;i<m;i++) if(cs[i][r]<cs[s][r]) s=i; if(cs[s][r]>=be[r]) continue; be[r]=cs[s][r];
      for(int k=127;k>=0;k--){ int p=(s>>1)+((tb[k][s]>>r&1)?m/2:0); q[k][r]=((float*)&val[k][(S[p]+(s&1)*2)&3])[r]; s=p; } } }
  for(int r=0;r<16;r++) for(int k=0;k<128;k++) o[r*128+k]=q[k][r]; }
static void train(int m){ // fit the 32 levels to the trellis's own choices on Gaussian data (Lloyd on the paths)
  enum{B=96}; static float w[B][2048],o[B][2048]; unsigned sd=1; for(int b=0;b<B;b++) for(int i=0;i<2048;i++){ float u=(rand_r(&sd)+1.f)/(RAND_MAX+2.f),v=rand_r(&sd)/(float)RAND_MAX; w[b][i]=sqrtf(-2*logf(u))*cosf(6.2831853f*v); }
  float keep[3]; memcpy(keep,sf,12); sf[0]=sf[1]=sf[2]=1; for(int i=0;i<NL;i++) lv32[i]*=.95f+.0f*i;
  for(int it=0;it<60;it++){ double a[32]={0},n[32]={0},er=0;
    #pragma omp parallel for reduction(+:a[:32],n[:32],er)
    for(int b=0;b<B;b++){ tcq(w[b],o[b],m); for(int g=0;g<32;g++){ float s=1e-20f; for(int k=0;k<64;k++) s+=w[b][g*64+k]*w[b][g*64+k]; s=q8log(sqrtf(s/64)); for(int k=0;k<64;k++){ float x=w[b][g*64+k]/s,y=o[b][g*64+k]/s; int j=0; for(int i=1;i<NL;i++) if(fabsf(y-lv32[i])<fabsf(y-lv32[j])) j=i; a[j]+=x; n[j]++; er+=(x-y)*(x-y); } } }
    if(it%59==0) fprintf(stderr,"trellis levels, pass %d: Gaussian error %.3fe-3\n",it,er/(B*2048)*1e3);
    for(int i=0;i<NL/2;i++){ double A=a[NL-1-i]-a[i],N=n[i]+n[NL-1-i]; if(N>0){ lv32[NL-1-i]=A/N; lv32[i]=-A/N; } } }
  memcpy(sf,keep,12); }

int main(int c,char**v){ // SRC OUT GATE UP DOWN [3-bit layers' list or all]: bits 3 or 4 (64-state trellis), 0 leaves the part as it is
  if(c<5) return 2; static unsigned char hot[L*E]; FILE*hf=fopen(v[3],"rb"); if(!hf||fread(hot,1,L*E,hf)!=L*E) return 9; long nw[3]={0}; static float T3[32],T4[32]; NL=16; lloyd(lv32,16); train(64); memcpy(T3,lv32,128); NL=32; lloyd(lv32,32); train(64); memcpy(T4,lv32,128);
  size_t N=4096+LB*L; struct stat st; int a=open(v[1],O_RDONLY),b=open(v[2],O_RDWR|O_CREAT,0644); fstat(b,&st); if((size_t)st.st_size!=N){ if(ftruncate(b,N)) return 4; char h[4096]; if(pread(a,h,4096,0)!=4096||pwrite(b,h,4096,0)!=4096) return 5; }
  double num[3]={0},den[3]={0};
  for(int pass=3;pass<=4;pass++){ if(!strchr(v[4],'0'+pass)) continue; NL=pass==3?16:32; memcpy(lv32,pass==3?T3:T4,128);
   for(int part=0;part<3;part++) for(int l=0;l<L;l++){ int dn=part==2; size_t P=dn?1048576ul:GP,Q=dn?16384ul:GS,at=4096+LB*l+(dn?(GP+GS)*E:0),len=(P+Q)*E; int R0=part==1?64:0,R1=dn?256:R0+64,NG=dn?4:16;
    uint8_t*s=malloc(len),*d=malloc(len); for(size_t k=0;k<len;){ ssize_t n=pread(a,s+k,len-k,at+k); if(n<=0) return 6; k+=n; } for(size_t k=0;k<len;){ ssize_t n=pread(b,d+k,len-k,at+k); if(n<=0) return 6; k+=n; }
    double nu=0,de=0;
    #pragma omp parallel for schedule(dynamic) reduction(+:nu,de)
    for(int e=0;e<E;e++) if(hot[l*E+e]==(pass==4)) for(int rt=R0;rt<R1;rt+=2) for(int gi=0;gi<NG;gi++){ float w[2048] __attribute__((aligned(64))),o[2048] __attribute__((aligned(64)));
      for(int r=0;r<16;r++){ size_t ti=(rt+r/8)*NG+gi; const uint8_t*p=s+e*P+ti*1024; float sc=_cvtsh_ss(((uint16_t*)(s+E*P+e*Q))[ti*8+r%8]); for(int k=0;k<128;k++){ int q=(k>>3)*32+(r%8)*4+((k&7)>>1),h=(k&1)*4; w[r*128+k]=sc*(((p[q]>>h)&15)+16*((p[512+q]>>h)&15)-127.5f); } }
      tcq(w,o,64);
      for(int r=0;r<16;r++){ size_t ti=(rt+r/8)*NG+gi; uint8_t*p=d+e*P+ti*1024; if(r%8==0) memset(p,0,1024); float mx=0; for(int k=0;k<128;k++) mx=fmaxf(mx,fabsf(o[r*128+k])); uint16_t h16=_cvtss_sh(mx/127.5f,0); ((uint16_t*)(d+E*P+e*Q))[ti*8+r%8]=h16; float sc=_cvtsh_ss(h16),is=sc>0?1/sc:0;
        for(int k=0;k<128;k++){ int x=(int)lrintf(o[r*128+k]*is+127.5f); x=x<0?0:x>255?255:x; int q=(k>>3)*32+(r%8)*4+((k&7)>>1),h=(k&1)*4; p[q]|=(x&15)<<h; p[512+q]|=(x>>4)<<h; float z=sc*(x-127.5f)-w[r*128+k]; nu+=z*z; de+=w[r*128+k]*w[r*128+k]; } } }
    for(size_t k=0;k<len;){ ssize_t n=pwrite(b,d+k,len-k,at+k); if(n<=0) return 7; k+=n; } num[part]+=nu; den[part]+=de; free(s); free(d); } }
  for(int p=0;p<3;p++) printf("%s err %.2fe-3; ",p==0?"gate":p==1?"up":"down",num[p]/den[p]*1e3); puts(""); return 0; }

/* stdec - tiny static AES-256-CBC file encrypt/decrypt (PKCS7, SHA256 KDF)
 * usage: stdec e|d <password> <in> <out>
 * key = SHA256(password); iv = first 16 bytes of SHA256(password "|iv")
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

/* ---------- SHA-256 ---------- */
typedef struct { uint32_t s[8]; uint64_t len; uint8_t buf[64]; size_t n; } SHA;
static uint32_t rr(uint32_t x,int n){return (x>>n)|(x<<(32-n));}
static const uint32_t K[64]={
0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2};
static void sha_blk(SHA*c,const uint8_t*p){
  uint32_t w[64],a,b,cc,d,e,f,g,h,t1,t2;int i;
  for(i=0;i<16;i++)w[i]=(p[i*4]<<24)|(p[i*4+1]<<16)|(p[i*4+2]<<8)|p[i*4+3];
  for(i=16;i<64;i++){uint32_t s0=rr(w[i-15],7)^rr(w[i-15],18)^(w[i-15]>>3),s1=rr(w[i-2],17)^rr(w[i-2],19)^(w[i-2]>>10);w[i]=w[i-16]+s0+w[i-7]+s1;}
  a=c->s[0];b=c->s[1];cc=c->s[2];d=c->s[3];e=c->s[4];f=c->s[5];g=c->s[6];h=c->s[7];
  for(i=0;i<64;i++){
    uint32_t S1=rr(e,6)^rr(e,11)^rr(e,25),ch=(e&f)^((~e)&g),S0=rr(a,2)^rr(a,13)^rr(a,22),mj=(a&b)^(a&cc)^(b&cc);
    t1=h+S1+ch+K[i]+w[i];t2=S0+mj;h=g;g=f;f=e;e=d+t1;d=cc;cc=b;b=a;a=t1+t2;}
  c->s[0]+=a;c->s[1]+=b;c->s[2]+=cc;c->s[3]+=d;c->s[4]+=e;c->s[5]+=f;c->s[6]+=g;c->s[7]+=h;}
static void sha_init(SHA*c){static const uint32_t I[8]={0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19};memcpy(c->s,I,32);c->len=0;c->n=0;}
static void sha_up(SHA*c,const uint8_t*d,size_t l){c->len+=l;while(l){size_t t=64-c->n;if(t>l)t=l;memcpy(c->buf+c->n,d,t);c->n+=t;d+=t;l-=t;if(c->n==64){sha_blk(c,c->buf);c->n=0;}}}
static void sha_fin(SHA*c,uint8_t out[32]){uint64_t b=c->len*8;uint8_t pad=0x80,z=0;int i;sha_up(c,&pad,1);while(c->n!=56)sha_up(c,&z,1);uint8_t lb[8];for(i=0;i<8;i++)lb[i]=(uint8_t)(b>>(56-8*i));sha_up(c,lb,8);for(i=0;i<8;i++){out[i*4]=c->s[i]>>24;out[i*4+1]=c->s[i]>>16;out[i*4+2]=c->s[i]>>8;out[i*4+3]=c->s[i];}}
static void sha256(const uint8_t*d,size_t l,uint8_t o[32]){SHA c;sha_init(&c);sha_up(&c,d,l);sha_fin(&c,o);}

/* ---------- AES-256 ---------- */
static const uint8_t S[256]={
0x63,0x7c,0x77,0x7b,0xf2,0x6b,0x6f,0xc5,0x30,0x01,0x67,0x2b,0xfe,0xd7,0xab,0x76,
0xca,0x82,0xc9,0x7d,0xfa,0x59,0x47,0xf0,0xad,0xd4,0xa2,0xaf,0x9c,0xa4,0x72,0xc0,
0xb7,0xfd,0x93,0x26,0x36,0x3f,0xf7,0xcc,0x34,0xa5,0xe5,0xf1,0x71,0xd8,0x31,0x15,
0x04,0xc7,0x23,0xc3,0x18,0x96,0x05,0x9a,0x07,0x12,0x80,0xe2,0xeb,0x27,0xb2,0x75,
0x09,0x83,0x2c,0x1a,0x1b,0x6e,0x5a,0xa0,0x52,0x3b,0xd6,0xb3,0x29,0xe3,0x2f,0x84,
0x53,0xd1,0x00,0xed,0x20,0xfc,0xb1,0x5b,0x6a,0xcb,0xbe,0x39,0x4a,0x4c,0x58,0xcf,
0xd0,0xef,0xaa,0xfb,0x43,0x4d,0x33,0x85,0x45,0xf9,0x02,0x7f,0x50,0x3c,0x9f,0xa8,
0x51,0xa3,0x40,0x8f,0x92,0x9d,0x38,0xf5,0xbc,0xb6,0xda,0x21,0x10,0xff,0xf3,0xd2,
0xcd,0x0c,0x13,0xec,0x5f,0x97,0x44,0x17,0xc4,0xa7,0x7e,0x3d,0x64,0x5d,0x19,0x73,
0x60,0x81,0x4f,0xdc,0x22,0x2a,0x90,0x88,0x46,0xee,0xb8,0x14,0xde,0x5e,0x0b,0xdb,
0xe0,0x32,0x3a,0x0a,0x49,0x06,0x24,0x5c,0xc2,0xd3,0xac,0x62,0x91,0x95,0xe4,0x79,
0xe7,0xc8,0x37,0x6d,0x8d,0xd5,0x4e,0xa9,0x6c,0x56,0xf4,0xea,0x65,0x7a,0xae,0x08,
0xba,0x78,0x25,0x2e,0x1c,0xa6,0xb4,0xc6,0xe8,0xdd,0x74,0x1f,0x4b,0xbd,0x8b,0x8a,
0x70,0x3e,0xb5,0x66,0x48,0x03,0xf6,0x0e,0x61,0x35,0x57,0xb9,0x86,0xc1,0x1d,0x9e,
0xe1,0xf8,0x98,0x11,0x69,0xd9,0x8e,0x94,0x9b,0x1e,0x87,0xe9,0xce,0x55,0x28,0xdf,
0x8c,0xa1,0x89,0x0d,0xbf,0xe6,0x42,0x68,0x41,0x99,0x2d,0x0f,0xb0,0x54,0xbb,0x16};
static uint8_t IS[256];
static uint8_t xt(uint8_t x){return (x<<1)^((x&0x80)?0x1b:0);}
static uint8_t mul(uint8_t a,uint8_t b){uint8_t r=0;while(b){if(b&1)r^=a;a=xt(a);b>>=1;}return r;}
static void keyexp(const uint8_t k[32],uint8_t rk[240]){
  int i,j;uint8_t t[4],rc=1;memcpy(rk,k,32);
  for(i=32;i<240;i+=4){
    memcpy(t,rk+i-4,4);
    if(i%32==0){uint8_t tmp=t[0];t[0]=S[t[1]]^rc;t[1]=S[t[2]];t[2]=S[t[3]];t[3]=S[tmp];rc=xt(rc);}
    else if(i%32==16){for(j=0;j<4;j++)t[j]=S[t[j]];}
    for(j=0;j<4;j++)rk[i+j]=rk[i-32+j]^t[j];}}
static void addrk(uint8_t s[16],const uint8_t*rk){int i;for(i=0;i<16;i++)s[i]^=rk[i];}
static void subb(uint8_t s[16],const uint8_t*box){int i;for(i=0;i<16;i++)s[i]=box[s[i]];}
static void shift(uint8_t s[16],int inv){
  uint8_t t;int r,c;
  for(r=1;r<4;r++){
    uint8_t row[4];for(c=0;c<4;c++)row[c]=s[r+4*c];
    for(c=0;c<4;c++){int src=inv?(c-r+4)%4:(c+r)%4;s[r+4*c]=row[src];}}}
static void mix(uint8_t s[16],int inv){
  int c;for(c=0;c<4;c++){uint8_t*a=s+4*c,a0=a[0],a1=a[1],a2=a[2],a3=a[3];
  if(!inv){a[0]=xt(a0)^xt(a1)^a1^a2^a3;a[1]=a0^xt(a1)^xt(a2)^a2^a3;a[2]=a0^a1^xt(a2)^xt(a3)^a3;a[3]=xt(a0)^a0^a1^a2^xt(a3);}
  else{a[0]=mul(a0,14)^mul(a1,11)^mul(a2,13)^mul(a3,9);a[1]=mul(a0,9)^mul(a1,14)^mul(a2,11)^mul(a3,13);a[2]=mul(a0,13)^mul(a1,9)^mul(a2,14)^mul(a3,11);a[3]=mul(a0,11)^mul(a1,13)^mul(a2,9)^mul(a3,14);}}}
static void aes_enc(const uint8_t rk[240],uint8_t b[16]){
  int r;addrk(b,rk);
  for(r=1;r<14;r++){subb(b,S);shift(b,0);mix(b,0);addrk(b,rk+16*r);}
  subb(b,S);shift(b,0);addrk(b,rk+224);}
static void aes_dec(const uint8_t rk[240],uint8_t b[16]){
  int r;addrk(b,rk+224);
  for(r=13;r>=1;r--){shift(b,1);subb(b,IS);addrk(b,rk+16*r);mix(b,1);}
  shift(b,1);subb(b,IS);addrk(b,rk);}

int main(int argc,char**argv){
  if(argc!=5||(argv[1][0]!='e'&&argv[1][0]!='d')){fprintf(stderr,"usage: stdec e|d <password> <in> <out>\n");return 2;}
  int enc=argv[1][0]=='e',i;
  for(i=0;i<256;i++)IS[S[i]]=i;
  uint8_t key[32],iv[16],iv0[16],rk[240];
  sha256((const uint8_t*)argv[2],strlen(argv[2]),key);
  size_t pl=strlen(argv[2]);uint8_t*tmp=malloc(pl+4);memcpy(tmp,argv[2],pl);memcpy(tmp+pl,"|iv",3);
  uint8_t ih[32];sha256(tmp,pl+3,ih);memcpy(iv,ih,16);memcpy(iv0,ih,16);free(tmp);
  keyexp(key,rk);
  FILE*fi=fopen(argv[3],"rb");if(!fi){perror("in");return 1;}
  FILE*fo=fopen(argv[4],"wb");if(!fo){perror("out");fclose(fi);return 1;}
  int ret=0;
  if(enc){
    uint8_t b[16];size_t n;
    for(;;){n=fread(b,1,16,fi);
      if(n<16){uint8_t pad=16-(uint8_t)n;memset(b+n,pad,16-n);
        for(i=0;i<16;i++)b[i]^=iv[i];aes_enc(rk,b);memcpy(iv,b,16);fwrite(b,1,16,fo);break;}
      for(i=0;i<16;i++)b[i]^=iv[i];aes_enc(rk,b);memcpy(iv,b,16);fwrite(b,1,16,fo);}
  }else{
    uint8_t b[16],cb[16],prev[16],last[16];int have_last=0;size_t n;memcpy(prev,iv0,16);
    for(;;){n=fread(b,1,16,fi);
      if(n!=16){if(n!=0){fprintf(stderr,"bad ciphertext len\n");ret=1;}break;}
      memcpy(cb,b,16);
      if(have_last){uint8_t out[16];aes_dec(rk,b);for(i=0;i<16;i++)out[i]=b[i]^prev[i];fwrite(last,1,16,fo);memcpy(last,out,16);}
      else{aes_dec(rk,b);for(i=0;i<16;i++)last[i]=b[i]^prev[i];have_last=1;}
      memcpy(prev,cb,16);}
    if(have_last&&!ret){uint8_t pad=last[15];
      if(pad<1||pad>16){fprintf(stderr,"bad padding (wrong password?)\n");ret=1;}
      else{for(i=0;i<pad;i++)if(last[15-i]!=pad){fprintf(stderr,"bad padding\n");ret=1;break;}
        if(!ret)fwrite(last,1,16-pad,fo);}}
    else if(!have_last&&!ret){fprintf(stderr,"empty ciphertext\n");ret=1;}
  }
  fclose(fi);fclose(fo);return ret;
}
/* L4 AT modem replacement — simulated telephony for redroid cloud phone.
 * Pure C, bionic, no AIDL. Listens on 127.0.0.1:<port>, speaks AT.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <errno.h>
#include <ctype.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <sys/system_properties.h>

static char P_IMEI[64]="353328050000003", P_IMSI[64]="460001234500003";
static char P_ICCID[64]="89860012345678900003", P_MSISDN[32]="13800000003";
static char P_OP_LONG[64]="CHINA MOBILE", P_OP_SHORT[32]="CMCC", P_OP_NUM[16]="46000";
static int P_RSSI=24;

static void prop(const char*key,char*dst,size_t n,const char*def){
    int l=__system_property_get(key,dst);
    if(l<=0){ strncpy(dst,def,n-1); dst[n-1]=0; }
}
static void load_props(void){
    char profile[32];
    prop("persist.l4.modem.profile",profile,sizeof profile,"sim");
    const char *pfx = (!strcmp(profile,"esim")) ? "persist.l4.esim." : "persist.l4.modem.";
    char key[128];
    #define P(K,DST,D) do{ snprintf(key,sizeof key,"%s%s",pfx,K); prop(key,DST,sizeof(DST),D); }while(0)
    P("imei",P_IMEI,"353328050000003");
    P("imsi",P_IMSI,"460001234500003");
    P("iccid",P_ICCID,"89860012345678900003");
    P("msisdn",P_MSISDN,"13800000003");
    P("op_long",P_OP_LONG,"CHINA MOBILE");
    P("op_short",P_OP_SHORT,"CMCC");
    P("op_num",P_OP_NUM,"46000");
    #undef P
    char r[16]; prop("persist.l4.modem.rssi",r,sizeof r,"24"); P_RSSI=atoi(r);
    /* eSIM profile: iccid/imsi/msisdn 走 esim.*，其余回退 modem.* */
    if(!strcmp(profile,"esim")){
        if(P_IMEI[0]==0) strcpy(P_IMEI,"353328050000003");
    }
}
/* reverse nibble pairs: 898600... -> 986800... (SIM BCD convention) */
static void swap_nibbles(const char*in,char*out){
    size_t n=strlen(in); size_t i;
    for(i=0;i+1<n;i+=2){ out[i]=in[i+1]; out[i+1]=in[i]; }
    if(i<n) out[i]=in[i];
    out[n]=0;
}
static void trim(char*s){ size_t n=strlen(s); while(n&&(s[n-1]=='\r'||s[n-1]=='\n')) s[--n]=0; }

/* handle one AT line, write reply to fd. Return 1 if handled */
static void at_line(int fd,char*line){
    trim(line);
    char up[256]; size_t i; for(i=0;i<strlen(line)&&i<sizeof up-1;i++) up[i]=toupper((unsigned char)line[i]); up[i]=0;
    char out[512];
    if(strstr(up,"ATI")==up){
        snprintf(out,sizeof out,"\r\nL4 Virtual Modem\r\n\r\nOK\r\n");
    } else if(!strcmp(up,"AT")||!strcmp(up,"ATE0Q0V1")||strstr(up,"ATE0Q0V1")){
        snprintf(out,sizeof out,"\r\nOK\r\n");
    } else if(strstr(up,"+CGSN")){
        snprintf(out,sizeof out,"\r\n%s\r\n\r\nOK\r\n",P_IMEI);
    } else if(strstr(up,"+CIMI")){
        snprintf(out,sizeof out,"\r\n%s\r\n\r\nOK\r\n",P_IMSI);
    } else if(strstr(up,"+CNUM")){
        /* +CNUM: "name","number",type */
        snprintf(out,sizeof out,"\r\n+CNUM: \"%s\",\"%s\",129\r\n\r\nOK\r\n","Subscriber",P_MSISDN);
    } else if(strstr(up,"+CCID")){
        snprintf(out,sizeof out,"\r\n+CCID: %s\r\n\r\nOK\r\n",P_ICCID);
    } else if(strstr(up,"+CPIN?")){
        snprintf(out,sizeof out,"\r\n+CPIN: READY\r\n\r\nOK\r\n");
    } else if(strstr(up,"+CPIN=")){
        snprintf(out,sizeof out,"\r\nOK\r\n");
    } else if(strstr(up,"+COPS=3,0") && strstr(up,"+COPS=3,1")){
        /* composite query: reference-ril expects long/short/numeric lines */
        snprintf(out,sizeof out,"\r\n+COPS: 0,0,\"%s\",0\r\n\r\n+COPS: 0,1,\"%s\",0\r\n\r\n+COPS: 0,2,\"%s\",0\r\n\r\nOK\r\n",
                 P_OP_LONG,P_OP_SHORT,P_OP_NUM);
    } else if(strstr(up,"+COPS?")){
        snprintf(out,sizeof out,"\r\n+COPS: 0,0,\"%s\",0\r\n\r\nOK\r\n",P_OP_LONG);
    } else if(strstr(up,"+CSQ")){
        int dbm=-113+2*P_RSSI;
        snprintf(out,sizeof out,"\r\n+CSQ: %d,0,99,99,99,99,99,99,99,99,99,99\r\n\r\nOK\r\n",P_RSSI);
        (void)dbm;
    } else if(strstr(up,"+CREG?")){
        snprintf(out,sizeof out,"\r\n+CREG: 2,1,\"1234\",\"00005678\",0\r\n\r\nOK\r\n");
    } else if(strstr(up,"+CGREG?")){
        snprintf(out,sizeof out,"\r\n+CGREG: 1,1,\"1234\",\"00005678\",0\r\n\r\nOK\r\n");
    } else if(strstr(up,"+CFUN?")){
        snprintf(out,sizeof out,"\r\n+CFUN: 1\r\n\r\nOK\r\n");
    } else if(strstr(up,"+CRSM")){
        /* CRSM=176,12258,... -> EF_ICCID (fileid 12258=0x2FE2).
         * reference-ril reads ICCID via command 176 (READ BINARY). */
        if(strstr(up,"176,12258")||strstr(up,"176,28418")){
            char sw[64]; swap_nibbles(P_ICCID,sw);
            snprintf(out,sizeof out,"\r\n+CRSM: 144,0,\"%s\"\r\n\r\nOK\r\n",sw);
        } else if(strstr(up,"192,28418")||strstr(up,"176,28419")){
            snprintf(out,sizeof out,"\r\n+CRSM: 144,0,\"%s\"\r\n\r\nOK\r\n",P_ICCID);
        } else {
            snprintf(out,sizeof out,"\r\n+CRSM: 144,0\r\n\r\nOK\r\n");
        }
    } else if(strstr(up,"+CGMI")){
        snprintf(out,sizeof out,"\r\nredroid\r\n\r\nOK\r\n");
    } else if(strstr(up,"+CGMM")){
        snprintf(out,sizeof out,"\r\n%s\r\n\r\nOK\r\n",P_OP_SHORT);
    } else {
        snprintf(out,sizeof out,"\r\nOK\r\n");
    }
    write(fd,out,strlen(out));
}

int main(int argc,char**argv){
    int port=argc>1?atoi(argv[1]):8901;
    load_props();
    int s=socket(AF_INET,SOCK_STREAM,0);
    int one=1; setsockopt(s,SOL_SOCKET,SO_REUSEADDR,&one,sizeof one);
    struct sockaddr_in a; memset(&a,0,sizeof a);
    a.sin_family=AF_INET; a.sin_port=htons(port); a.sin_addr.s_addr=htonl(INADDR_LOOPBACK);
    if(bind(s,(struct sockaddr*)&a,sizeof a)<0){ perror("bind"); return 1; }
    listen(s,4);
    for(;;){
        int c=accept(s,0,0); if(c<0) continue;
        char buf[1024]; size_t bl=0;
        for(;;){
            ssize_t n=recv(c,buf+bl,sizeof buf-bl-1,0);
            if(n<=0) break;
            bl+=n; buf[bl]=0;
            /* parse lines: rild sends AT<cmd>\r or AT<cmd> then separate \r */
            char*p=buf; size_t left=bl;
            while(left){
                char*cr=memchr(p,'\r',left);
                if(!cr){ memmove(buf,p,left); bl=left; buf[bl]=0; break; }
                size_t len=cr-p;
                if(len==0){ p=cr+1; left--; continue; }
                char line[256]; size_t k=len<255?len:255; memcpy(line,p,k); line[k]=0;
                if(line[0]=='\n') memmove(line,line+1,strlen(line));
                if(strlen(line)) at_line(c,line);
                p=cr+1; left-=len+1;
            }
            if(p==buf+bl){ bl=0; }
            else if(p>buf){ memmove(buf,p,left); bl=left; buf[bl]=0; }
        }
        close(c);
    }
}

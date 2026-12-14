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

/* ---- SIM file system emulation -------------------------------------------
 * reference-ril turns RIL_REQUEST_SIM_IO into AT+CRSM=<cmd>,<fileid>,p1,p2,p3
 * where cmd 192 (0xC0) = GET RESPONSE (read EF meta), 176 (0xB0) = READ BINARY,
 * 178 (0xB2) = READ RECORD.
 *
 * CRITICAL: IccFileHandler.handleMessage(EVENT_GET_BINARY_SIZE_DONE) parses the
 * GET RESPONSE payload at FIXED byte offsets, not BER-TLV:
 *   data[6]        must == TYPE_EF (4)
 *   data[13]       must == EF_TYPE_TRANSPARENT (0) or LINEAR_FIXED (3)
 *   size = data[2]<<8 | data[3]
 * Cuttlefish's iccprofile BER-TLVs (62 17 82 02 ...) FAIL these checks
 * (data[6]=0x83) -> IccFileTypeMismatch -> no READ BINARY ever issued ->
 * IccRecords stays empty -> subId=-1. So we emit the classic 15-byte
 * TS 51.011 EF descriptor the framework actually expects.
 */
struct sim_ef { int id; const char *get_resp; const char *read_bin; };
/* get_resp: 15-byte classic descriptor hex after "144,0,".
 * read_bin: payload for READ BINARY/RECORD; NULL => 106,130 (not found). */
static const struct sim_ef SIM_EFS[] = {
    /* EF_ICCID: size 10 transparent; READ value generated from persist.l4.* */
    { 0x2FE2, "0000000A0000040000002FE2000000", NULL },
    /* EF_IMSI: size 9 transparent (CIMI is the read source, but size probe must pass) */
    { 0x6F07, "000000090000040000006F07000000", NULL },
    /* EF_PL (language) size 4 transparent */
    { 0x2F05, "000000040000040000002F05000000", "FFFFFFFF" },
    /* EF_DIR size 192 transparent */
    { 0x2F00, "000000C00000040000002F00000000", NULL },
    /* EF_AD size 4 transparent */
    { 0x6FAD, "000000040000040000006FAD000000", "00000003" },
    /* EF_FPLMN size 30 transparent */
    { 0x6F7B, "0000001E0000040000006F7B000000",
              "64F00064F02064F04064F07064F080FFFFFFFFFFFFFFFFFFFFFFFFFFFFFF" },
    /* EF_MSISDN 6F40: linear-fixed, READ RECORD generated dynamically */
    { 0x6F40, "000000380000040000006F40000300", NULL },
    /* EF_MBI 6FC9 / EF_MWIS 6FCA: linear fixed */
    { 0x6FC9, "000000050000040000006FC9000300", "0100000000" },
    { 0x6FCA, "000000050000040000006FCA000300", "0000000000" },
    /* EF_MBDN 6FC7 */
    { 0x6FC7, "0000003E0000040000006FC7000300", NULL },
    /* EF_FDN 6F3B */
    { 0x6F3B, "000001180000040000006F3B000300", NULL },
};
static const struct sim_ef* find_ef(int id){
    size_t i; for(i=0;i<sizeof(SIM_EFS)/sizeof(SIM_EFS[0]);i++)
        if(SIM_EFS[i].id==id) return &SIM_EFS[i];
    return NULL;
}
/* digits -> swapped BCD hex: "890124027..." -> "09214020..."; pad odd with F */
static void digits_to_bcd(const char*digits,char*out){
    size_t n=strlen(digits),i,j=0;
    for(i=0;i+1<n;i+=2){ out[j++]=digits[i+1]; out[j++]=digits[i]; }
    if(i<n){ out[j++]=digits[i]; out[j++]='F'; }
    out[j]=0;
}
/* EF_MSISDN is read as an ADN record (AdnRecordLoader.loadFromEF):
 *   [0..13]  alpha tag, FF = empty
 *   [14]     number length (digits only)
 *   [15]     TON/NPI, 0x91 = international
 *   [16..]   swapped BCD digits, F-padded
 * Cuttlefish reference: FF*14 + 0791 + 5155214365F7 + FF pad (28 bytes).
 * Without the 14-byte alpha-tag prefix AdnRecord parse fails ->
 * "Invalid or missing EF[MSISDN]" -> getLine1Number() returns "----". */
static void msisdn_record(const char*num,char*out){
    char bcd[64]; size_t have,want; int ndigits;
    /* strip leading '+' */
    const char *digits = (num[0]=='+') ? num+1 : num;
    ndigits = (int)strlen(digits);
    digits_to_bcd(digits,bcd);
    snprintf(out,512,"%s%02X91%s",
             "FFFFFFFFFFFFFFFFFFFFFFFFFFFF",  /* 14 bytes empty alpha tag */
             ndigits & 0xff, bcd);
    have=strlen(out); want=56;                 /* 28-byte EF_MSISDN record */
    while(have<want){ out[have++]='F'; }
    out[want]=0;
}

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
        /* Parse AT+CRSM=<cmd>,<fileid>,p1,p2,p3[,data] */
        int cmd=-1, fid=-1;
        const char *p=strstr(up,"+CRSM");
        if(p){ p+=5; if(*p=='=') p++;
               if(sscanf(p,"%d,%d",&cmd,&fid)!=2){ cmd=-1; fid=-1; } }
        const struct sim_ef *ef=find_ef(fid);
        if(cmd==192){ /* GET RESPONSE: return EF meta TLV */
            if(ef && ef->get_resp && ef->get_resp[0])
                snprintf(out,sizeof out,"\r\n+CRSM: 144,0,%s\r\n\r\nOK\r\n",ef->get_resp);
            else
                snprintf(out,sizeof out,"\r\n+CRSM: 106,130\r\n\r\nOK\r\n");
        } else if(cmd==176 || cmd==178){ /* READ BINARY / READ RECORD */
            if(fid==0x2FE2){ /* EF_ICCID body: swapped BCD */
                char bcd[64]; digits_to_bcd(P_ICCID,bcd);
                snprintf(out,sizeof out,"\r\n+CRSM: 144,0,\"%s\"\r\n\r\nOK\r\n",bcd);
            } else if(fid==0x6F40){ /* EF_MSISDN record */
                char rec[512]; msisdn_record(P_MSISDN,rec);
                snprintf(out,sizeof out,"\r\n+CRSM: 144,0,\"%s\"\r\n\r\nOK\r\n",rec);
            } else if(ef && ef->read_bin && ef->read_bin[0]){
                snprintf(out,sizeof out,"\r\n+CRSM: 144,0,\"%s\"\r\n\r\nOK\r\n",ef->read_bin);
            } else {
                snprintf(out,sizeof out,"\r\n+CRSM: 106,130\r\n\r\nOK\r\n");
            }
        } else { /* UPDATE_BINARY / STATUS / unknown: generic success */
            snprintf(out,sizeof out,"\r\n+CRSM: 144,0\r\n\r\nOK\r\n");
        }
    } else if(strstr(up,"+CICCID")){
        char bcd[64]; digits_to_bcd(P_ICCID,bcd);
        snprintf(out,sizeof out,"\r\n+CICCID: %s\r\n\r\nOK\r\n",bcd);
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

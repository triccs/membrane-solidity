"""Pure Java17 class-file/API readback for the one reviewed loopback helper."""
import struct
OUTER='KeeperBindingLoopbackServer'; INNER=OUTER+'$1'; RPC='at/forsyte/apalache/shai/v1/RpcServer'
def need(ok,msg):
    if not ok:raise ValueError(msg)
def parse(raw):
    try:return _parse(raw)
    except (IndexError,KeyError,struct.error,UnicodeDecodeError) as exc:raise ValueError('malformed/truncated class file') from exc
def _parse(b):
    need(type(b) is bytes and len(b)<=2*1024**2 and b[:4]==b'\xca\xfe\xba\xbe','class magic/size')
    u2=lambda p:struct.unpack_from('>H',b,p)[0];u4=lambda p:struct.unpack_from('>I',b,p)[0]
    cp=[None]*u2(8);p=10;i=1
    while i<len(cp):
        tag=b[p];p+=1
        if tag==1:n=u2(p);p+=2;cp[i]=('utf',b[p:p+n].decode('utf8'));p+=n
        elif tag==3:cp[i]=('int',struct.unpack_from('>i',b,p)[0]);p+=4
        elif tag==4:cp[i]=('float',);p+=4
        elif tag in (5,6):cp[i]=('wide',);p+=8;i+=1
        elif tag in (7,8,16,19,20):cp[i]=(tag,u2(p));p+=2
        elif tag in (9,10,11,12,17,18):cp[i]=(tag,u2(p),u2(p+2));p+=4
        elif tag==15:cp[i]=(tag,b[p],u2(p+1));p+=3
        else:raise ValueError('unsupported constant-pool tag')
        i+=1
    def value(i):
        x=cp[i];need(x is not None,'empty constant reference')
        if x[0] in ('utf','int'):return x[1]
        if x[0] in (7,8,16,19,20):return value(x[1])
        if x[0] in (9,10,11):
            name,desc=value(x[2]);return (value(x[1]),name,desc)
        if x[0]==12:return(value(x[1]),value(x[2]))
        return x
    access,name,supername=u2(p),value(u2(p+2)),value(u2(p+4));p+=6
    n=u2(p);p+=2;interfaces=[value(u2(p+2*j)) for j in range(n)];p+=2*n
    def attrs(p):
        result=[];n=u2(p);p+=2
        for _ in range(n):key=value(u2(p));length=u4(p+2);p+=6;need(p+length<=len(b),'attribute beyond file');result.append((key,p,length));p+=length
        return result,p
    def members(p,methods):
        result=[];n=u2(p);p+=2
        for _ in range(n):
            item={'access':u2(p),'name':value(u2(p+2)),'desc':value(u2(p+4))};p+=6;aa,p=attrs(p)
            if methods:
                codes=[a for a in aa if a[0]=='Code'];need(len(codes)<=1,'duplicate Code')
                item['instructions']=instructions(b[codes[0][1]+8:codes[0][1]+8+u4(codes[0][1]+4)],value) if codes else []
            result.append(item)
        return result,p
    fields,p=members(p,False);methods,p=members(p,True);aa,p=attrs(p);need(p==len(b),'trailing class bytes')
    source=[value(u2(pos)) for key,pos,length in aa if key=='SourceFile' and length==2]
    references=[value(i) for i,x in enumerate(cp) if x is not None and x[0] in (9,10,11)]
    return dict(name=name,super=supername,major=u2(6),minor=u2(4),access=access,interfaces=interfaces,fields=fields,methods=methods,source=source,references=references)
def instructions(code,value):
    lengths={}
    for op in [0x10,0x12,*range(0x15,0x1a),*range(0x36,0x3b),0xa9,0xbc]:lengths[op]=2
    for op in [0x11,0x13,0x14,0x84,*range(0x99,0xa9),*range(0xb2,0xb9),0xbb,0xbd,0xc0,0xc1,0xc6,0xc7]:lengths[op]=3
    lengths.update({0xb9:5,0xba:5,0xc5:4,0xc8:5,0xc9:5});out=[];p=0
    while p<len(code):
        op=code[p];n=lengths.get(op,1);arg=None
        need(op not in (0xaa,0xab,0xc4,0xba),'unexpected switch/wide/invokedynamic in tiny helper')
        need(p+n<=len(code),'truncated instruction')
        if op==0x10:arg=struct.unpack('>b',code[p+1:p+2])[0]
        elif op==0x11:arg=struct.unpack('>h',code[p+1:p+3])[0]
        elif op==0x12:arg=value(code[p+1])
        elif op in (0x13,0x14,*range(0xb2,0xba),0xbb,0xbd,0xc0,0xc1):arg=value(int.from_bytes(code[p+1:p+3],'big'))
        elif op==0xbc:arg=code[p+1]
        out.append((op,arg));p+=n
    return out
def calls(method):return [v for op,v in method['instructions'] if op in (0xb6,0xb7,0xb8,0xb9)]
def verify(outer,inner):
    for c,name,parent in [(outer,OUTER,'java/lang/Object'),(inner,INNER,RPC)]:
        need(c['name']==name and c['super']==parent and c['major']==61 and c['minor']==0 and not c['interfaces'],'class identity/version/interfaces')
        need(c['source']==[OUTER+'.java'],'SourceFile mismatch')
        need(not(c['access']&(0x0200|0x0400)),'abstract/interface helper')
        need(not any(r[1]=='forPort' or (r[0]=='java/net/InetSocketAddress' and r[1:] == ('<init>','(I)V')) for r in c['references']),'wildcard API in helper constant pool')
    need(outer['access']&0x11==0x11,'launcher not public/final')
    need(outer['fields']==[dict(access=0x1a,name='LOOPBACK',desc='Ljava/net/InetAddress;')] and inner['fields']==[],'unexpected helper fields')
    om={m['name']:m for m in outer['methods']};im={m['name']:m for m in inner['methods']}
    need(len(om)==len(outer['methods'])==3 and set(om)=={'<init>','<clinit>','main'},'unexpected launcher methods')
    need(len(im)==len(inner['methods'])==2 and set(im)=={'<init>','builder'},'unexpected subclass override')
    need(om['main']['desc']=='([Ljava/lang/String;)V' and om['main']['access']==9,'launcher main API')
    need(im['builder']['desc']=='()Lio/grpc/ServerBuilder;' and im['builder']['access']==1,'builder API')
    need(im['<init>']['desc']=='(I)V' and calls(im['<init>'])==[(RPC,'<init>','(I)V')],'subclass constructor differs')
    need(calls(om['<init>'])==[('java/lang/Object','<init>','()V')],'launcher constructor differs')
    get=('java/net/InetAddress','getByAddress','([B)Ljava/net/InetAddress;');field=(OUTER,'LOOPBACK','Ljava/net/InetAddress;')
    prefix=[(7,None),(0xbc,8),(0x59,None),(3,None),(0x10,127),(0x54,None),
            (0x59,None),(4,None),(3,None),(0x54,None),(0x59,None),(5,None),(3,None),(0x54,None),
            (0x59,None),(6,None),(4,None),(0x54,None),(0xb8,get),(0xb3,field)]
    need(om['<clinit>']['instructions'][:len(prefix)]==prefix,'literal127.0.0.1 initializer differs')
    need(calls(om['<clinit>'])==[get,('java/lang/ExceptionInInitializerError','<init>','(Ljava/lang/Throwable;)V')],'unexpected static initializer calls')
    need(sum(op==0xb3 for op,v in om['<clinit>']['instructions'])==1,'LOOPBACK overwritten')
    expected=[('java/lang/IllegalArgumentException','<init>','(Ljava/lang/String;)V'),('java/lang/Integer','parseInt','(Ljava/lang/String;)I'),
              ('java/lang/IllegalArgumentException','<init>','(Ljava/lang/String;)V'),(INNER,'<init>','(I)V'),(RPC,'main','([Ljava/lang/String;)V')]
    need(calls(om['main'])==expected,'launcher initialization/main path differs')
    ins=im['builder']['instructions'];cc=calls(im['builder'])
    need(len(cc)==6 and cc[0] in [(INNER,'port','()I'),(RPC,'port','()I')],'builder port accessor')
    need(cc[1]==('java/net/InetSocketAddress','<init>','(Ljava/net/InetAddress;I)V'),'nonliteral socket constructor')
    need(cc[2]==('io/grpc/netty/NettyServerBuilder','forAddress','(Ljava/net/SocketAddress;)Lio/grpc/netty/NettyServerBuilder;'),'builder not forAddress')
    need(cc[3]==('io/grpc/protobuf/services/ProtoReflectionService','newInstance','()Lio/grpc/BindableService;'),'reflection differs')
    need(cc[4][0] in ('io/grpc/ServerBuilder','io/grpc/netty/NettyServerBuilder') and cc[4][1]=='addService' and cc[4][2].startswith('(Lio/grpc/BindableService;)'),'reflection registration differs')
    need(cc[5]==('io/grpc/ServerBuilder','maxInboundMessageSize','(I)Lio/grpc/ServerBuilder;') or cc[5]==('io/grpc/netty/NettyServerBuilder','maxInboundMessageSize','(I)Lio/grpc/netty/NettyServerBuilder;'),'message API differs')
    need([(op,v) for op,v in ins if op==0xb2]==[(0xb2,field)],'builder address not frozen LOOPBACK')
    need([(op,v) for op,v in ins if op==0xbb]==[(0xbb,'java/net/InetSocketAddress')],'unexpected builder object')
    need([v for op,v in ins if op in (0x12,0x13)]==[1<<30] and ins[-1]==(0xb0,None),'message limit/return differs')
    return {'major':61,'classes':[OUTER,INNER],'binding':'literal127.0.0.1','inherited':['services','run','final main'],'reflection':True,'max_message_bytes':1<<30,'scope':'structural/API sanity under reviewed source and pinned javac;no argument-dataflow proof;no runtime binding proof;no server runtime assertion'}

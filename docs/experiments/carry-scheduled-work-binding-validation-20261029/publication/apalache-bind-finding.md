# Cached Apalache0.56.1 server binding — static primary finding

Status: source/bytecode inspection only;NO Java/server/PS/native execution.
Scope: local verification transport,not a protocol/production defect.
Cached JAR: /Users/EBmic/.quint/apalache-dist-0.56.1/apalache/lib/apalache.jar
JAR SHA-256: 4753c0ebb2cbb266e2c6ac19ab5ca3827d726cc80fd1fc5d7c1eeb64736cd60b

The default server command binds a wildcard address. A loopback CLIENT endpoint
and owned listener PID do not constrain the SERVER bind address.
Primary chain in the exact cached JAR(SourceFile/LineNumberTable anchors):
- RpcServer.builder,RpcServer.scala:44 -> ServerMain.builder$;then message limit
  constant0x40000000=1073741824(1GiB).
- scalapb/zio_grpc/ServerMain.builder,ServerMain.scala:19 ->
  io.grpc.ServerBuilder.forPort(port),then ProtoReflectionService.newInstance.
- META-INF/services/io.grpc.ServerProvider selects io.grpc.netty.NettyServerProvider.
  Its builderForPort -> NettyServerBuilder.forPort.
- NettyServerBuilder.forPort,NettyServerBuilder.java:127 ->
  new java.net.InetSocketAddress(int),then NettyServerBuilder.forAddress.
- Cached JDK lib/src.zip ->java.base/java/net/InetSocketAddress.java:163–175
  documents wildcard and constructor: this(InetAddress.anyLocalAddress(),port).
  Source entry SHA efea91fd89dd963e453af3036a98321a1337e013062c2fbd3b1bdcdd277b5506.

No cached server bind-host option:ServerCmd/Config$Server carry port+serverType;
RpcServer ctor receives only int. ServerCmd.run,ServerCmd.scala:41–42 constructs
RpcServer(port),then passes EMPTY String[] (Scala Array.apply(Nil,ClassTag[String]))
to its main. It supplies no verification configuration to RpcServer.

Transport-only helper feasibility,not a compilation result:
- RpcServer public nonfinal class flags0x21;public ctor(int),builder access0x1.
- ctor writes port atbyte2 before trait initialization atbytes10–22,so inherited
  port() is available to an overridden builder even during trait initialization.
- ServerMain.$anonfun$serverLive$1 uses invokeinterface ServerMain.builder()
  (bytecode2ab900570100b0),so an override is dynamically used,not bypassed.
- RpcServer.services,source34 retains TransExplorer and CmdExecutor services;
  run,source47 returns existing myAppLogic;main,source19 is public FINAL(0x11)
  delegating to zio.App.main$. Proposed helper inherits all of these unchanged.
- Small source /private/tmp/KeeperBindingLoopbackServer.java overrides ONLY builder with explicit byte address127.0.0.1,
  adds the SAME reflection service and SAME1GiB message limit,and invokes the
  SAME final main with emptyString[]. It never calls default builder/forPort.

Disposition:original unexecuted f1 plan/scripts/pins archived with suffix
.UNEXECUTED-WILDCARD-V1. Current B1 main,--execute,--supervise,outer and supervise
all refuse launch. Core validator unchangedSHA0c53d7ec83f70a9c67e96d3882ee39c896a38e756aaffdc19d6c2836ed7aecd4.
No B1 server has been launched. Old unexecuted profile is NOT positive evidence.
Future safe B1 needs separate reviewed helper compilation,pure controls,actual
class hashes/API inspection,and freshly reviewed safe plan. Current model,
library,properties,docs,Board and publication packet were not edited.

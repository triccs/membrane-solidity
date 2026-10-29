import at.forsyte.apalache.shai.v1.RpcServer;
import io.grpc.ServerBuilder;
import io.grpc.netty.NettyServerBuilder;
import io.grpc.protobuf.services.ProtoReflectionService;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.UnknownHostException;

/** Local verification transport only. Original RpcServer services and final main remain inherited. */
public final class KeeperBindingLoopbackServer {
    private static final InetAddress LOOPBACK;
    static {
        try {
            LOOPBACK = InetAddress.getByAddress(new byte[] {127, 0, 0, 1});
        } catch (UnknownHostException impossibleForFourBytes) {
            throw new ExceptionInInitializerError(impossibleForFourBytes);
        }
    }

    public static void main(String[] args) {
        if (args.length != 1) throw new IllegalArgumentException("Exactly one numeric port is required");
        int port = Integer.parseInt(args[0]);
        if (port < 1 || port > 65535) throw new IllegalArgumentException("Port must be 1..65535");
        RpcServer server = new RpcServer(port) {
            @Override
            public ServerBuilder<?> builder() {
                return NettyServerBuilder.forAddress(new InetSocketAddress(LOOPBACK, port()))
                    .addService(ProtoReflectionService.newInstance())
                    .maxInboundMessageSize(1 << 30);
            }
        };
        server.main(new String[0]);
    }
}

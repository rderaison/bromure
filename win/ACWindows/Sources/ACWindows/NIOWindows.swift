import Glibc
import NIOCore
import NIOPosix

// SwiftNIO on Windows takes a socket as a SOCKET (NIOBSDSocket.Handle, a
// UInt64) and socket options as its own NIOBSDSocket types; the shared
// sources pass the POSIX layer's descriptors and Linux's Int32 option
// numbers. These overloads convert, so the shared calls compile and behave
// as on Linux.

// @port-skip linux-only: windows-only: NIO takes SOCKETs on Windows
extension ServerBootstrap {
    // @port-skip linux-only: windows-only: descriptor -> SOCKET
    public func withBoundSocket(_ fd: Int32) -> EventLoopFuture<Channel> {
        return withBoundSocket(releaseSocketDescriptor(fd))
    }
}

// @port-skip linux-only: windows-only: NIO takes SOCKETs on Windows
extension ClientBootstrap {
    // @port-skip linux-only: windows-only: descriptor -> SOCKET
    public func withConnectedSocket(_ fd: Int32) -> EventLoopFuture<Channel> {
        return withConnectedSocket(releaseSocketDescriptor(fd))
    }

    // @port-skip linux-only: windows-only: descriptor -> SOCKET
    public func withConnectedSocket<Output: Sendable>(
        _ fd: Int32, channelInitializer: @escaping @Sendable (Channel) -> EventLoopFuture<Output>
    ) async throws -> Output {
        return try await withConnectedSocket(releaseSocketDescriptor(fd), channelInitializer: channelInitializer)
    }
}

// @port-skip linux-only: windows-only: NIO takes SOCKETs on Windows
extension DatagramBootstrap {
    // @port-skip linux-only: windows-only: descriptor -> SOCKET
    public func withBoundSocket(_ fd: Int32) -> EventLoopFuture<Channel> {
        return withBoundSocket(releaseSocketDescriptor(fd))
    }
}

// @port-skip linux-only: windows-only: Linux's option numbers for NIO
extension ChannelOptions {
    /// A socket option from Linux's numbers. NIO hands it to Winsock as is,
    /// so the options the POSIX layer translates (Types.swift) are mapped
    /// here too: TCP_USER_TIMEOUT, SO_NOSIGPIPE, SO_REUSEPORT and Darwin's
    /// TCP_RXT_CONNDROPTIME have no Winsock equivalent NIO could set with
    /// the same value, so they become SO_KEEPALIVE (on, as every such
    /// caller also asks), which changes nothing.
    // @port-skip linux-only: windows-only: Linux socket options for NIO
    public static func socket(_ level: Int32, _ name: Int32) -> ChannelOptions.Types.SocketOption {
        if (level == SOL_SOCKET && (name == SO_NOSIGPIPE || name == SO_REUSEPORT || name == SO_BINDTODEVICE))
            || (level == IPPROTO_TCP && (name == TCP_USER_TIMEOUT || name == TCP_RXT_CONNDROPTIME)) {
            return .init(level: NIOBSDSocket.OptionLevel(rawValue: SOL_SOCKET), name: NIOBSDSocket.Option(rawValue: SO_KEEPALIVE))
        }
        return .init(level: NIOBSDSocket.OptionLevel(rawValue: level), name: NIOBSDSocket.Option(rawValue: name))
    }
}

// @port-skip linux-only: windows-only: Linux's option numbers for NIO
extension SocketOptionProvider {
    /// A socket option read with Linux's numbers. Winsock has no
    /// SO_PEERCRED: that read fails, and the caller's fallback applies.
    // @port-skip linux-only: windows-only: Linux socket options for NIO
    public func unsafeGetSocketOption<Value: Sendable>(level: Int32, name: Int32) -> EventLoopFuture<Value> {
        unsafeGetSocketOption(level: NIOBSDSocket.OptionLevel(rawValue: level), name: NIOBSDSocket.Option(rawValue: name))
    }
}

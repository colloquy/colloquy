#import <Foundation/Foundation.h>
#import <Security/Security.h>

NS_ASSUME_NONNULL_BEGIN

@class MVSocketConnection;

extern NSErrorDomain const MVSocketConnectionErrorDomain;

typedef NS_ERROR_ENUM( MVSocketConnectionErrorDomain, MVSocketConnectionError ) {
	MVSocketConnectionInvalidHostError = 1,
	MVSocketConnectionClosedByPeerError,
	MVSocketConnectionReadTimeoutError,
	MVSocketConnectionWriteTimeoutError
};

@protocol MVSocketConnectionDelegate <NSObject>
@optional
// host is the remote address. with TLS, this is sent after the handshake
- (void) socketConnection:(MVSocketConnection *) connection didConnectToHost:(NSString *) host port:(uint16_t) port;

// the handshake waits for completionHandler, which can be called from any queue.
// if this isn't implemented, the system evaluates the trust
- (void) socketConnection:(MVSocketConnection *) connection didReceiveTrust:(SecTrustRef) trust completionHandler:(void (^)(BOOL shouldTrustPeer)) completionHandler;

- (void) socketConnection:(MVSocketConnection *) connection didReadData:(NSData *) data withTag:(long) tag;
- (void) socketConnection:(MVSocketConnection *) connection didWriteDataWithTag:(long) tag;

// sent once per connect call, even if we never connected.
// error is nil after disconnect or disconnectAfterWriting
- (void) socketConnection:(MVSocketConnection *) connection didDisconnectWithError:(nullable NSError *) error;
@end

// a TCP connection on top of Network.framework.
// methods can be called from any queue. reads and writes finish in the order they were made.
// we only notice the remote end closing while a read is pending
@interface MVSocketConnection : NSObject
- (instancetype) init NS_UNAVAILABLE;

// delegate methods are called on delegateQueue, one at a time
- (instancetype) initWithDelegate:(nullable id <MVSocketConnectionDelegate>) delegate delegateQueue:(dispatch_queue_t) delegateQueue NS_DESIGNATED_INITIALIZER;

@property (atomic, weak, nullable) id <MVSocketConnectionDelegate> delegate;
@property (atomic, readonly, getter=isConnected) BOOL connected;
@property (atomic, readonly, getter=isSecure) BOOL secure;
// our address for this connection. nil when not connected
@property (atomic, readonly, copy, nullable) NSString *localHost;

// if secure, TLS (1.0 - 1.3) starts with the connection.
// ASCII DNS names are sent as the TLS server name (SNI) and checked against the certificate.
// IP addresses and non-ASCII names aren't
- (void) connectToHost:(NSString *) host onPort:(uint16_t) port secure:(BOOL) secure;

// \x0A, for reading lines
+ (NSData *) LFData;

// a negative timeout means no timeout. otherwise, if a read or write doesn't finish in time, the connection is
// closed with MVSocketConnectionReadTimeoutError or MVSocketConnectionWriteTimeoutError.
// the clock starts once the read or write is first in line and we are connected

// data includes the delimiter
- (void) readDataToData:(NSData *) delimiter withTimeout:(NSTimeInterval) timeout tag:(long) tag;
- (void) readDataToLength:(NSUInteger) length withTimeout:(NSTimeInterval) timeout tag:(long) tag;
// reads whatever is available (at least one byte)
- (void) readDataWithTimeout:(NSTimeInterval) timeout tag:(long) tag;

- (void) writeData:(NSData *) data withTimeout:(NSTimeInterval) timeout tag:(long) tag;

- (void) disconnect;
// disconnects once the writes made before this finish. later writes are ignored
- (void) disconnectAfterWriting;
@end

#pragma mark -

@class MVSocketListener;

@protocol MVSocketListenerDelegate <NSObject>
@optional
- (void) socketListener:(MVSocketListener *) listener didStartOnPort:(uint16_t) port;

// the listener didn't start (port in use, etc) or stopped because of an error.
// it can be started again
- (void) socketListener:(MVSocketListener *) listener didFailWithError:(nullable NSError *) error;

// set the connection's delegate here; socketConnection:didConnectToHost:port: is sent after this returns.
// connections that aren't kept around are closed
- (void) socketListener:(MVSocketListener *) listener didAcceptConnection:(MVSocketConnection *) connection;
@end

// accepts TCP connections on one port, on all local addresses.
// methods can be called from any queue
@interface MVSocketListener : NSObject
- (instancetype) init NS_UNAVAILABLE;

// delegate methods are called on delegateQueue, one at a time. accepted connections use the same queue
- (instancetype) initWithDelegate:(nullable id <MVSocketListenerDelegate>) delegate delegateQueue:(dispatch_queue_t) delegateQueue NS_DESIGNATED_INITIALIZER;

@property (atomic, weak, nullable) id <MVSocketListenerDelegate> delegate;

// 0 lets the system pick a port
- (void) startOnPort:(uint16_t) port;
- (void) stop;
@end

NS_ASSUME_NONNULL_END

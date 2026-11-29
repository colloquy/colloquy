#import "MVDirectClientConnection.h"

#import "InterThreadMessaging.h"
#import "MVChatConnectionPrivate.h"
#import "MVFileTransfer.h"
#import "MVSocketConnection.h"
#import "MVUtilities.h"
#import "NSNotificationAdditions.h"

#if ENABLE(AUTO_PORT_MAPPING)
#import <dns_sd.h>
#endif

#import <arpa/inet.h>

NS_ASSUME_NONNULL_BEGIN

void MVFindDCCFriendlyAddress( NSString *address, MVStringParameterBlock completion ) {
	NSURL *url = [NSURL URLWithString:@"http://colloquy.info/ip.php"];
	NSURLRequest *request = [NSURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringCacheData timeoutInterval:3.];
	[[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *result, NSURLResponse *response, NSError *error) {
		NSString *addr = address;
		
		if( result.length >= 6 && result.length <= 40 ) // should be a valid IPv4 or IPv6 address
			addr = [[NSString alloc] initWithData:result encoding:NSASCIIStringEncoding];
		if( addr && [addr rangeOfString:@"."].location != NSNotFound )
			addr = [NSString stringWithFormat:@"%u", ntohl( inet_addr( [addr UTF8String] ) )];
		dispatch_async(dispatch_get_main_queue(), ^{
			completion(addr);
		});
	}] resume];
}

#pragma mark -

@interface MVDirectClientConnection (MVDirectClientConnectionPrivate) <MVSocketConnectionDelegate, MVSocketListenerDelegate>
- (void) _setupThread;
- (void) _connect:(NSDictionary *) info;
- (void) _acceptConnectionOnFirstPortInRange:(NSValue *) portsObject;
- (void) _sendDelegateAcceptingConnections;
#if ENABLE(AUTO_PORT_MAPPING)
- (BOOL) _startPortMapping;
- (void) _stopPortMapping;
- (void) _portMappingRepliedWithExternalPort:(unsigned short) port;
#endif
- (void) _finish;
- (oneway void) _dccRunloop;
@end

#pragma mark -

#if ENABLE(AUTO_PORT_MAPPING)
// Runs on the queue passed to DNSServiceSetDispatchQueue.
static void MVPortMappingReply( DNSServiceRef sdRef, DNSServiceFlags flags, uint32_t interfaceIndex, DNSServiceErrorType errorCode, uint32_t externalAddress, DNSServiceProtocol protocol, uint16_t internalPort, uint16_t externalPort, uint32_t ttl, void *context ) {
	MVDirectClientConnection *connection = (__bridge MVDirectClientConnection *) context;
	[connection _portMappingRepliedWithExternalPort:( errorCode == kDNSServiceErr_NoError ? ntohs( externalPort ) : 0 )];
}
#endif

#pragma mark -

@implementation MVDirectClientConnection {
	NSObject <MVDirectClientConnectionDelegate> *_delegate;
	MVSocketConnection *_connection;
	MVSocketListener *_acceptConnection;
	NSRange _acceptPorts;
	unsigned short _acceptPort;
#if ENABLE(AUTO_PORT_MAPPING)
	DNSServiceRef _portMapping;
	BOOL _portMappingReplied;
#endif
	NSThread *_connectionThread;
	dispatch_queue_t _connectionDelegateQueue;
	NSConditionLock *_threadWaitLock;
	unsigned short _port;
	BOOL _done;
}

- (void) dealloc {
	[[NSNotificationCenter chatCenter] removeObserver:self];

	_done = YES;

	[_acceptConnection stop];
	[_acceptConnection setDelegate:nil];

	[_connection disconnect];
	[_connection setDelegate:nil];
}

#pragma mark -

- (void) connectToHost:(NSString *) host onPort:(unsigned short) port {
	if( _acceptConnection || _connection ) return;

	[self _setupThread];

	if( ! _connectionThread ) return;

	NSDictionary *info = @{ @"port": @(port), @"host": host };
	[self performSelector:@selector( _connect: ) withObject:info inThread:_connectionThread];
}

- (void) acceptConnectionOnFirstPortInRange:(NSRange) ports {
	if( _acceptConnection || _connection ) return;

	[self _setupThread];

	if( ! _connectionThread ) return;

	[self performSelector:@selector( _acceptConnectionOnFirstPortInRange: ) withObject:[NSValue valueWithRange:ports] inThread:_connectionThread];
}

- (void) disconnect {
	if( ! _connectionThread ) return;

	[self performSelector:@selector( _finish ) inThread:_connectionThread];
}

- (void) disconnectAfterWriting {
	if( ! _connectionThread ) return;

	[_connection disconnectAfterWriting];
	[_acceptConnection stop];
}

#pragma mark -

- (NSThread *) connectionThread {
	return _connectionThread;
}

#pragma mark -

- (void) readDataToLength:(size_t) length withTimeout:(NSTimeInterval) timeout withTag:(long) tag {
	[_connection readDataToLength:length withTimeout:timeout tag:tag];
}

- (void) readDataToData:(NSData *) data withTimeout:(NSTimeInterval) timeout withTag:(long) tag {
	[_connection readDataToData:data withTimeout:timeout tag:tag];
}

- (void) readDataWithTimeout:(NSTimeInterval) timeout withTag:(long) tag {
	[_connection readDataWithTimeout:timeout tag:tag];
}

- (void) writeData:(NSData *) data withTimeout:(NSTimeInterval) timeout withTag:(long) tag {
	[_connection writeData:data withTimeout:timeout tag:tag];
}

#pragma mark -

- (void) setDelegate:(id __nullable) delegate {
	_delegate = delegate;
}

- (id) delegate {
	return _delegate;
}

#pragma mark -

- (void) socketListener:(MVSocketListener *) listener didStartOnPort:(uint16_t) port {
	if( listener != _acceptConnection ) return;

	_port = port;

#if ENABLE(AUTO_PORT_MAPPING)
	// if a port mapping is in progress, the delegate is told once it replies
	if( [MVFileTransfer isAutoPortMappingEnabled] && [self _startPortMapping] )
		return;
#endif

	[self _sendDelegateAcceptingConnections];
}

- (void) socketListener:(MVSocketListener *) listener didFailWithError:(nullable NSError *) error {
	// only move on to the next port if the listener never started
	if( listener != _acceptConnection || _done || _port ) return;

	if( _acceptPort == 0 ) {
		_port = 0;
		return;
	}

	if( ++_acceptPort > NSMaxRange( _acceptPorts ) )
		_acceptPort = 0; // just use a random port since the user defined range is in use

	[listener startOnPort:_acceptPort];
}

- (void) socketListener:(MVSocketListener *) listener didAcceptConnection:(MVSocketConnection *) connection {
	if( ! _connection ) {
		_connection = connection;
		[connection setDelegate:self];
	}

	[_acceptConnection setDelegate:nil];
	[_acceptConnection stop];
	_acceptConnection = nil;
}

- (void) socketConnection:(MVSocketConnection *) connection didConnectToHost:(NSString *) host port:(uint16_t) port {
	SEL selector = @selector( directClientConnection:didConnectToHost:port: );
	if( [_delegate respondsToSelector:selector] ) {
		[self performSelector:@selector(_delegateMethodDidConnectToHostAndPort:) onThread:_connectionThread withObject:@{@"host": host, @"port": @(port)} waitUntilDone:YES];
	}
}

- (void) _delegateMethodDidConnectToHostAndPort:(NSDictionary*)dictionary {
	[_delegate directClientConnection:self didConnectToHost:dictionary[@"host"] port:[dictionary[@"port"] unsignedShortValue]];
}

- (void) socketConnection:(MVSocketConnection *) connection didDisconnectWithError:(nullable NSError *) error {
	// the remote end closes the connection once it has everything, so that isn't an error here
	BOOL closedByPeer = ( [error.domain isEqualToString:MVSocketConnectionErrorDomain] && error.code == MVSocketConnectionClosedByPeerError );

	SEL selector = @selector( directClientConnection:willDisconnectWithError: );
	if( error && ! closedByPeer && [_delegate respondsToSelector:selector] ) {
		[self performSelector:@selector(_delegateMethodWillDisconnectWithError:) onThread:_connectionThread withObject:error waitUntilDone:YES];
	}

	selector = @selector( directClientConnectionDidDisconnect: );
	if( [_delegate respondsToSelector:selector] ) {
		[_delegate performSelector:selector onThread:_connectionThread withObject:self waitUntilDone:YES];
	}
	_done = YES;
}

- (void) _delegateMethodWillDisconnectWithError:(NSError *)error {
	[_delegate directClientConnection:self willDisconnectWithError:error];
}

- (void) socketConnection:(MVSocketConnection *) connection didWriteDataWithTag:(long) tag {
	SEL selector = @selector( directClientConnection:didWriteDataWithTag: );
	if( [_delegate respondsToSelector:selector] ) {
		[self performSelector:@selector(_delegateMethodDidWriteDataWithTag:) onThread:_connectionThread withObject:@(tag) waitUntilDone:YES];
	}
}

- (void) _delegateMethodDidWriteDataWithTag:(NSNumber *)tag {
	[_delegate directClientConnection:self didWriteDataWithTag:[tag longValue]];
}

- (void) socketConnection:(MVSocketConnection *) connection didReadData:(NSData *) data withTag:(long) tag {
	SEL selector = @selector( directClientConnection:didReadData:withTag: );
	if( [_delegate respondsToSelector:selector] ) {
		[self performSelector:@selector(_delegateMethodDidReadDataWithTag:) onThread:_connectionThread withObject:@{@"data": data, @"tag": @(tag)} waitUntilDone:YES];
	}
}

- (void) _delegateMethodDidReadDataWithTag:(NSDictionary*)dictionary {
	[_delegate directClientConnection:self didReadData:dictionary[@"data"] withTag:[dictionary[@"tag"] longValue]];
}

@end

#pragma mark -

@implementation MVDirectClientConnection (MVDirectClientConnectionPrivate)
- (void) _setupThread {
	if( _connectionThread ) return;

	_threadWaitLock = [[NSConditionLock alloc] initWithCondition:0];

	[NSThread detachNewThreadSelector:@selector( _dccRunloop ) toTarget:self withObject:nil];

	[_threadWaitLock lockWhenCondition:1];
	[_threadWaitLock unlockWithCondition:0];
	_threadWaitLock = nil;
}

- (void) _connect:(NSDictionary *) info {
	if( _acceptConnection || _connection ) return;

	NSString *host = info[@"host"];
	NSNumber *port = info[@"port"];

	_connection = [[MVSocketConnection alloc] initWithDelegate:self delegateQueue:_connectionDelegateQueue];
	[_connection connectToHost:host onPort:[port unsignedShortValue] secure:NO];
}

- (void) _acceptConnectionOnFirstPortInRange:(NSValue *) portsObject {
	if( _acceptConnection || _connection ) return;

	// if the port is in use, socketListener:didFailWithError: tries the next one
	_acceptPorts = [portsObject rangeValue];
	_acceptPort = _acceptPorts.location;

	_acceptConnection = [[MVSocketListener alloc] initWithDelegate:self delegateQueue:_connectionDelegateQueue];
	[_acceptConnection startOnPort:_acceptPort];
}

- (void) _sendDelegateAcceptingConnections {
	// the listener accepts connections on all local addresses
	if( [_delegate respondsToSelector:@selector( directClientConnection:acceptingConnectionsToHost:port: )] )
		[_delegate directClientConnection:self acceptingConnectionsToHost:@"0.0.0.0" port:_port];
}

#if ENABLE(AUTO_PORT_MAPPING)
- (BOOL) _startPortMapping {
	[self _stopPortMapping];

	_portMappingReplied = NO;

	DNSServiceRef portMapping = NULL;
	uint16_t port = htons( _port );
	if( DNSServiceNATPortMappingCreate( &portMapping, 0, kDNSServiceInterfaceIndexAny, kDNSServiceProtocol_TCP, port, port, 0, MVPortMappingReply, (__bridge void *) self ) != kDNSServiceErr_NoError )
		return NO;

	if( DNSServiceSetDispatchQueue( portMapping, _connectionDelegateQueue ) != kDNSServiceErr_NoError ) {
		DNSServiceRefDeallocate( portMapping );
		return NO;
	}

	_portMapping = portMapping;

	return YES;
}

- (void) _stopPortMapping {
	DNSServiceRef portMapping = _portMapping;
	if( ! portMapping ) return;

	_portMapping = NULL;

	// has to be deallocated on the queue it is scheduled on. don't wait for that queue, since a socket
	// callback on it may be waiting for the connection thread (which is what calls this)
	// MVPortMappingReply holds an unretained pointer to self, so keep self around until the reference is gone
	dispatch_async( _connectionDelegateQueue, ^{
		DNSServiceRefDeallocate( portMapping );
		(void) self;
	} );
}

- (void) _portMappingRepliedWithExternalPort:(unsigned short) port {
	// The mapping can reply again when the network changes, but the peer is told the port only once.
	// replies can still come in after _stopPortMapping, before the reference is deallocated
	if( ! _portMapping || _portMappingReplied ) return;

	_portMappingReplied = YES;

	// A port of zero means there is no mapping, so the local port stays in use.
	if( port ) _port = port;

	[self _sendDelegateAcceptingConnections];
}
#endif

- (void) _finish {
	[NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector( _finish ) object:nil];

#if ENABLE(AUTO_PORT_MAPPING)
	[self _stopPortMapping];
#endif

	[_acceptConnection setDelegate:nil];
	[_acceptConnection stop];
	_acceptConnection = nil;

	[_connection setDelegate:nil];
	[_connection disconnect];
	_connection = nil;

	_done = YES;
}

- (oneway void) _dccRunloop {
	@autoreleasepool {
		[_threadWaitLock lockWhenCondition:0];

		NSString *bundleIdentifier = [[NSBundle mainBundle] bundleIdentifier];
		NSString *queueName = [NSString stringWithFormat:@"%@.connection-queue (%@)", bundleIdentifier, [self description]];
		_connectionDelegateQueue = dispatch_queue_create([queueName UTF8String], DISPATCH_QUEUE_SERIAL);
		_connectionThread = [NSThread currentThread];
		[_connectionThread setName:[self description]];
		[NSThread prepareForInterThreadMessages];
		[NSThread setThreadPriority:0.75];

		[_threadWaitLock unlockWithCondition:1];
	}

	while( ! _done ) {
		@autoreleasepool {
			NSDate *timeout = [[NSDate alloc] initWithTimeIntervalSinceNow:5.];
			[[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:timeout];
		}
	}

	@autoreleasepool {
		// socket callbacks wait on this thread, so keep it around until any in-progress callbacks finish
		// no new callbacks start after this point, so a block on the delegate queue runs after the last one
		[_acceptConnection setDelegate:nil];
		[_connection setDelegate:nil];

		dispatch_semaphore_t callbacksDone = dispatch_semaphore_create( 0 );
		dispatch_async( _connectionDelegateQueue, ^{
			dispatch_semaphore_signal( callbacksDone );
		} );

		while( dispatch_semaphore_wait( callbacksDone, dispatch_time( DISPATCH_TIME_NOW, 10 * NSEC_PER_MSEC ) ) )
			[[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate date]];

		if( [NSThread currentThread] == _connectionThread )
			_connectionThread = nil;

		[self _finish];
	}
}
@end

NS_ASSUME_NONNULL_END

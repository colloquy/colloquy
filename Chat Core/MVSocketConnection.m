#import "MVSocketConnection.h"

#import <Network/Network.h>
#import <netdb.h>

NS_ASSUME_NONNULL_BEGIN

NSErrorDomain const MVSocketConnectionErrorDomain = @"MVSocketConnectionErrorDomain";

static const uint32_t MVSocketConnectionMaximumReceiveLength = 65536;

typedef NS_ENUM( NSInteger, MVSocketReadType ) {
	MVSocketReadToDelimiter,
	MVSocketReadToLength,
	MVSocketReadAvailable
};

// a pending read or write
@interface MVSocketOperation : NSObject
// negative for no timeout
@property (nonatomic) NSTimeInterval timeout;
@property (nonatomic) BOOL timeoutStarted;
@end

@implementation MVSocketOperation
@end

@interface MVSocketRead : MVSocketOperation
@property (nonatomic) MVSocketReadType type;
@property (nonatomic, copy, nullable) NSData *delimiter;
@property (nonatomic) NSUInteger length;
@property (nonatomic) long tag;
// bytes already searched for the delimiter, so long lines are only searched once
@property (nonatomic) NSUInteger searchedLength;
@end

@implementation MVSocketRead
@end

#pragma mark -

static BOOL isIPAddress( NSString *host ) {
	struct addrinfo hints = { .ai_flags = AI_NUMERICHOST };
	struct addrinfo *address = NULL;
	if( getaddrinfo( host.UTF8String, NULL, &hints, &address ) ) return NO;
	freeaddrinfo( address );
	return YES;
}

// SNI has to be an ASCII DNS name without a trailing dot.
// Network.framework doesn't send SNI for hosts with a trailing dot, so set it ourselves
static NSString *__nullable TLSServerNameForHost( NSString *host ) {
	if( [host hasSuffix:@"."] ) host = [host substringToIndex:( host.length - 1 )];
	if( ! host.length || ! [host canBeConvertedToEncoding:NSASCIIStringEncoding] || isIPAddress( host ) ) return nil;
	return host;
}

@interface MVSocketConnection ()
@property (atomic, readwrite, getter=isConnected) BOOL connected;
@property (atomic, readwrite, getter=isSecure) BOOL secure;
@property (atomic, readwrite, copy, nullable) NSString *localHost;
- (void) _startAcceptedConnection:(nw_connection_t) connection;
@end

@implementation MVSocketConnection {
	dispatch_queue_t _queue;
	nw_connection_t __nullable _connection;
	NSError *__nullable _error;
	BOOL _cancelled;

	NSMutableData *_readBuffer;
	NSUInteger _readBufferStart;
	NSMutableArray <MVSocketRead *> *_reads;
	BOOL _receiving;
	BOOL _remoteClosed;

	NSMutableArray <MVSocketOperation *> *_writes;
	BOOL _disconnectAfterWriting;
}

- (instancetype) initWithDelegate:(nullable id <MVSocketConnectionDelegate>) delegate delegateQueue:(dispatch_queue_t) delegateQueue {
	if( ( self = [super init] ) ) {
		_delegate = delegate;
		// use our own serial queue, since delegateQueue may be concurrent
		dispatch_queue_attr_t attributes = dispatch_queue_attr_make_with_autorelease_frequency( DISPATCH_QUEUE_SERIAL, DISPATCH_AUTORELEASE_FREQUENCY_WORK_ITEM );
		_queue = dispatch_queue_create_with_target( "info.colloquy.socket-connection", attributes, delegateQueue );
		_readBuffer = [[NSMutableData alloc] init];
		_reads = [[NSMutableArray alloc] init];
		_writes = [[NSMutableArray alloc] init];
	}

	return self;
}

- (void) dealloc {
	if( _connection ) nw_connection_cancel( _connection );
}

#pragma mark -

- (void) connectToHost:(NSString *) host onPort:(uint16_t) port secure:(BOOL) secure {
	host = [host copy];

	dispatch_async( _queue, ^{
		if( self->_connection ) return;

		self.secure = secure;

		if( ! host.length ) {
			[self _didDisconnectWithError:[NSError errorWithDomain:MVSocketConnectionErrorDomain code:MVSocketConnectionInvalidHostError userInfo:nil]];
			return;
		}

		__weak __typeof__((self)) weakSelf = self;
		dispatch_queue_t queue = self->_queue;

		nw_parameters_configure_protocol_block_t configureTLS = NW_PARAMETERS_DISABLE_PROTOCOL;
		if( secure ) {
			NSString *serverName = TLSServerNameForHost( host );
			configureTLS = ^( nw_protocol_options_t options ) {
				sec_protocol_options_t securityOptions = nw_tls_copy_sec_protocol_options( options );

				// still allow TLS 1.0 and 1.1, for servers that don't support anything newer
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
				sec_protocol_options_set_min_tls_protocol_version( securityOptions, tls_protocol_version_TLSv10 );
#pragma clang diagnostic pop

				if( serverName ) sec_protocol_options_set_tls_server_name( securityOptions, serverName.UTF8String );

				sec_protocol_options_set_verify_block( securityOptions, ^( sec_protocol_metadata_t metadata, sec_trust_t trust, sec_protocol_verify_complete_t complete ) {
					__strong __typeof__((weakSelf)) strongSelf = weakSelf;
					if( strongSelf ) [strongSelf _evaluateTrust:trust compareName:( serverName != nil ) completionHandler:complete];
					else complete( false );
				}, queue );
			};
		}

		nw_parameters_t parameters = nw_parameters_create_secure_tcp( configureTLS, NW_PARAMETERS_DEFAULT_CONFIGURATION );
		nw_endpoint_t endpoint = nw_endpoint_create_host( host.UTF8String, [NSString stringWithFormat:@"%u", port].UTF8String );

		[self _startConnection:nw_connection_create( endpoint, parameters ) host:host port:port];
	} );
}

- (void) _startAcceptedConnection:(nw_connection_t) connection {
	dispatch_async( _queue, ^{
		if( self->_connection ) return;
		[self _startConnection:connection host:@"" port:0];
	} );
}

- (void) _startConnection:(nw_connection_t) connection host:(NSString *) host port:(uint16_t) port {
	_connection = connection;

	__weak __typeof__((self)) weakSelf = self;
	nw_connection_set_queue( connection, _queue );
	nw_connection_set_state_changed_handler( connection, ^( nw_connection_state_t state, nw_error_t __nullable error ) {
		[weakSelf _stateChangedTo:state error:error host:host port:port];
	} );
	nw_connection_start( connection );
}

- (void) disconnect {
	dispatch_async( _queue, ^{
		[self _cancel];
	} );
}

- (void) disconnectAfterWriting {
	dispatch_async( _queue, ^{
		if( ! self->_connection ) return;
		self->_disconnectAfterWriting = YES;
		if( ! self->_writes.count ) [self _cancel];
	} );
}

#pragma mark -

+ (NSData *) LFData {
	static NSData *data;
	static dispatch_once_t once;
	dispatch_once( &once, ^{
		data = [[NSData alloc] initWithBytes:"\x0A" length:1];
	} );
	return data;
}

- (void) readDataToData:(NSData *) delimiter withTimeout:(NSTimeInterval) timeout tag:(long) tag {
	if( ! delimiter.length ) return;

	MVSocketRead *read = [[MVSocketRead alloc] init];
	read.type = MVSocketReadToDelimiter;
	read.delimiter = delimiter;
	read.timeout = timeout;
	read.tag = tag;
	[self _addRead:read];
}

- (void) readDataToLength:(NSUInteger) length withTimeout:(NSTimeInterval) timeout tag:(long) tag {
	if( ! length ) return;

	MVSocketRead *read = [[MVSocketRead alloc] init];
	read.type = MVSocketReadToLength;
	read.length = length;
	read.timeout = timeout;
	read.tag = tag;
	[self _addRead:read];
}

- (void) readDataWithTimeout:(NSTimeInterval) timeout tag:(long) tag {
	MVSocketRead *read = [[MVSocketRead alloc] init];
	read.type = MVSocketReadAvailable;
	read.timeout = timeout;
	read.tag = tag;
	[self _addRead:read];
}

- (void) writeData:(NSData *) data withTimeout:(NSTimeInterval) timeout tag:(long) tag {
	if( ! data.length ) return;

	data = [data copy];

	dispatch_async( _queue, ^{
		nw_connection_t connection = self->_connection;
		if( ! connection || self->_cancelled || self->_disconnectAfterWriting ) return;

		dispatch_data_t content = dispatch_data_create( data.bytes, data.length, self->_queue, ^{
			(void) data; // keep data around until the content is released
		} );

		MVSocketOperation *write = [[MVSocketOperation alloc] init];
		write.timeout = timeout;
		[self->_writes addObject:write];
		[self _startTimeoutForFirstOperationIn:self->_writes error:MVSocketConnectionWriteTimeoutError];

		// hold on to self until the write finishes, so data isn't dropped if our owner releases us
		nw_connection_send( connection, content, NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT, true, ^( nw_error_t __nullable error ) {
			if( connection != self->_connection ) return;

			[self->_writes removeObjectIdenticalTo:write];
			[self _startTimeoutForFirstOperationIn:self->_writes error:MVSocketConnectionWriteTimeoutError];

			if( error ) {
				[self _failWithError:(__bridge_transfer NSError *) nw_error_copy_cf_error( error )];
				return;
			}

			id <MVSocketConnectionDelegate> delegate = self.delegate;
			if( [delegate respondsToSelector:@selector( socketConnection:didWriteDataWithTag: )] )
				[delegate socketConnection:self didWriteDataWithTag:tag];

			if( self->_disconnectAfterWriting && ! self->_writes.count ) [self _cancel];
		} );
	} );
}

#pragma mark -

- (void) _stateChangedTo:(nw_connection_state_t) state error:(nw_error_t __nullable) error host:(NSString *) host port:(uint16_t) port {
	if( ! _connection ) return;

	switch( state ) {
	case nw_connection_state_ready: {
		if( self.connected ) break;
		self.connected = YES;

		nw_path_t path = nw_connection_copy_current_path( _connection );
		nw_endpoint_t remote = ( path ? nw_path_copy_effective_remote_endpoint( path ) : nil );
		char *address = ( remote ? nw_endpoint_copy_address_string( remote ) : NULL );
		if( address ) {
			host = @( address );
			port = nw_endpoint_get_port( remote );
			free( address );
		}

		nw_endpoint_t local = ( path ? nw_path_copy_effective_local_endpoint( path ) : nil );
		char *localAddress = ( local ? nw_endpoint_copy_address_string( local ) : NULL );
		if( localAddress ) {
			self.localHost = @( localAddress );
			free( localAddress );
		}

		id <MVSocketConnectionDelegate> delegate = self.delegate;
		if( [delegate respondsToSelector:@selector( socketConnection:didConnectToHost:port: )] )
			[delegate socketConnection:self didConnectToHost:host port:port];

		[self _startTimeoutForFirstOperationIn:_writes error:MVSocketConnectionWriteTimeoutError];
		[self _processReads];
		break;
	}

	// Network.framework waits for a better path after things like a refused connection.
	// callers reconnect on their own, so treat it as a failure
	case nw_connection_state_waiting:
	case nw_connection_state_failed:
		[self _failWithError:( error ? (__bridge_transfer NSError *) nw_error_copy_cf_error( error ) : nil )];
		break;

	case nw_connection_state_cancelled: {
		NSError *finalError = _error;
		_connection = nil;
		[self _didDisconnectWithError:finalError];
		break;
	}

	default:
		break;
	}
}

- (void) _failWithError:(NSError *__nullable) error {
	if( _cancelled ) return;
	_error = error;
	[self _cancel];
}

- (void) _cancel {
	if( ! _connection || _cancelled ) return;
	_cancelled = YES;
	nw_connection_cancel( _connection );
}

- (void) _didDisconnectWithError:(NSError *__nullable) error {
	self.connected = NO;
	self.localHost = nil;

	_error = nil;
	_cancelled = NO;
	_readBuffer.length = 0;
	_readBufferStart = 0;
	[_reads removeAllObjects];
	_receiving = NO;
	_remoteClosed = NO;
	[_writes removeAllObjects];
	_disconnectAfterWriting = NO;

	id <MVSocketConnectionDelegate> delegate = self.delegate;
	if( [delegate respondsToSelector:@selector( socketConnection:didDisconnectWithError: )] )
		[delegate socketConnection:self didDisconnectWithError:error];
}

#pragma mark -

- (void) _evaluateTrust:(sec_trust_t) secTrust compareName:(BOOL) compareName completionHandler:(sec_protocol_verify_complete_t) complete {
	id trustObject = CFBridgingRelease( sec_trust_copy_ref( secTrust ) );
	SecTrustRef trust = (__bridge SecTrustRef) trustObject;

	if( ! compareName ) {
		// Network.framework always checks the certificate against the host. without a server name, that fails
		// for certificates that are valid for the server's DNS name, so skip the name check
		SecPolicyRef policy = SecPolicyCreateSSL( true, NULL );
		SecTrustSetPolicies( trust, policy );
		CFRelease( policy );
	}

	id <MVSocketConnectionDelegate> delegate = self.delegate;
	if( [delegate respondsToSelector:@selector( socketConnection:didReceiveTrust:completionHandler: )] ) {
		[delegate socketConnection:self didReceiveTrust:trust completionHandler:^( BOOL shouldTrustPeer ) {
			(void) trustObject; // keep the trust around until the delegate answers
			complete( shouldTrustPeer );
		}];
	} else {
		SecTrustEvaluateAsyncWithError( trust, _queue, ^( SecTrustRef evaluatedTrust, bool result, CFErrorRef __nullable error ) {
			(void) trustObject;
			complete( result );
		} );
	}
}

#pragma mark -

// the clock for a read or write starts once it is first in line and we are connected
- (void) _startTimeoutForFirstOperationIn:(NSArray <MVSocketOperation *> *) operations error:(MVSocketConnectionError) code {
	MVSocketOperation *operation = operations.firstObject;
	if( ! operation || operation.timeoutStarted || operation.timeout < 0. || ! self.connected ) return;
	operation.timeoutStarted = YES;

	__weak __typeof__((self)) weakSelf = self;
	dispatch_after( dispatch_time( DISPATCH_TIME_NOW, (int64_t)( operation.timeout * NSEC_PER_SEC ) ), _queue, ^{
		if( operations.firstObject != operation ) return;
		NSString *description = ( code == MVSocketConnectionReadTimeoutError ? @"The read did not complete in its time." : @"The write did not complete in its time." );
		[weakSelf _failWithError:[NSError errorWithDomain:MVSocketConnectionErrorDomain code:code userInfo:@{ NSLocalizedDescriptionKey: description }]];
	} );
}

- (void) _addRead:(MVSocketRead *) read {
	dispatch_async( _queue, ^{
		if( ! self->_connection || self->_cancelled ) return;
		[self->_reads addObject:read];
		[self _processReads];
	} );
}

- (NSData *__nullable) _takeDataForRead:(MVSocketRead *) read {
	const char *bytes = (const char *) _readBuffer.bytes + _readBufferStart;
	NSUInteger available = _readBuffer.length - _readBufferStart;
	NSUInteger length = 0;

	switch( read.type ) {
	case MVSocketReadToDelimiter: {
		NSData *delimiter = read.delimiter;
		if( available < delimiter.length ) return nil;

		const char *found = memmem( bytes + read.searchedLength, available - read.searchedLength, delimiter.bytes, delimiter.length );
		if( ! found ) {
			read.searchedLength = available - ( delimiter.length - 1 );
			return nil;
		}

		length = (NSUInteger)( found - bytes ) + delimiter.length;
		break;
	}

	case MVSocketReadToLength:
		if( available < read.length ) return nil;
		length = read.length;
		break;

	case MVSocketReadAvailable:
		if( ! available ) return nil;
		length = available;
		break;
	}

	NSData *data = [NSData dataWithBytes:bytes length:length];

	_readBufferStart += length;
	if( _readBufferStart == _readBuffer.length ) {
		_readBuffer.length = 0;
		_readBufferStart = 0;
	} else if( _readBufferStart >= MVSocketConnectionMaximumReceiveLength ) {
		[_readBuffer replaceBytesInRange:NSMakeRange( 0, _readBufferStart ) withBytes:NULL length:0];
		_readBufferStart = 0;
	}

	return data;
}

- (void) _completeReads {
	while( _reads.count ) {
		MVSocketRead *read = _reads.firstObject;
		NSData *data = [self _takeDataForRead:read];
		if( ! data ) break;

		[_reads removeObjectAtIndex:0];

		id <MVSocketConnectionDelegate> delegate = self.delegate;
		if( [delegate respondsToSelector:@selector( socketConnection:didReadData:withTag: )] )
			[delegate socketConnection:self didReadData:data withTag:read.tag];
	}
}

- (void) _processReads {
	[self _completeReads];

	if( ! _reads.count || _cancelled || ! self.connected ) return;

	[self _startTimeoutForFirstOperationIn:_reads error:MVSocketConnectionReadTimeoutError];

	// only receive when there is a pending read, so a slow reader slows down the remote end
	if( _receiving ) return;

	if( _remoteClosed ) {
		[self _failWithError:[NSError errorWithDomain:MVSocketConnectionErrorDomain code:MVSocketConnectionClosedByPeerError userInfo:@{ NSLocalizedDescriptionKey: @"The remote end closed the connection." }]];
		return;
	}

	_receiving = YES;

	nw_connection_t connection = _connection;
	__weak __typeof__((self)) weakSelf = self;
	nw_connection_receive( connection, 1, MVSocketConnectionMaximumReceiveLength, ^( dispatch_data_t __nullable content, nw_content_context_t __nullable context, bool isComplete, nw_error_t __nullable error ) {
		__strong __typeof__((weakSelf)) strongSelf = weakSelf;
		if( ! strongSelf || connection != strongSelf->_connection ) return;

		strongSelf->_receiving = NO;

		if( content ) {
			NSMutableData *buffer = strongSelf->_readBuffer;
			dispatch_data_apply( content, ^bool( dispatch_data_t region, size_t offset, const void *regionBytes, size_t size ) {
				[buffer appendBytes:regionBytes length:size];
				return true;
			} );
		}

		if( error ) {
			[strongSelf _failWithError:(__bridge_transfer NSError *) nw_error_copy_cf_error( error )];
		} else {
			// keep finishing reads from the buffer after the remote end closes, so callers that start their
			// next read from the delegate method get everything before we report the close
			if( isComplete && ( ! context || nw_content_context_get_is_final( context ) ) ) strongSelf->_remoteClosed = YES;
			[strongSelf _processReads];
		}
	} );
}
@end

#pragma mark -

@implementation MVSocketListener {
	dispatch_queue_t _delegateQueue;
	dispatch_queue_t _queue;
	nw_listener_t __nullable _listener;
	BOOL _started;
}

- (instancetype) initWithDelegate:(nullable id <MVSocketListenerDelegate>) delegate delegateQueue:(dispatch_queue_t) delegateQueue {
	if( ( self = [super init] ) ) {
		_delegate = delegate;
		_delegateQueue = delegateQueue;
		dispatch_queue_attr_t attributes = dispatch_queue_attr_make_with_autorelease_frequency( DISPATCH_QUEUE_SERIAL, DISPATCH_AUTORELEASE_FREQUENCY_WORK_ITEM );
		_queue = dispatch_queue_create_with_target( "info.colloquy.socket-listener", attributes, delegateQueue );
	}

	return self;
}

- (void) dealloc {
	if( _listener ) nw_listener_cancel( _listener );
}

#pragma mark -

- (void) startOnPort:(uint16_t) port {
	dispatch_async( _queue, ^{
		if( self->_listener ) return;

		nw_parameters_t parameters = nw_parameters_create_secure_tcp( NW_PARAMETERS_DISABLE_PROTOCOL, NW_PARAMETERS_DEFAULT_CONFIGURATION );
		// like SO_REUSEADDR, lets a port be reused right after the last connection on it
		nw_parameters_set_reuse_local_address( parameters, true );

		nw_listener_t listener = ( port ? nw_listener_create_with_port( [NSString stringWithFormat:@"%u", port].UTF8String, parameters ) : nw_listener_create( parameters ) );
		if( ! listener ) {
			[self _didFailWithError:nil];
			return;
		}

		self->_listener = listener;
		self->_started = NO;

		__weak __typeof__((self)) weakSelf = self;
		dispatch_queue_t queue = self->_queue;

		nw_listener_set_queue( listener, queue );
		nw_listener_set_state_changed_handler( listener, ^( nw_listener_state_t state, nw_error_t __nullable error ) {
			[weakSelf _listener:listener stateChangedTo:state error:error];
		} );
		nw_listener_set_new_connection_handler( listener, ^( nw_connection_t connection ) {
			__strong __typeof__((weakSelf)) strongSelf = weakSelf;
			if( ! strongSelf || ! [strongSelf _listener:listener didAcceptConnection:connection] ) {
				nw_connection_set_queue( connection, queue );
				nw_connection_cancel( connection );
			}
		} );
		nw_listener_start( listener );
	} );
}

- (void) stop {
	dispatch_async( _queue, ^{
		nw_listener_t listener = self->_listener;
		if( ! listener ) return;

		self->_listener = nil;
		nw_listener_cancel( listener );
	} );
}

#pragma mark -

- (void) _listener:(nw_listener_t) listener stateChangedTo:(nw_listener_state_t) state error:(nw_error_t __nullable) error {
	if( listener != _listener ) return;

	switch( state ) {
	case nw_listener_state_ready: {
		if( _started ) break;
		_started = YES;

		id <MVSocketListenerDelegate> delegate = self.delegate;
		if( [delegate respondsToSelector:@selector( socketListener:didStartOnPort: )] )
			[delegate socketListener:self didStartOnPort:nw_listener_get_port( listener )];
		break;
	}

	// Network.framework can leave a listener waiting when the port isn't available.
	// callers pick another port, so treat it as a failure
	case nw_listener_state_waiting:
	case nw_listener_state_failed:
		_listener = nil;
		nw_listener_cancel( listener );
		[self _didFailWithError:( error ? (__bridge_transfer NSError *) nw_error_copy_cf_error( error ) : nil )];
		break;

	default:
		break;
	}
}

- (void) _didFailWithError:(NSError *__nullable) error {
	id <MVSocketListenerDelegate> delegate = self.delegate;
	if( [delegate respondsToSelector:@selector( socketListener:didFailWithError: )] )
		[delegate socketListener:self didFailWithError:error];
}

- (BOOL) _listener:(nw_listener_t) listener didAcceptConnection:(nw_connection_t) accepted {
	id <MVSocketListenerDelegate> delegate = self.delegate;
	if( listener != _listener || ! [delegate respondsToSelector:@selector( socketListener:didAcceptConnection: )] )
		return NO;

	MVSocketConnection *connection = [[MVSocketConnection alloc] initWithDelegate:nil delegateQueue:_delegateQueue];
	[delegate socketListener:self didAcceptConnection:connection];
	[connection _startAcceptedConnection:accepted];

	return YES;
}
@end

NS_ASSUME_NONNULL_END

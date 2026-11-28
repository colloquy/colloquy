#import "MVChatPluginManager.h"

COLLOQUY_EXPORT
@interface JVPythonPluginLoader : NSObject <MVChatPlugin> {
	MVChatPluginManager *_manager;
}
- (void) loadPluginNamed:(NSString *) name;
@end

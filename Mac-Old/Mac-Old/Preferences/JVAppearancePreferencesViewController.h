#import <Cocoa/Cocoa.h>

@import MASPreferences;


@interface JVAppearancePreferencesViewController : NSViewController <MASPreferencesViewController>

- (void) selectStyleWithIdentifier:(NSString *) identifier;
- (void) selectEmoticonsWithIdentifier:(NSString *) identifier;

@end

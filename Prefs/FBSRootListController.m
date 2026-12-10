#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import "FBSPrefsStore.h"

@interface FBSRootListController : PSListController
@end

@implementation FBSRootListController

- (NSArray *)specifiers {
    if (!_specifiers) _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    return _specifiers;
}

- (id)readPreferenceValue:(PSSpecifier *)spec {
    return FBSLoadPrefs()[spec.properties[@"key"]] ?: spec.properties[@"default"];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)spec {
    NSMutableDictionary *d = FBSLoadPrefs();
    d[spec.properties[@"key"]] = value;
    FBSSavePrefs(d);
}

@end

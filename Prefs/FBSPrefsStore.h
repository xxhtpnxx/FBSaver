#import <Foundation/Foundation.h>
#import <rootless.h>

// Cài đặt ghi thẳng ra file trong /var/jb để các app (chạy trong sandbox)
// đọc được; cfprefsd không cho app sandbox đọc plist của Preferences.
#define FBS_PREFS_PATH ROOT_PATH_NS(@"/var/mobile/Library/Preferences/com.you.fbsaver.plist")

static inline NSMutableDictionary *FBSLoadPrefs(void) {
    return [NSMutableDictionary dictionaryWithContentsOfFile:FBS_PREFS_PATH] ?: [NSMutableDictionary dictionary];
}

static inline void FBSSavePrefs(NSDictionary *d) {
    [[NSFileManager defaultManager] createDirectoryAtPath:[FBS_PREFS_PATH stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES attributes:nil error:nil];
    [d writeToFile:FBS_PREFS_PATH atomically:YES];
}

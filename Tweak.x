// FBSaver — demo: nút nổi trong app Facebook, bấm để lưu mọi ảnh
// đang hiển thị trên màn hình (ví dụ lưới ảnh của một bài viết) vào Ảnh.
//
// Vì sao quét layer thay vì hook class của Facebook?
// App Facebook bị làm rối (obfuscate) và đổi tên class gần như mỗi bản,
// lại vẽ giao diện bằng ComponentKit nên ảnh thường nằm trong
// CALayer.contents, không phải UIImageView. Quét cây layer thì không phụ
// thuộc tên class, nên khó hỏng khi Facebook cập nhật.

#import <UIKit/UIKit.h>
#import <Photos/Photos.h>

static const CGFloat kMinSide = 100.0; // bỏ qua avatar, icon nhỏ

#pragma mark - Quét ảnh

static void FBSCollect(CALayer *layer, CALayer *root, CGRect screen,
                       NSMutableArray<UIImage *> *out, NSMutableSet *seen) {
    if (layer.hidden || layer.opacity < 0.01) return;

    id contents = layer.contents;
    if (contents && CFGetTypeID((__bridge CFTypeRef)contents) == CGImageGetTypeID()) {
        CGImageRef cg = (__bridge CGImageRef)contents;
        CGRect r = [layer convertRect:layer.bounds toLayer:root];
        BOOL bigOnScreen = CGRectIntersectsRect(r, screen) &&
                           r.size.width >= kMinSide && r.size.height >= kMinSide;
        NSValue *key = [NSValue valueWithPointer:cg];
        if (bigOnScreen && ![seen containsObject:key]) {
            [seen addObject:key];
            [out addObject:[UIImage imageWithCGImage:cg]];
        }
    }
    for (CALayer *sub in layer.sublayers)
        FBSCollect(sub, root, screen, out, seen);
}

static NSArray<UIImage *> *FBSVisibleImages(UIWindowScene *scene, UIWindow *skip) {
    NSMutableArray *out = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    for (UIWindow *w in scene.windows) {
        if (w == skip || w.hidden) continue;
        FBSCollect(w.layer, w.layer, w.bounds, out, seen);
    }
    return out;
}

#pragma mark - Cửa sổ nổi (chỉ nhận chạm ở nút)

@interface FBSOverlayWindow : UIWindow
@property (nonatomic, strong) UIButton *button;
@end

@implementation FBSOverlayWindow
- (UIView *)hitTest:(CGPoint)p withEvent:(UIEvent *)e {
    UIView *v = [super hitTest:p withEvent:e];
    return (v == self || v == self.rootViewController.view) ? nil : v;
}

- (void)toast:(NSString *)text {
    UILabel *l = [UILabel new];
    l.text = [NSString stringWithFormat:@"  %@  ", text];
    l.textColor = UIColor.whiteColor;
    l.backgroundColor = [UIColor colorWithWhite:0 alpha:0.75];
    l.font = [UIFont boldSystemFontOfSize:14];
    l.layer.cornerRadius = 10;
    l.clipsToBounds = YES;
    [l sizeToFit];
    l.frame = CGRectInset(l.frame, 0, -8);
    l.center = CGPointMake(self.bounds.size.width / 2, self.bounds.size.height - 140);
    [self.rootViewController.view addSubview:l];
    [UIView animateWithDuration:0.3 delay:1.5 options:0
                     animations:^{ l.alpha = 0; }
                     completion:^(BOOL f) { [l removeFromSuperview]; }];
}

- (void)drag:(UIPanGestureRecognizer *)g {
    CGPoint t = [g translationInView:self];
    g.view.center = CGPointMake(g.view.center.x + t.x, g.view.center.y + t.y);
    [g setTranslation:CGPointZero inView:self];
}

- (void)saveTapped {
    NSArray<UIImage *> *imgs = FBSVisibleImages(self.windowScene, self);
    if (imgs.count == 0) { [self toast:@"Không thấy ảnh nào"]; return; }

    [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly
                                               handler:^(PHAuthorizationStatus s) {
        if (s != PHAuthorizationStatusAuthorized && s != PHAuthorizationStatusLimited) {
            dispatch_async(dispatch_get_main_queue(), ^{ [self toast:@"Chưa cấp quyền Ảnh"]; });
            return;
        }
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            for (UIImage *img in imgs)
                [PHAssetChangeRequest creationRequestForAssetFromImage:img];
        } completionHandler:^(BOOL ok, NSError *err) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self toast:ok ? [NSString stringWithFormat:@"Đã lưu %lu ảnh", (unsigned long)imgs.count]
                               : @"Lưu thất bại"];
            });
        }];
    }];
}
@end

#pragma mark - Khởi tạo

static FBSOverlayWindow *gOverlay;

static void FBSInstall(void) {
    if (gOverlay) return;
    UIWindowScene *scene = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes)
        if ([s isKindOfClass:UIWindowScene.class] &&
            s.activationState == UISceneActivationStateForegroundActive) {
            scene = (UIWindowScene *)s; break;
        }
    if (!scene) return;

    gOverlay = [[FBSOverlayWindow alloc] initWithWindowScene:scene];
    gOverlay.windowLevel = UIWindowLevelAlert + 1;
    gOverlay.backgroundColor = UIColor.clearColor;
    UIViewController *vc = [UIViewController new];
    vc.view.backgroundColor = UIColor.clearColor;
    gOverlay.rootViewController = vc;

    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.frame = CGRectMake(gOverlay.bounds.size.width - 64, gOverlay.bounds.size.height * 0.6, 48, 48);
    b.backgroundColor = [UIColor colorWithRed:0.09 green:0.47 blue:0.95 alpha:0.9];
    b.tintColor = UIColor.whiteColor;
    b.layer.cornerRadius = 24;
    [b setImage:[UIImage systemImageNamed:@"square.and.arrow.down.on.square"] forState:UIControlStateNormal];
    [b addTarget:gOverlay action:@selector(saveTapped) forControlEvents:UIControlEventTouchUpInside];
    [b addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:gOverlay action:@selector(drag:)]];
    [vc.view addSubview:b];
    gOverlay.button = b;

    gOverlay.hidden = NO;
}

%ctor {
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                      object:nil queue:NSOperationQueue.mainQueue
                                                  usingBlock:^(NSNotification *n) { FBSInstall(); }];
}

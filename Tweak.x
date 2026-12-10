// FBSaver — nút nổi trong app Facebook, bấm để lưu các ảnh của bài viết
// đang xem vào app Ảnh và/hoặc copy vào bộ nhớ tạm.
//
// App Facebook bị obfuscate và đổi tên class liên tục, giao diện vẽ bằng
// ComponentKit (ảnh nằm trong CALayer.contents), nên tweak quét cây layer
// thay vì hook class của Facebook.

#import <UIKit/UIKit.h>
#import <Photos/Photos.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <rootless.h>

#define FBS_PREFS_PATH ROOT_PATH_NS(@"/var/mobile/Library/Preferences/com.you.fbsaver.plist")

static const CGFloat kMinSide = 100.0;   // bỏ qua avatar, icon nhỏ
static const CGFloat kGridGap = 8.0;     // khoảng cách tối đa giữa các ô ảnh trong lưới
// Zalo: mỗi ảnh của album là một ô tin nhắn riêng → gom theo khoảng cách, không theo ô
static BOOL gIsZalo;

#pragma mark - Cài đặt

static NSDictionary *FBSPrefs(void) {
    return [NSDictionary dictionaryWithContentsOfFile:FBS_PREFS_PATH] ?: @{};
}

static BOOL FBSBool(NSDictionary *p, NSString *key, BOOL def) {
    id v = p[key];
    return v ? [v boolValue] : def;
}

#pragma mark - Quét ảnh

@interface FBSHit : NSObject
@property (nonatomic, strong) UIImage *image;
@property (nonatomic, weak) CALayer *layer;
@property (nonatomic, weak) UIWindow *window;
@property (nonatomic) CGRect rect; // toạ độ trong window
@property (nonatomic, weak) UIView *cell; // ô chứa ảnh (tin nhắn / bài viết) nếu có
@end
@implementation FBSHit
@end

static UIView *FBSOwnerView(CALayer *l);

// Ảnh gần như toàn trắng / một màu (nền bong bóng chat, khung tin chữ Zalo vẽ thành ảnh)
static BOOL FBSIsBlankish(CGImageRef cg) {
    const int N = 32;
    uint8_t *px = calloc(N * N * 4, 1);
    if (!px) return NO;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(px, N, N, 8, N * 4, cs, kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (!ctx) { free(px); return NO; }
    CGContextSetFillColorWithColor(ctx, UIColor.whiteColor.CGColor); // vùng trong suốt tính là trắng
    CGContextFillRect(ctx, CGRectMake(0, 0, N, N));
    CGContextDrawImage(ctx, CGRectMake(0, 0, N, N), cg);
    CGContextRelease(ctx);
    int white = 0;
    double sum = 0, sum2 = 0, sat = 0;
    for (int i = 0; i < N * N; i++) {
        int r = px[i * 4], g = px[i * 4 + 1], b = px[i * 4 + 2];
        if (r > 230 && g > 230 && b > 230) white++;
        double l = 0.299 * r + 0.587 * g + 0.114 * b;
        sum += l; sum2 += l * l;
        sat += MAX(r, MAX(g, b)) - MIN(r, MIN(g, b));
    }
    free(px);
    double n = N * N, mean = sum / n, sd = sqrt(MAX(0, sum2 / n - mean * mean));
    double wf = white / n, avgSat = sat / n;
    (void)avgSat;
    // chỉ bỏ ảnh chắc chắn trống: một màu, hoặc gần như toàn trắng
    return sd < 6 || wf > 0.85;
}

// Bỏ ảnh bị một ảnh khác vẽ đè gần trùng (ảnh nền phía sau ảnh thật)
static void FBSDropCovered(NSMutableArray<FBSHit *> *hits) {
    NSMutableIndexSet *drop = [NSMutableIndexSet indexSet];
    for (NSUInteger i = 0; i < hits.count; i++)
        for (NSUInteger j = i + 1; j < hits.count; j++) {
            CGRect a = hits[i].rect, b = hits[j].rect, x = CGRectIntersection(a, b);
            if (CGRectIsNull(x)) continue;
            CGFloat ix = x.size.width * x.size.height;
            CGFloat small = MIN(a.size.width * a.size.height, b.size.width * b.size.height);
            if (small > 0 && ix / small > 0.8) [drop addIndex:i]; // j vẽ sau → nằm trên
        }
    [hits removeObjectsAtIndexes:drop];
}

// Ô của bảng/lưới chứa view (mỗi phần bài viết Facebook là một ô).
// Zalo: album là một lưới nhỏ (mỗi ảnh một ô con) nằm trong MỘT dòng tin nhắn
// → lấy ô ngoài cùng để cả album thành một nhóm, tin chữ là dòng khác.
static UIView *FBSCellOf(UIView *v) {
    UIView *found = nil;
    for (; v; v = v.superview)
        if ([v isKindOfClass:UITableViewCell.class] || [v isKindOfClass:UICollectionViewCell.class]) {
            if (!gIsZalo) return v;
            found = v;
        }
    return found;
}

static void FBSCollect(CALayer *layer, UIWindow *w, NSMutableArray<FBSHit *> *out, NSMutableSet *seen) {
    if (layer.hidden || layer.opacity < 0.01) return;

    id contents = layer.contents;
    if (contents && CFGetTypeID((__bridge CFTypeRef)contents) == CGImageGetTypeID()) {
        CGImageRef cg = (__bridge CGImageRef)contents;
        CGRect r = [layer convertRect:layer.bounds toLayer:w.layer];
        CGRect vis = CGRectIntersection(r, w.bounds);
        BOOL big = r.size.width >= kMinSide && r.size.height >= kMinSide;
        // phải nằm trong màn hình ít nhất một nửa
        BOOL onScreen = !CGRectIsNull(vis) &&
            vis.size.width * vis.size.height >= 0.5 * r.size.width * r.size.height;
        NSValue *key = [NSValue valueWithPointer:cg];
        UIView *ov = gIsZalo ? FBSOwnerView(layer) : nil;
        BOOL zaloOK = !gIsZalo || (([ov isKindOfClass:UIImageView.class] ||
                                    [NSStringFromClass(ov.class) containsString:@"ImageView"]) && !FBSIsBlankish(cg));
        if (big && onScreen && ![seen containsObject:key] && zaloOK) {
            [seen addObject:key];
            FBSHit *h = [FBSHit new];
            h.image = [UIImage imageWithCGImage:cg];
            h.layer = layer;
            h.window = w;
            h.rect = r;
            h.cell = FBSCellOf(FBSOwnerView(layer));
            [out addObject:h];
        }
    }
    for (CALayer *sub in layer.sublayers) FBSCollect(sub, w, out, seen);
}

static UIView *FBSOwnerView(CALayer *l) {
    for (; l; l = l.superlayer)
        if ([l.delegate isKindOfClass:UIView.class]) return (UIView *)l.delegate;
    return nil;
}

// Ảnh có thật sự nằm trên cùng không (không bị màn hình khác che, ví dụ
// trang cá nhân có ảnh bìa nằm phía sau bài viết đang mở).
static BOOL FBSOnTop(FBSHit *h) {
    CGRect vis = CGRectIntersection(h.rect, h.window.bounds);
    UIView *hit = [h.window hitTest:CGPointMake(CGRectGetMidX(vis), CGRectGetMidY(vis)) withEvent:nil];
    UIView *owner = FBSOwnerView(h.layer);
    if (!hit || !owner) return YES;
    return hit == owner || [hit isDescendantOfView:owner] || [owner isDescendantOfView:hit];
}

// Gom các ảnh sát nhau thành cụm (lưới ảnh của bài viết), rồi chọn cụm:
// - có điểm neo (chỗ vừa bấm nút "…"): cụm nằm ngay dưới điểm đó
// - không có: cụm nhiều ảnh nhất; hoà thì cụm gần giữa màn hình nhất
static NSArray<FBSHit *> *FBSPostCluster(NSArray<FBSHit *> *hits, CGRect screen, CGPoint anchor) {
    BOOL useAnchor = !isnan(anchor.x);
    if (useAnchor && hits.count == 1) return hits;
    NSUInteger n = hits.count;
    if (n < 2) return hits;

    NSMutableArray<NSNumber *> *parent = [NSMutableArray arrayWithCapacity:n];
    for (NSUInteger i = 0; i < n; i++) [parent addObject:@(i)];
    NSUInteger (^find)(NSUInteger) = ^NSUInteger(NSUInteger x) {
        while (parent[x].unsignedIntegerValue != x) x = parent[x].unsignedIntegerValue;
        return x;
    };
    for (NSUInteger i = 0; i < n; i++)
        for (NSUInteger j = i + 1; j < n; j++)
            if (hits[i].window == hits[j].window &&
                // khác ô (tin nhắn/bài khác), hoặc một ảnh có ô một ảnh không (ảnh bìa,
                // ảnh nền ở thanh tiêu đề) thì không gộp
                hits[i].cell == hits[j].cell &&
                CGRectIntersectsRect(CGRectInset(hits[i].rect, -kGridGap, -kGridGap), hits[j].rect))
                parent[find(i)] = @(find(j));

    NSMutableDictionary<NSNumber *, NSMutableArray<FBSHit *> *> *groups = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < n; i++) {
        NSNumber *k = @(find(i));
        if (!groups[k]) groups[k] = [NSMutableArray array];
        [groups[k] addObject:hits[i]];
    }

    CGPoint c = CGPointMake(CGRectGetMidX(screen), CGRectGetMidY(screen));
    NSArray<FBSHit *> *best = nil;
    CGFloat bestDist = CGFLOAT_MAX;
    for (NSArray<FBSHit *> *g in groups.allValues) {
        CGRect u = CGRectNull;
        for (FBSHit *h in g) u = CGRectUnion(u, h.rect);
        if (useAnchor) {
            CGFloat d = CGRectContainsPoint(u, anchor) ? -1 : CGRectGetMinY(u) >= anchor.y - 30 ? fabs(CGRectGetMinY(u) - anchor.y)
                                                         : 10000 + (anchor.y - CGRectGetMaxY(u));
            if (!best || d < bestDist) { best = g; bestDist = d; }
            continue;
        }
        CGFloat d = hypot(CGRectGetMidX(u) - c.x, CGRectGetMidY(u) - c.y);
        if (!best || g.count > best.count || (g.count == best.count && d < bestDist)) {
            best = g;
            bestDist = d;
        }
    }
    return best;
}

// anchor = (NAN, NAN) nếu không có điểm neo. Có điểm neo thì bỏ bước kiểm
// tra bị che, vì lúc đó menu "…" sắp phủ lên bài viết.
static NSArray<FBSHit *> *FBSFindHits(UIWindowScene *scene, UIWindow *skip, BOOL postOnly, CGPoint anchor) {
    NSMutableArray<FBSHit *> *hits = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    CGRect screen = CGRectZero;
    for (UIWindow *w in scene.windows) {
        if (w == skip || w.hidden) continue;
        if (CGRectIsEmpty(screen)) screen = w.bounds;
        FBSCollect(w.layer, w, hits, seen);
    }
    if (gIsZalo) FBSDropCovered(hits);

    NSArray<FBSHit *> *picked = hits;
    if (postOnly) {
        NSMutableArray *top = [NSMutableArray array];
        for (FBSHit *h in hits) if (!isnan(anchor.x) || FBSOnTop(h)) [top addObject:h];
        // màn hình có ảnh nằm trong ô (bảng tin, tin nhắn) → bỏ mọi ảnh không thuộc ô nào
        // (ảnh bìa nhóm/trang cá nhân nằm sau thanh tiêu đề) TRƯỚC khi chọn bài
        BOOL anyCell = NO;
        for (FBSHit *h in top) if (h.cell) { anyCell = YES; break; }
        if (anyCell) [top filterUsingPredicate:
                      [NSPredicate predicateWithBlock:^BOOL(FBSHit *h, id b) { return h.cell != nil; }]];
        picked = FBSPostCluster(top, screen, anchor);
    }

    // thứ tự đọc: trên xuống dưới, trái sang phải
    picked = [picked sortedArrayUsingComparator:^NSComparisonResult(FBSHit *a, FBSHit *b) {
        CGFloat dy = CGRectGetMinY(a.rect) - CGRectGetMinY(b.rect);
        if (fabs(dy) > 8) return dy < 0 ? NSOrderedAscending : NSOrderedDescending;
        CGFloat dx = CGRectGetMinX(a.rect) - CGRectGetMinX(b.rect);
        return dx < 0 ? NSOrderedAscending : (dx > 0 ? NSOrderedDescending : NSOrderedSame);
    }];
    return picked;
}

#pragma mark - Ảnh ẩn sau ô "+N"

// "+3", "Có 3 ảnh khác trong bài viết này.", "3 more photos"
static NSInteger FBSPlusNumber(NSString *t) {
    if (t.length == 0 || t.length > 80) return 0;
    static NSArray<NSRegularExpression *> *res;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        res = @[[NSRegularExpression regularExpressionWithPattern:@"^\\s*\\+\\s*(\\d{1,3})\\s*$" options:0 error:nil],
                [NSRegularExpression regularExpressionWithPattern:@"(\\d{1,3})\\s+(?:ảnh|hình|photo|picture)s?\\s+(?:khác|more|other)"
                                                          options:NSRegularExpressionCaseInsensitive error:nil],
                [NSRegularExpression regularExpressionWithPattern:@"(\\d{1,3})\\s+(?:more|other)\\s+(?:photo|picture)"
                                                          options:NSRegularExpressionCaseInsensitive error:nil]];
    });
    for (NSRegularExpression *re in res) {
        NSTextCheckingResult *m = [re firstMatchInString:t options:0 range:NSMakeRange(0, t.length)];
        if (m) return [[t substringWithRange:[m rangeAtIndex:1]] integerValue];
    }
    return 0;
}

static NSInteger FBSFindPlus(UIView *v, CGRect area, int depth) {
    if (!v || v.hidden || depth > 80) return 0;
    NSString *t = [v isKindOfClass:UILabel.class] ? ((UILabel *)v).text : nil;
    NSInteger n = FBSPlusNumber(t) ?: FBSPlusNumber(v.accessibilityLabel);
    if (n) {
        CGRect r = [v convertRect:v.bounds toView:nil];
        if (CGRectContainsPoint(area, CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r)))) return n;
    }
    for (UIView *sub in v.subviews) {
        NSInteger k = FBSFindPlus(sub, area, depth + 1);
        if (k) return k;
    }
    return 0;
}

// Số ảnh ẩn sau ô "+N" (ô cuối của lưới); 0 nếu không thấy
static NSInteger FBSHiddenCount(NSArray<FBSHit *> *hits) {
    FBSHit *last = hits.lastObject;
    UIView *root = last.cell ?: last.window; // tìm trong ô của bài cho nhanh
    return root ? FBSFindPlus(root, last.rect, 0) : 0;
}

// Gọi thẳng hành động của một cử chỉ chạm (Facebook mở ảnh bằng UITapGestureRecognizer)
static BOOL FBSFireTap(UIGestureRecognizer *g) {
    Ivar iv = class_getInstanceVariable(UIGestureRecognizer.class, "_targets");
    if (!iv) return NO;
    NSArray *targets = object_getIvar(g, iv);
    BOOL fired = NO;
    for (id t in targets) {
        Ivar ti = class_getInstanceVariable([t class], "_target");
        Ivar ai = class_getInstanceVariable([t class], "_action");
        if (!ti || !ai) continue;
        id target = object_getIvar(t, ti);
        SEL action = *(SEL *)((uint8_t *)(__bridge void *)t + ivar_getOffset(ai));
        if (target && action && [target respondsToSelector:action]) {
            ((void (*)(id, SEL, id))objc_msgSend)(target, action, g);
            fired = YES;
        }
    }
    return fired;
}

// Thử mở trình xem ảnh bằng cách "bấm" ô ảnh đầu tiên: trợ năng, UIControl, rồi cử chỉ
// chạm 1 lần (bỏ qua chạm 2 lần = thả tim). Dừng trước ô bảng tin để không mở cả bài.
static BOOL FBSTryOpenTile(FBSHit *h) {
    UIView *v = FBSOwnerView(h.layer);
    for (int i = 0; v && i < 8; i++, v = v.superview) {
        if ([v isKindOfClass:UICollectionViewCell.class] || [v isKindOfClass:UITableViewCell.class]) break;
        if ([v accessibilityActivate]) return YES;
        if ([v isKindOfClass:UIControl.class]) {
            [(UIControl *)v sendActionsForControlEvents:UIControlEventTouchUpInside];
            return YES;
        }
        for (UIGestureRecognizer *g in v.gestureRecognizers) {
            if (![g isKindOfClass:UITapGestureRecognizer.class] || !g.enabled) continue;
            if (((UITapGestureRecognizer *)g).numberOfTapsRequired != 1) continue;
            if (FBSFireTap(g)) return YES;
        }
    }
    return NO;
}

#pragma mark - Trình xem ảnh toàn màn hình (lướt ngang)

// Ảnh lớn nhất đang nằm trọn trong khung lướt
static FBSHit *FBSCenterImage(UIScrollView *sv) {
    UIWindow *w = sv.window;
    if (!w) return nil;
    NSMutableArray<FBSHit *> *hits = [NSMutableArray array];
    FBSCollect(sv.layer, w, hits, [NSMutableSet set]);
    CGRect frame = [sv convertRect:sv.bounds toView:nil];
    FBSHit *best = nil;
    CGFloat bestArea = 0;
    for (FBSHit *h in hits) {
        CGRect vis = CGRectIntersection(h.rect, frame);
        if (CGRectIsNull(vis)) continue;
        CGFloat area = vis.size.width * vis.size.height;
        if (area < 0.8 * h.rect.size.width * h.rect.size.height) continue;
        if (h.rect.size.width < frame.size.width * 0.6) continue;
        if (area > bestArea) { best = h; bestArea = area; }
    }
    return best;
}

// Khung lướt ngang toàn màn hình đang nằm ở giữa màn hình (trình xem ảnh của
// Facebook, Zalo, Messenger, carousel Instagram...), có ảnh lớn ở giữa
static UIScrollView *FBSGalleryScrollView(UIWindowScene *scene, UIWindow *skip) {
    NSArray<UIWindow *> *wins = [scene.windows sortedArrayUsingComparator:^NSComparisonResult(UIWindow *a, UIWindow *b) {
        return a.windowLevel > b.windowLevel ? NSOrderedAscending : (a.windowLevel < b.windowLevel ? NSOrderedDescending : NSOrderedSame);
    }];
    for (UIWindow *w in wins) {
        if (w == skip || w.hidden || w.alpha < 0.01) continue;
        CGSize S = w.bounds.size;
        UIView *hit = [w hitTest:CGPointMake(S.width / 2, S.height / 2) withEvent:nil];
        if (!hit) continue;
        for (UIView *v = hit; v; v = v.superview) {
            if (![v isKindOfClass:UIScrollView.class]) continue;
            UIScrollView *sv = (UIScrollView *)v;
            CGSize b = sv.bounds.size;
            // gặp khung lướt dọc trước (bảng tin, danh sách tin nhắn) → không phải trình xem ảnh
            if (sv.contentSize.height > b.height * 1.2 && b.height >= S.height * 0.45) return nil;
            NSString *cls = NSStringFromClass(sv.class);
            if ([cls containsString:@"SlidingPanel"]) return nil; // khung menu bên của Facebook
            BOOL queuing = [cls containsString:@"Queuing"];        // UIPageViewController
            if (b.width >= S.width * 0.9 && b.height >= S.height * 0.45 &&
                (queuing || sv.contentSize.width >= b.width * 1.5)) {
                FBSHit *c = FBSCenterImage(sv);
                if (c && c.rect.size.width >= b.width * 0.9) return sv; // ảnh gần full ngang
            }
        }
        return nil; // chỉ xét cửa sổ trên cùng
    }
    return nil;
}

static UIPageViewController *FBSPageVC(UIView *v) {
    for (UIResponder *r = v; r; r = r.nextResponder)
        if ([r isKindOfClass:UIPageViewController.class]) return (UIPageViewController *)r;
    return nil;
}

#pragma mark - Trang ảnh xếp dọc ("Bài viết của …")

// Các ảnh gần full ngang đang nằm (gần) trọn trong khung lướt dọc
static NSArray<FBSHit *> *FBSWideImages(UIScrollView *sv) {
    UIWindow *w = sv.window;
    if (!w) return @[];
    NSMutableArray<FBSHit *> *hits = [NSMutableArray array];
    FBSCollect(sv.layer, w, hits, [NSMutableSet set]);
    CGRect frame = [sv convertRect:sv.bounds toView:nil];
    NSMutableArray *out = [NSMutableArray array];
    for (FBSHit *h in hits) {
        if (h.rect.size.width < frame.size.width * 0.75) continue; // cho phép có lề hai bên
        CGRect vis = CGRectIntersection(h.rect, frame);
        if (CGRectIsNull(vis)) continue;
        // hiện được phần lớn ảnh, hoặc ảnh cao hơn khung thì chiếm phần lớn khung
        if (vis.size.height < h.rect.size.height * 0.6 && vis.size.height < frame.size.height * 0.7) continue;
        [out addObject:h];
    }
    return out;
}

// Khung lướt dọc ở giữa màn hình có ảnh gần full ngang
static UIScrollView *FBSPhotoListScrollView(UIWindowScene *scene, UIWindow *skip) {
    for (UIWindow *w in scene.windows) {
        if (w == skip || w.hidden || w.alpha < 0.01) continue;
        CGSize S = w.bounds.size;
        UIView *hit = [w hitTest:CGPointMake(S.width / 2, S.height / 2) withEvent:nil];
        for (UIView *v = hit; v; v = v.superview) {
            if (![v isKindOfClass:UIScrollView.class]) continue;
            UIScrollView *sv = (UIScrollView *)v;
            if (sv.bounds.size.width < S.width * 0.9 || sv.bounds.size.height < S.height * 0.45) continue;
            if (sv.contentSize.height <= sv.bounds.size.height) continue;
            if (FBSWideImages(sv).count) return sv;
            return nil;
        }
    }
    return nil;
}

static BOOL FBSHasTitle(UIView *v, int depth) {
    if (!v || v.hidden || depth > 30) return NO;
    NSString *t = [v isKindOfClass:UILabel.class] ? ((UILabel *)v).text : v.accessibilityLabel;
    if (t.length && t.length < 80) {
        CGRect r = [v convertRect:v.bounds toView:nil];
        NSString *low = t.lowercaseString;
        if (CGRectGetMinY(r) < 140 && ([low hasPrefix:@"bài viết của"] || [low hasSuffix:@"'s post"])) return YES;
    }
    for (UIView *sub in v.subviews) if (FBSHasTitle(sub, depth + 1)) return YES;
    return NO;
}

// Đang ở trang "Bài viết của …" (ảnh của một bài xếp dọc)
static BOOL FBSIsPostPhotoPage(UIWindowScene *scene, UIWindow *skip) {
    for (UIWindow *w in scene.windows)
        if (w != skip && !w.hidden && FBSHasTitle(w, 0)) return YES;
    return NO;
}


#pragma mark - Chẩn đoán (giữ lâu nút nổi → copy thông tin vào bộ nhớ tạm)

static NSString *FBSRectStr(CGRect r) {
    return [NSString stringWithFormat:@"(%.0f,%.0f %.0fx%.0f)", r.origin.x, r.origin.y, r.size.width, r.size.height];
}

static NSString *FBSViewStr(UIView *v) {
    NSMutableString *m = [NSMutableString stringWithFormat:@"%@ %@", NSStringFromClass(v.class),
                          FBSRectStr([v convertRect:v.bounds toView:nil])];
    if ([v isKindOfClass:UIScrollView.class]) {
        UIScrollView *sv = (UIScrollView *)v;
        [m appendFormat:@" content=%.0fx%.0f off=%.0f,%.0f paging=%d", sv.contentSize.width, sv.contentSize.height,
         sv.contentOffset.x, sv.contentOffset.y, sv.pagingEnabled];
    }
    if (v.accessibilityLabel.length) [m appendFormat:@" ax=\"%@\"", [v.accessibilityLabel substringToIndex:MIN(40, v.accessibilityLabel.length)]];
    UIResponder *r = v.nextResponder;
    if ([r isKindOfClass:UIViewController.class]) [m appendFormat:@" vc=%@", NSStringFromClass(r.class)];
    return m;
}

static void FBSDiagTexts(UIView *v, NSMutableArray *out, int depth) {
    if (!v || v.hidden || depth > 80 || out.count > 40) return;
    NSString *t = [v isKindOfClass:UILabel.class] ? ((UILabel *)v).text : nil;
    NSString *ax = v.accessibilityLabel;
    for (NSString *x in @[t ?: @"", ax ?: @""])
        if ([x hasPrefix:@"+"] || [x containsString:@"ảnh"] || [x containsString:@"photo"])
            [out addObject:[NSString stringWithFormat:@"  \"%@\" %@ %@", [x substringToIndex:MIN(50, x.length)],
                            NSStringFromClass(v.class), FBSRectStr([v convertRect:v.bounds toView:nil])]];
    for (UIView *sub in v.subviews) FBSDiagTexts(sub, out, depth + 1);
}

static void FBSDiagScrolls(UIView *v, NSMutableArray *out, CGSize S, int depth) {
    if (!v || v.hidden || depth > 80 || out.count > 30) return;
    if ([v isKindOfClass:UIScrollView.class] && v.bounds.size.width >= S.width * 0.5 && v.bounds.size.height >= S.height * 0.2)
        [out addObject:[@"  " stringByAppendingString:FBSViewStr(v)]];
    for (UIView *sub in v.subviews) FBSDiagScrolls(sub, out, S, depth + 1);
}

static NSString *FBSDiag(UIWindowScene *scene, UIWindow *skip) {
    NSMutableString *d = [NSMutableString string];
    NSBundle *mb = NSBundle.mainBundle;
    [d appendFormat:@"FBSaver diag | %@ %@ | iOS %@\n", mb.bundleIdentifier,
     mb.infoDictionary[@"CFBundleShortVersionString"], UIDevice.currentDevice.systemVersion];
    for (UIWindow *w in scene.windows) {
        if (w == skip) continue;
        [d appendFormat:@"\nWINDOW %@ level=%.0f hidden=%d key=%d\n", NSStringFromClass(w.class), w.windowLevel, w.hidden, w.isKeyWindow];
        if (w.hidden) continue;
        UIViewController *vc = w.rootViewController;
        NSMutableString *chain = [NSMutableString string];
        for (; vc; vc = vc.presentedViewController) [chain appendFormat:@"%@ > ", NSStringFromClass(vc.class)];
        [d appendFormat:@"VCs: %@\n", chain];

        CGSize S = w.bounds.size;
        UIView *hit = [w hitTest:CGPointMake(S.width / 2, S.height / 2) withEvent:nil];
        [d appendString:@"CENTER chain:\n"];
        int i = 0;
        for (UIView *v = hit; v && i < 45; v = v.superview, i++) [d appendFormat:@"  %@\n", FBSViewStr(v)];

        NSMutableArray *sc = [NSMutableArray array];
        FBSDiagScrolls(w, sc, S, 0);
        [d appendFormat:@"SCROLLS:\n%@\n", [sc componentsJoinedByString:@"\n"]];

        NSMutableArray<FBSHit *> *hits = [NSMutableArray array];
        FBSCollect(w.layer, w, hits, [NSMutableSet set]);
        [d appendFormat:@"IMAGES (%lu):\n", (unsigned long)hits.count];
        for (FBSHit *h in hits) {
            UIView *o = FBSOwnerView(h.layer);
            [d appendFormat:@"  %@ px=%zux%zu owner=%@ cell=%@ top=%d\n", FBSRectStr(h.rect),
             CGImageGetWidth(h.image.CGImage), CGImageGetHeight(h.image.CGImage),
             NSStringFromClass(o.class), h.cell ? NSStringFromClass(h.cell.class) : @"-", FBSOnTop(h)];
        }
        NSMutableArray *tx = [NSMutableArray array];
        FBSDiagTexts(w, tx, 0);
        [d appendFormat:@"TEXTS:\n%@\n", [tx componentsJoinedByString:@"\n"]];
    }
    UIScrollView *g = FBSGalleryScrollView(scene, skip);
    [d appendFormat:@"\nGALLERY: %@\n", g ? FBSViewStr(g) : @"none"];
    return d;
}

#pragma mark - Cửa sổ nổi (chỉ nhận chạm ở nút)

@interface FBSOverlayWindow : UIWindow
@property (nonatomic, strong) UIButton *button;
@property (nonatomic) NSInteger positionMode;
@property (nonatomic, strong) UIButton *menuChip;
@property (nonatomic) NSInteger menuCount;     // số ảnh hiện trên nút menu; -1: trình xem ảnh
@property (nonatomic) CGPoint menuAnchor;
@property (nonatomic, weak) UIView *menuView;  // một dòng chữ của menu, để đóng menu
@property (nonatomic) BOOL busy;
@property (nonatomic) int endTries; // số lần đợi thêm khi tưởng đã tới ảnh cuối
@property (nonatomic, strong) UILabel *progress;
- (void)applyPrefs:(NSDictionary *)p;
- (void)saveTapped;
- (void)runWithAnchor:(CGPoint)anchor;
- (void)runWithAnchor:(CGPoint)anchor allowOpen:(BOOL)allowOpen;
- (void)saveImages:(NSArray<UIImage *> *)imgs;
- (void)saveImages:(NSArray<UIImage *> *)imgs note:(NSString *)note;
- (void)runList:(UIScrollView *)sv expected:(NSInteger)expected;
- (void)showMenuChipAboveY:(CGFloat)y;
- (void)hideMenuChip;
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
    l.numberOfLines = 0;
    l.textAlignment = NSTextAlignmentCenter;
    l.layer.cornerRadius = 10;
    l.clipsToBounds = YES;
    CGSize sz = [l sizeThatFits:CGSizeMake(self.bounds.size.width - 48, CGFLOAT_MAX)];
    l.frame = CGRectMake(0, 0, MIN(sz.width, self.bounds.size.width - 48) + 8, sz.height + 16);
    l.center = CGPointMake(self.bounds.size.width / 2, self.bounds.size.height - 140);
    [self.rootViewController.view addSubview:l];
    [UIView animateWithDuration:0.3 delay:(text.length > 40 ? 3.5 : 1.8) options:0
                     animations:^{ l.alpha = 0; }
                     completion:^(BOOL f) { [l removeFromSuperview]; }];
}

- (void)diagPressed:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    UIPasteboard.generalPasteboard.string = FBSDiag(self.windowScene, self);
    [self toast:@"Đã copy thông tin chẩn đoán, dán gửi cho người hỗ trợ"];
}

- (void)toast:(NSString *)text note:(NSString *)note {
    [self toast:note ? [text stringByAppendingFormat:@"\n%@", note] : text];
}

- (void)drag:(UIPanGestureRecognizer *)g {
    CGPoint t = [g translationInView:self];
    CGFloat half = g.view.bounds.size.width / 2;
    CGFloat x = MAX(half, MIN(self.bounds.size.width - half, g.view.center.x + t.x));
    CGFloat y = g.view.center.y;
    if (self.positionMode != 1) // chế độ Dynamic Island: chỉ kéo ngang
        y = MAX(half, MIN(self.bounds.size.height - half, y + t.y));
    g.view.center = CGPointMake(x, y);
    [g setTranslation:CGPointZero inView:self];
}

// Áp dụng kích thước, độ mờ, vị trí từ cài đặt
- (void)applyPrefs:(NSDictionary *)p {
    UIButton *b = self.button;
    CGFloat size  = MAX(24, MIN(80, [(p[@"buttonSize"] ?: @40) doubleValue]));
    CGFloat alpha = MAX(0.1, MIN(1, [(p[@"buttonAlpha"] ?: @0.9) doubleValue]));
    NSInteger mode = [p[@"positionMode"] integerValue]; // 0: tự do, 1: dưới Dynamic Island

    CGPoint c = b.center;
    b.bounds = CGRectMake(0, 0, size, size);
    b.layer.cornerRadius = size / 2;
    b.alpha = alpha;
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:size * 0.45];
    // Mẫu 3: ảnh có mũi tên tải xuống (SF Symbol có từ iOS 16, iOS 15 dùng icon dự phòng)
    UIImage *icon = [UIImage systemImageNamed:@"photo.badge.arrow.down" withConfiguration:cfg]
                 ?: [UIImage systemImageNamed:@"square.and.arrow.down" withConfiguration:cfg];
    [b setImage:icon forState:UIControlStateNormal];

    CGFloat W = self.bounds.size.width, H = self.bounds.size.height, half = size / 2;
    if (mode == 1) {
        CGFloat top = MAX(20, self.safeAreaInsets.top);       // ngay dưới Dynamic Island / tai thỏ
        c.y = top + 2 + half;
        if (self.positionMode != 1 || c.x == 0) c.x = W / 2; // mới chuyển chế độ: căn giữa
    } else if (self.positionMode == 1) {
        c = CGPointMake(W - half - 16, H * 0.6);              // rời chế độ Island: về cạnh phải
    }
    c.x = MAX(half, MIN(W - half, c.x));
    c.y = MAX(half, MIN(H - half, c.y));
    b.center = c;
    self.positionMode = mode;
    b.hidden = !FBSBool(p, @"showButton", YES);
}

#pragma mark Nút "Tải tất cả ảnh" trên menu "…"

- (void)showMenuChipAboveY:(CGFloat)y {
    [self hideMenuChip];
    UIButtonConfiguration *cfg = [UIButtonConfiguration filledButtonConfiguration];
    cfg.title = self.menuCount > 0 ? [NSString stringWithFormat:@"Tải tất cả ảnh (%ld)", (long)self.menuCount]
                                   : @"Tải tất cả ảnh";
    cfg.image = [UIImage systemImageNamed:@"photo.badge.arrow.down"] ?: [UIImage systemImageNamed:@"square.and.arrow.down"];
    cfg.imagePadding = 6;
    cfg.baseBackgroundColor = [UIColor colorWithRed:0.09 green:0.47 blue:0.95 alpha:1];
    cfg.baseForegroundColor = UIColor.whiteColor;
    cfg.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(10, 16, 10, 18);
    UIButton *chip = [UIButton buttonWithConfiguration:cfg primaryAction:nil];
    [chip sizeToFit];
    CGFloat top = MAX(self.safeAreaInsets.top + 8, y - chip.bounds.size.height - 12);
    chip.center = CGPointMake(self.bounds.size.width / 2, top + chip.bounds.size.height / 2);
    [chip addTarget:self action:@selector(menuChipTapped) forControlEvents:UIControlEventTouchUpInside];
    chip.alpha = 0;
    [self.rootViewController.view addSubview:chip];
    [UIView animateWithDuration:0.2 animations:^{ chip.alpha = 1; }];
    self.menuChip = chip;
}

- (void)hideMenuChip {
    [self.menuChip removeFromSuperview];
    self.menuChip = nil;
}

- (void)menuChipTapped {
    CGPoint anchor = self.menuAnchor;
    [self hideMenuChip];
    // đóng menu của app: trước hết "thoát" kiểu trợ năng (vuốt 2 ngón chữ Z), không được
    // thì đóng màn hình đang được trình bày chứa menu đó
    UIView *mv = self.menuView;
    BOOL closed = NO;
    for (UIView *v = mv; v && !closed; v = v.superview) closed = [v accessibilityPerformEscape];
    if (!closed) {
        for (UIResponder *r = mv; r; r = r.nextResponder) {
            if ([r isKindOfClass:UIViewController.class] && ((UIViewController *)r).presentingViewController) {
                [(UIViewController *)r dismissViewControllerAnimated:YES completion:nil];
                closed = YES;
                break;
            }
        }
    }
    if (!closed && mv.window && mv.window != self && mv.window.windowLevel > UIWindowLevelNormal)
        mv.window.hidden = YES; // menu nằm trong cửa sổ riêng
    // đợi menu đóng hẳn rồi mới lấy ảnh
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self runWithAnchor:anchor];
    });
}

- (void)saveTapped {
    [self runWithAnchor:CGPointMake(NAN, NAN)];
}

#pragma mark Luồng lấy ảnh

- (void)showProgress:(NSString *)text {
    if (!self.progress) {
        UILabel *l = [UILabel new];
        l.textColor = UIColor.whiteColor;
        l.backgroundColor = [UIColor colorWithWhite:0 alpha:0.8];
        l.font = [UIFont boldSystemFontOfSize:14];
        l.textAlignment = NSTextAlignmentCenter;
        l.layer.cornerRadius = 10;
        l.clipsToBounds = YES;
        [self.rootViewController.view addSubview:l];
        self.progress = l;
    }
    self.progress.text = text;
    CGSize sz = [self.progress sizeThatFits:CGSizeMake(CGFLOAT_MAX, CGFLOAT_MAX)];
    self.progress.bounds = CGRectMake(0, 0, sz.width + 24, sz.height + 16);
    self.progress.center = CGPointMake(self.bounds.size.width / 2, self.bounds.size.height - 140);
}

- (void)hideProgress {
    [self.progress removeFromSuperview];
    self.progress = nil;
}

- (void)runWithAnchor:(CGPoint)anchor {
    [self runWithAnchor:anchor allowOpen:YES];
}

// allowOpen = NO: chỉ lấy ảnh đang hiện (nút ở góc ảnh), không mở/cuộn trang ảnh
- (void)runWithAnchor:(CGPoint)anchor allowOpen:(BOOL)allowOpen {
    if (self.busy) return;

    // Đang mở trình xem ảnh toàn màn hình → tự lướt lấy hết
    UIScrollView *gallery = FBSGalleryScrollView(self.windowScene, self);
    if (gallery) { [self runGallery:gallery]; return; }

    // Đang ở trang ảnh xếp dọc của một bài → cuộn xuống lấy hết
    if (FBSIsPostPhotoPage(self.windowScene, self)) {
        UIScrollView *list = FBSPhotoListScrollView(self.windowScene, self);
        if (list) { [self runList:list expected:0]; return; }
    }

    NSDictionary *p = FBSPrefs();
    BOOL postOnly = FBSBool(p, @"postOnly", YES);
    NSArray<FBSHit *> *hits = FBSFindHits(self.windowScene, self, postOnly, anchor);
    NSArray<UIImage *> *imgs = [hits valueForKey:@"image"];
    NSInteger hidden = postOnly ? FBSHiddenCount(hits) : 0;
    NSString *hint = hidden > 0
        ? (allowOpen ? [NSString stringWithFormat:@"Bài còn %ld ảnh ẩn: bấm vào ảnh để mở, rồi bấm nút để lấy đủ", (long)hidden]
                     : [NSString stringWithFormat:@"Bài còn %ld ảnh ẩn: dùng nút trong menu \"…\" để lấy đủ", (long)hidden])
        : nil;

    // Có ô "+N": thử tự mở trình xem ảnh rồi lướt
    if (allowOpen && hidden > 0 && FBSBool(p, @"autoOpen", YES) && FBSTryOpenTile(hits.firstObject)) {
        self.busy = YES;
        [self showProgress:@"Đang mở ảnh…"];
        NSInteger total = hits.count + hidden;
        __block int tries = 0;
        __block void (^check)(void);
        __weak typeof(self) weakSelf = self;
        check = ^{
            typeof(self) me = weakSelf;
            if (!me) return;
            UIScrollView *g = FBSGalleryScrollView(me.windowScene, me);
            if (g) { me.busy = NO; [me runGallery:g]; check = nil; return; }
            UIScrollView *list = FBSPhotoListScrollView(me.windowScene, me);
            if (list) { me.busy = NO; [me runList:list expected:total]; check = nil; return; }
            if (++tries < 3) { // trang mới chưa hiện xong: đợi thêm
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), check);
                return;
            }
            me.busy = NO;
            [me hideProgress];
            [me saveImages:imgs note:hint];
            check = nil;
        };
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), check);
        return;
    }
    [self saveImages:imgs note:hint];
}

// Lướt lần lượt từng ảnh trong trình xem ảnh, lấy ảnh lớn ở giữa mỗi trang
- (void)runGallery:(UIScrollView *)sv {
    self.busy = YES;
    UIPageViewController *pvc = [NSStringFromClass(sv.class) containsString:@"Queuing"] ? FBSPageVC(sv) : nil;
    CGPoint orig = sv.contentOffset;

    // về ảnh đầu tiên
    if (pvc) {
        for (int i = 0; i < 80; i++) {
            UIViewController *cur = pvc.viewControllers.firstObject;
            UIViewController *prev = cur ? [pvc.dataSource pageViewController:pvc viewControllerBeforeViewController:cur] : nil;
            if (!prev) break;
            [pvc setViewControllers:@[prev] direction:UIPageViewControllerNavigationDirectionReverse animated:NO completion:nil];
        }
    } else {
        [sv setContentOffset:CGPointMake(-sv.adjustedContentInset.left, sv.contentOffset.y) animated:NO];
    }
    [self showProgress:@"Đang lấy ảnh…"];
    self.endTries = 0;
    [self galleryStep:sv pvc:pvc imgs:[NSMutableArray array] lastKey:nil step:0 retried:NO orig:orig];
}

- (void)galleryStep:(UIScrollView *)sv pvc:(UIPageViewController *)pvc imgs:(NSMutableArray<UIImage *> *)imgs
            lastKey:(NSValue *)lastKey step:(int)step retried:(BOOL)retried orig:(CGPoint)orig {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.55 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        void (^finish)(void) = ^{
            if (!pvc && sv.window) [sv setContentOffset:orig animated:NO];
            self.busy = NO;
            [self hideProgress];
            [self saveImages:imgs];
        };
        if (!sv.window) { finish(); return; }

        FBSHit *h = FBSCenterImage(sv);
        NSValue *key = h ? [NSValue valueWithPointer:(__bridge const void *)h.layer.contents] : nil;
        BOOL fresh = h && ![key isEqual:lastKey];
        if (!fresh && !retried) { // ảnh chưa tải xong: đợi thêm một nhịp
            [self galleryStep:sv pvc:pvc imgs:imgs lastKey:lastKey step:step retried:YES orig:orig];
            return;
        }
        if (fresh) {
            [imgs addObject:h.image];
            [self showProgress:[NSString stringWithFormat:@"Đang lấy ảnh %lu…", (unsigned long)imgs.count]];
        }

        BOOL moved = NO;
        if (pvc) {
            UIViewController *cur = pvc.viewControllers.firstObject;
            UIViewController *next = cur ? [pvc.dataSource pageViewController:pvc viewControllerAfterViewController:cur] : nil;
            if (next) {
                [pvc setViewControllers:@[next] direction:UIPageViewControllerNavigationDirectionForward animated:NO completion:nil];
                moved = YES;
            }
        } else {
            CGFloat maxX = sv.contentSize.width - sv.bounds.size.width + sv.adjustedContentInset.right;
            CGFloat nx = sv.contentOffset.x + sv.bounds.size.width;
            if (nx <= maxX + 1) {
                [sv setContentOffset:CGPointMake(nx, sv.contentOffset.y) animated:NO];
                moved = YES;
            }
        }
        if (!moved && step < 80 && self.endTries < 3) {
            // có thể Facebook chưa nạp các ảnh sau: đợi thêm rồi thử lướt tiếp
            self.endTries++;
            [sv layoutIfNeeded];
            [self galleryStep:sv pvc:pvc imgs:imgs lastKey:(fresh ? key : lastKey) step:step + 1 retried:YES orig:orig];
            return;
        }
        if (!moved || step >= 80) { finish(); return; }
        self.endTries = 0;
        [self galleryStep:sv pvc:pvc imgs:imgs lastKey:(fresh ? key : lastKey) step:step + 1 retried:NO orig:orig];
    });
}

// Cuộn trang ảnh xếp dọc từ trên xuống, lấy mỗi ảnh lớn một lần (theo vị trí trong trang)
- (void)runList:(UIScrollView *)sv expected:(NSInteger)expected {
    self.busy = YES;
    self.endTries = 0;
    CGPoint orig = sv.contentOffset;
    [sv setContentOffset:CGPointMake(sv.contentOffset.x, -sv.adjustedContentInset.top) animated:NO];
    [self showProgress:@"Đang lấy ảnh…"];
    [self listStep:sv expected:expected found:[NSMutableDictionary dictionary] step:0 orig:orig];
}

- (void)listStep:(UIScrollView *)sv expected:(NSInteger)expected
           found:(NSMutableDictionary<NSNumber *, UIImage *> *)found step:(int)step orig:(CGPoint)orig {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        void (^finish)(void) = ^{
            if (sv.window) [sv setContentOffset:orig animated:NO];
            self.busy = NO;
            [self hideProgress];
            NSArray *keys = [found.allKeys sortedArrayUsingSelector:@selector(compare:)];
            NSMutableArray *imgs = [NSMutableArray array];
            for (NSNumber *k in keys) [imgs addObject:found[k]];
            [self saveImages:imgs];
        };
        if (!sv.window) { finish(); return; }

        CGRect frame = [sv convertRect:sv.bounds toView:nil];
        for (FBSHit *h in FBSWideImages(sv)) {
            // vị trí ảnh trong toàn trang (không đổi khi cuộn) để không lấy trùng
            CGFloat y = CGRectGetMinY(h.rect) - CGRectGetMinY(frame) + sv.contentOffset.y;
            NSNumber *key = nil;
            for (NSNumber *k in found) if (fabs(k.doubleValue - y) < 30) { key = k; break; }
            if (!key) key = @(round(y));
            UIImage *old = found[key];
            // cùng ảnh mà bản mới nét hơn thì thay
            if (!old || old.size.width * old.scale < h.image.size.width * h.image.scale) found[key] = h.image;
        }
        [self showProgress:[NSString stringWithFormat:@"Đang lấy ảnh %lu…", (unsigned long)found.count]];
        if (expected > 0 && (NSInteger)found.count >= expected) { finish(); return; }

        CGFloat maxY = sv.contentSize.height - sv.bounds.size.height + sv.adjustedContentInset.bottom;
        CGFloat ny = MIN(maxY, sv.contentOffset.y + sv.bounds.size.height * 0.45); // bước ngắn để không sót ảnh cao
        if (ny > sv.contentOffset.y + 1 && step < 120) {
            self.endTries = 0;
            [sv setContentOffset:CGPointMake(sv.contentOffset.x, ny) animated:NO];
        } else if (self.endTries < 3 && step < 120) {
            self.endTries++; // có thể trang chưa nạp hết: đợi thêm
            [sv layoutIfNeeded];
        } else { finish(); return; }
        [self listStep:sv expected:expected found:found step:step + 1 orig:orig];
    });
}

- (void)saveImages:(NSArray<UIImage *> *)imgs {
    [self saveImages:imgs note:nil];
}

- (void)saveImages:(NSArray<UIImage *> *)imgs note:(NSString *)note {
    NSDictionary *p = FBSPrefs();
    BOOL toPhotos = FBSBool(p, @"saveToPhotos", YES);
    BOOL toClip   = FBSBool(p, @"copyToClipboard", YES);

    if (imgs.count == 0) { [self toast:@"Không thấy ảnh nào" note:note]; return; }
    NSUInteger n = imgs.count;

    // App không khai báo quyền Ảnh mà xin quyền sẽ bị iOS cho crash → chỉ copy
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    if (toPhotos && !info[@"NSPhotoLibraryAddUsageDescription"] && !info[@"NSPhotoLibraryUsageDescription"]) {
        UIPasteboard.generalPasteboard.images = imgs;
        [self toast:[NSString stringWithFormat:@"App này không cho lưu Ảnh, đã copy %lu ảnh", (unsigned long)n] note:note];
        return;
    }

    if (toClip) {
        UIPasteboard.generalPasteboard.images = imgs;
        if (!toPhotos) [self toast:[NSString stringWithFormat:@"Đã copy %lu ảnh", (unsigned long)n] note:note];
    }
    if (!toPhotos) {
        if (!toClip) [self toast:@"Hãy bật Lưu vào Ảnh hoặc Copy trong Cài đặt" note:note];
        return;
    }

    [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly
                                               handler:^(PHAuthorizationStatus s) {
        if (s != PHAuthorizationStatusAuthorized && s != PHAuthorizationStatusLimited) {
            dispatch_async(dispatch_get_main_queue(), ^{ [self toast:@"Chưa cấp quyền Ảnh" note:note]; });
            return;
        }
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            for (UIImage *img in imgs)
                [PHAssetChangeRequest creationRequestForAssetFromImage:img];
        } completionHandler:^(BOOL ok, NSError *err) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSString *msg;
                if (!ok) msg = toClip ? [NSString stringWithFormat:@"Đã copy %lu ảnh, lưu thất bại", (unsigned long)n]
                                      : @"Lưu thất bại";
                else msg = [NSString stringWithFormat:toClip ? @"Đã lưu và copy %lu ảnh" : @"Đã lưu %lu ảnh",
                            (unsigned long)n];
                [self toast:msg note:note];
            });
        }];
    }];
}
@end

#pragma mark - Khởi tạo

static FBSOverlayWindow *gOverlay;
static CGPoint gLastTouch = {NAN, NAN};
static CFTimeInterval gLastTouchTime;

static void FBSTrigger(void) {
    if (gOverlay && !gOverlay.hidden) [gOverlay saveTapped];
}


#pragma mark Nút tròn ở góc ảnh của từng bài (tải nhanh)

@interface FBSPostButton : UIButton
@end
@implementation FBSPostButton
@end

static NSTimer *gPostTimer;
static NSHashTable<FBSPostButton *> *gPostButtons;

// Gom ảnh thành từng bài (cụm ảnh sát nhau, cùng ô)
static NSArray<NSArray<FBSHit *> *> *FBSClusters(NSArray<FBSHit *> *hits) {
    NSUInteger n = hits.count;
    NSMutableArray<NSNumber *> *parent = [NSMutableArray arrayWithCapacity:n];
    for (NSUInteger i = 0; i < n; i++) [parent addObject:@(i)];
    NSUInteger (^find)(NSUInteger) = ^NSUInteger(NSUInteger x) {
        while (parent[x].unsignedIntegerValue != x) x = parent[x].unsignedIntegerValue;
        return x;
    };
    for (NSUInteger i = 0; i < n; i++)
        for (NSUInteger j = i + 1; j < n; j++)
            if (hits[i].cell == hits[j].cell &&
                CGRectIntersectsRect(CGRectInset(hits[i].rect, -kGridGap, -kGridGap), hits[j].rect))
                parent[find(i)] = @(find(j));
    NSMutableDictionary<NSNumber *, NSMutableArray<FBSHit *> *> *groups = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < n; i++) {
        NSNumber *k = @(find(i));
        if (!groups[k]) groups[k] = [NSMutableArray array];
        [groups[k] addObject:hits[i]];
    }
    return groups.allValues;
}

// Khung thật của ô ảnh: ảnh "aspect fill" thường tràn ra ngoài, bị cắt bởi view cha
static CGRect FBSTileRect(FBSHit *h) {
    CGRect r = h.rect;
    for (UIView *v = FBSOwnerView(h.layer); v && v != h.cell; v = v.superview) {
        if (v.clipsToBounds || v.layer.masksToBounds) {
            CGRect c = [v convertRect:v.bounds toView:nil];
            CGRect x = CGRectIntersection(r, c);
            if (!CGRectIsNull(x)) r = x;
        }
    }
    return r;
}

static void FBSPostButtonTapped(FBSPostButton *b) {
    if (!gOverlay || gOverlay.hidden) return;
    // điểm neo nằm trong ô ảnh cuối của bài → chọn đúng bài đó
    CGPoint c = [b convertPoint:CGPointMake(-12, -12) toView:nil];
    [gOverlay runWithAnchor:c allowOpen:NO];
}

@interface FBSPostButtonHandler : NSObject
@end
@implementation FBSPostButtonHandler
+ (void)tapped:(FBSPostButton *)b { FBSPostButtonTapped(b); }
@end

static void FBSRemovePostButtons(void) {
    for (FBSPostButton *b in gPostButtons.allObjects) [b removeFromSuperview];
    [gPostButtons removeAllObjects];
}

static void FBSUpdatePostButtons(void) {
    if (!gOverlay || gOverlay.hidden || gOverlay.busy) return;
    if (!gPostButtons) gPostButtons = [NSHashTable weakObjectsHashTable];
    NSMutableSet *keep = [NSMutableSet set];

    for (UIWindow *w in gOverlay.windowScene.windows) {
        if (w == gOverlay || w.hidden || w.windowLevel != UIWindowLevelNormal) continue;
        NSMutableArray<FBSHit *> *hits = [NSMutableArray array];
        FBSCollect(w.layer, w, hits, [NSMutableSet set]);
        if (gIsZalo) FBSDropCovered(hits);
        NSMutableArray<FBSHit *> *inCells = [NSMutableArray array];
        for (FBSHit *h in hits) if (h.cell && FBSOnTop(h)) [inCells addObject:h];

        for (NSArray<FBSHit *> *g in FBSClusters(inCells)) {
            // sắp theo thứ tự đọc để lấy ô cuối (ô "+N", ảnh dưới cùng bên phải)
            NSArray<FBSHit *> *sorted = [g sortedArrayUsingComparator:^NSComparisonResult(FBSHit *a, FBSHit *b) {
                CGFloat dy = CGRectGetMinY(a.rect) - CGRectGetMinY(b.rect);
                if (fabs(dy) > 8) return dy < 0 ? NSOrderedAscending : NSOrderedDescending;
                return CGRectGetMinX(a.rect) < CGRectGetMinX(b.rect) ? NSOrderedAscending : NSOrderedDescending;
            }];
            // gắn nút vào ô chứa ảnh cuối → album Zalo nhiều ô chỉ có 1 nút
            UIView *cell = sorted.lastObject.cell;
            UIView *host = [cell isKindOfClass:UICollectionViewCell.class] ? ((UICollectionViewCell *)cell).contentView
                         : [cell isKindOfClass:UITableViewCell.class] ? ((UITableViewCell *)cell).contentView : cell;
            if (!host) continue;
            if (g.count < 2 && FBSHiddenCount(sorted) == 0) continue; // bài 1 ảnh: không cần nút

            CGRect u = CGRectNull;
            for (FBSHit *h in g) u = CGRectUnion(u, FBSTileRect(h));
            CGRect inHost = [host convertRect:u fromView:nil];
            CGFloat size = 32;
            CGRect frame = CGRectMake(CGRectGetMaxX(inHost) - size - 8, CGRectGetMaxY(inHost) - size - 8, size, size);

            FBSPostButton *b = nil;
            for (UIView *sub in host.subviews) if ([sub isKindOfClass:FBSPostButton.class]) { b = (FBSPostButton *)sub; break; }
            if (!b) {
                b = [FBSPostButton buttonWithType:UIButtonTypeSystem];
                b.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
                b.tintColor = UIColor.whiteColor;
                b.layer.cornerRadius = size / 2;
                b.layer.borderWidth = 1;
                b.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.6].CGColor;
                UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:15];
                UIImage *icon = [UIImage systemImageNamed:@"photo.badge.arrow.down" withConfiguration:cfg]
                             ?: [UIImage systemImageNamed:@"square.and.arrow.down" withConfiguration:cfg];
                [b setImage:icon forState:UIControlStateNormal];
                b.accessibilityLabel = @"Tải ảnh của bài";
                [b addTarget:FBSPostButtonHandler.class action:@selector(tapped:) forControlEvents:UIControlEventTouchUpInside];
                [host addSubview:b];
                [gPostButtons addObject:b];
            }
            if (!CGRectEqualToRect(b.frame, frame)) b.frame = frame;
            [host bringSubviewToFront:b];
            [keep addObject:[NSValue valueWithNonretainedObject:b]];
        }
    }
    // nút của ô đã cuộn đi / ô được dùng lại cho bài khác → bỏ
    for (FBSPostButton *b in gPostButtons.allObjects)
        if (![keep containsObject:[NSValue valueWithNonretainedObject:b]]) [b removeFromSuperview];
}

static void FBSStartPostButtons(BOOL on) {
    [gPostTimer invalidate];
    gPostTimer = nil;
    if (!on) { FBSRemovePostButtons(); return; }
    gPostTimer = [NSTimer timerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) { FBSUpdatePostButtons(); }];
    [[NSRunLoop mainRunLoop] addTimer:gPostTimer forMode:NSRunLoopCommonModes]; // chạy cả khi đang cuộn
}

#pragma mark Menu "…" của bài viết

// Nhận ra menu "…" qua chữ trong menu; trả về toạ độ Y cao nhất của các
// dòng khớp (để đặt nút phía trên), hoặc NAN nếu không phải menu bài viết.
static NSArray *FBSPostMenuKeys(void) {
    return @[@"lưu bài viết", @"save post", @"ẩn bài viết", @"hide post",
             @"báo cáo bài viết", @"report post", @"bật thông báo về bài viết",
             @"turn on notifications for this post", @"sao chép liên kết", @"copy link"];
}

// menu hiện ra khi giữ lâu vào ảnh
static NSArray *FBSPhotoMenuKeys(void) {
    return @[@"lưu ảnh", @"save photo", @"tải ảnh xuống", @"download photo", @"lưu vào điện thoại", @"save to phone"];
}

static __weak UIView *gMenuMatch; // dòng chữ khớp gần nhất của FBSMenuTopY

static CGFloat FBSMenuTopY(UIView *v, NSArray *keys, int depth) {
    if (!v || depth > 40 || v.hidden) return NAN;
    CGFloat best = NAN;
    NSString *text = [v isKindOfClass:UILabel.class] ? ((UILabel *)v).text : nil;
    if (!text.length) text = v.accessibilityLabel;
    // dòng menu luôn ngắn; bỏ qua đoạn văn dài (nội dung bài viết có thể chứa "lưu ảnh"...)
    if (text.length && text.length <= 40 && v.alpha > 0.01) {
        NSString *low = text.lowercaseString;
        for (NSString *k in keys) if ([low containsString:k]) {
            // đi ngược lên khung chứa menu (vd. action sheet), dừng ở view gần full màn hình,
            // để nút nằm trên cả khung menu chứ không đè lên các dòng khác
            CGFloat H = (v.window ?: (UIView *)v).bounds.size.height;
            gMenuMatch = v;
            best = CGRectGetMinY([v convertRect:v.bounds toView:nil]);
            for (UIView *a = v.superview; a; a = a.superview) {
                CGRect r = [a convertRect:a.bounds toView:nil];
                if (r.size.height >= H * 0.9) break;
                best = MIN(best, CGRectGetMinY(r));
            }
            break;
        }
    }
    for (UIView *sub in v.subviews) {
        CGFloat y = FBSMenuTopY(sub, keys, depth + 1);
        if (!isnan(y) && (isnan(best) || y < best)) best = y;
    }
    return best;
}

%hook UIViewController
- (void)presentViewController:(UIViewController *)vc animated:(BOOL)animated completion:(void (^)(void))completion {
    // vừa chạm (bấm "…" hoặc giữ ảnh) trong 1.5 giây → xem trước bài viết dưới chỗ chạm,
    // trước khi menu phủ lên
    NSDictionary *p = FBSPrefs();
    BOOL postMenu = FBSBool(p, @"postMenu", YES), photoMenu = FBSBool(p, @"photoMenu", YES);
    if (!gOverlay || gOverlay.hidden || isnan(gLastTouch.x) ||
        CACurrentMediaTime() - gLastTouchTime > 1.5 || !(postMenu || photoMenu)) { %orig; return; }

    CGPoint anchor = gLastTouch;
    BOOL gallery = FBSGalleryScrollView(gOverlay.windowScene, gOverlay) != nil; // đang ở trình xem ảnh
    NSInteger total = 0;
    if (!gallery) {
        NSArray<FBSHit *> *hits = FBSFindHits(gOverlay.windowScene, gOverlay, YES, anchor);
        total = hits.count ? hits.count + FBSHiddenCount(hits) : 0;
        if (total == 0) { %orig; return; }
    }

    __weak UIViewController *weakVC = vc;
    %orig(vc, animated, ^{
        if (completion) completion();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UIViewController *m = weakVC;
            CGFloat y = postMenu ? FBSMenuTopY(m.view, FBSPostMenuKeys(), 0) : NAN;
            // menu giữ ảnh: trong lưới thì bài phải có từ 2 ảnh; trong trình xem ảnh thì luôn hiện
            if (isnan(y) && photoMenu && (gallery || total >= 2)) y = FBSMenuTopY(m.view, FBSPhotoMenuKeys(), 0);
            if (isnan(y)) return;
            gOverlay.menuCount = gallery ? -1 : total;
            gOverlay.menuAnchor = anchor;
            gOverlay.menuView = gMenuMatch;
            [gOverlay showMenuChipAboveY:y];
        });
    });
}

- (void)dismissViewControllerAnimated:(BOOL)animated completion:(void (^)(void))completion {
    [gOverlay hideMenuChip];
    %orig;
}
%end

#pragma mark Kiểm tra menu sau mỗi lần chạm (menu không đi qua presentViewController)

static NSUInteger gTapGen;

static void FBSCheckMenu(CGPoint anchor, NSUInteger gen) {
    if (gen != gTapGen || !gOverlay || gOverlay.hidden || gOverlay.menuChip || gOverlay.busy) return;
    NSDictionary *p = FBSPrefs();
    BOOL postMenu = FBSBool(p, @"postMenu", YES), photoMenu = FBSBool(p, @"photoMenu", YES);
    if (!postMenu && !photoMenu) return;

    NSArray<UIWindow *> *wins = [gOverlay.windowScene.windows sortedArrayUsingComparator:^NSComparisonResult(UIWindow *a, UIWindow *b) {
        return a.windowLevel > b.windowLevel ? NSOrderedAscending : (a.windowLevel < b.windowLevel ? NSOrderedDescending : NSOrderedSame);
    }];
    CGFloat y = NAN;
    BOOL isPhotoMenu = NO;
    for (UIWindow *w in wins) {
        if (w == gOverlay || w.hidden) continue;
        if (postMenu) y = FBSMenuTopY(w, FBSPostMenuKeys(), 0);
        if (isnan(y) && photoMenu) { y = FBSMenuTopY(w, FBSPhotoMenuKeys(), 0); isPhotoMenu = !isnan(y); }
        if (!isnan(y)) break;
    }
    if (isnan(y)) return;

    BOOL gallery = FBSGalleryScrollView(gOverlay.windowScene, gOverlay) != nil;
    NSInteger total = 0;
    if (!gallery) {
        NSArray<FBSHit *> *hits = FBSFindHits(gOverlay.windowScene, gOverlay, YES, anchor);
        total = hits.count ? hits.count + FBSHiddenCount(hits) : 0;
        if (total == 0 || (isPhotoMenu && total < 2)) return;
    }
    gOverlay.menuCount = gallery ? -1 : total;
    gOverlay.menuAnchor = anchor;
    gOverlay.menuView = gMenuMatch;
    [gOverlay showMenuChipAboveY:y];
}

#pragma mark Ghi lại chỗ chạm, lắc máy

%hook UIWindow
- (void)sendEvent:(UIEvent *)e {
    if (e.type == UIEventTypeTouches && self != gOverlay) {
        UITouch *t = e.allTouches.anyObject;
        if (t.phase == UITouchPhaseBegan && gOverlay.menuChip) [gOverlay hideMenuChip];
        if (t.phase == UITouchPhaseBegan || t.phase == UITouchPhaseEnded) {
            gLastTouch = [t locationInView:self];
            gLastTouchTime = CACurrentMediaTime();
        }
        // vừa chạm/giữ xong: xem có menu bài viết hiện ra không
        if ((t.phase == UITouchPhaseBegan || t.phase == UITouchPhaseEnded) && gOverlay && !gOverlay.hidden) {
            CGPoint anchor = gLastTouch;
            NSUInteger gen = ++gTapGen;
            for (NSNumber *delay in @[@0.5, @0.9, @1.4])
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{ FBSCheckMenu(anchor, gen); });
        }
    }
    %orig;
}

- (void)motionEnded:(UIEventSubtype)motion withEvent:(UIEvent *)e {
    %orig;
    if (motion == UIEventSubtypeMotionShake && self != gOverlay && FBSBool(FBSPrefs(), @"shake", NO))
        FBSTrigger();
}
%end

static void FBSInstall(void) {
    NSDictionary *prefs = FBSPrefs();
    BOOL enabled = FBSBool(prefs, @"enabled", YES);
    if (gOverlay) {
        gOverlay.hidden = !enabled;
        if (enabled) [gOverlay applyPrefs:prefs]; // đổi cài đặt xong quay lại app là áp dụng
        FBSStartPostButtons(enabled && FBSBool(prefs, @"postButtons", YES));
        return;
    }
    if (!enabled) return;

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
    b.frame = CGRectMake(gOverlay.bounds.size.width - 56, gOverlay.bounds.size.height * 0.6, 40, 40);
    b.backgroundColor = [UIColor colorWithRed:0.09 green:0.47 blue:0.95 alpha:1];
    b.tintColor = UIColor.whiteColor;
    [b addTarget:gOverlay action:@selector(saveTapped) forControlEvents:UIControlEventTouchUpInside];
    [b addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:gOverlay action:@selector(drag:)]];
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:gOverlay action:@selector(diagPressed:)];
    lp.minimumPressDuration = 1.0;
    [b addGestureRecognizer:lp];
    [vc.view addSubview:b];
    gOverlay.button = b;

    gOverlay.hidden = NO;
    [gOverlay layoutIfNeeded]; // để có safeAreaInsets
    [gOverlay applyPrefs:prefs];
    FBSStartPostButtons(FBSBool(prefs, @"postButtons", YES));
}

// Có chạy trong app hiện tại không: theo danh sách "Chọn app";
// app chưa chỉnh thì mặc định chỉ bật Facebook (gốc và clone).
// Bộ lọc (FBSaver.plist) chỉ nạp tweak vào Facebook (gốc + clone) và Zalo;
// ở đây chỉ bỏ qua các extension (chia sẻ, thông báo...) của hai app đó.
static BOOL FBSShouldRunHere(void) {
    NSBundle *mb = NSBundle.mainBundle;
    return mb.bundleIdentifier && [mb.bundlePath.pathExtension isEqualToString:@"app"];
}

%ctor {
    if (!FBSShouldRunHere()) return;
    NSBundle *mb = NSBundle.mainBundle;
    gIsZalo = [mb.bundleIdentifier hasPrefix:@"vn.com.vng"] ||
              [mb.infoDictionary[@"CFBundleExecutable"] isEqualToString:@"Zalo"];
    %init; // chỉ hook UIKit trong những app đã bật
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                      object:nil queue:NSOperationQueue.mainQueue
                                                  usingBlock:^(NSNotification *n) { FBSInstall(); }];
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationUserDidTakeScreenshotNotification
                                                      object:nil queue:NSOperationQueue.mainQueue
                                                  usingBlock:^(NSNotification *n) {
        if (FBSBool(FBSPrefs(), @"screenshot", NO)) FBSTrigger();
    }];
}

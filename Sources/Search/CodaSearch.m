//
//  CodaSearch.m
//  Coda 插件合集 · 搜索增强 v1.0
//
//  思路：Cyanic（MeloX）有、Coda 0.1.8 没有的搜索能力里，剪贴板歌曲链接识别
//  是唯一不用碰 Coda 搜索 UI 就能稳稳做出来的：只用 UIKit + Foundation，
//  不 hook、不碰 Swift 代码、不调私有 API。
//  做法：回前台 1 秒后读一次剪贴板，命中音乐链接就弹卡片，显示平台 + 歌名
//  （网易云走公开接口取歌名，不用登录），一键复制链接或浏览器打开。
//  同一条链接冷却期内不再重复弹。
//
//  二期（要进 Coda 自己的搜索 UI，得等源码或深 hook，见末尾 TODO）：
//    1. 曲库范围搜索：在收藏 / 下载 / 历史里搜（Cyanic 有，Coda 只有歌单内搜）；
//    2. 一键播放全部搜索结果（Cyanic 有，Coda 没有）；
//    3. 搜索历史（Cyanic 有重新搜索，Coda 没有历史记录）；
//    4. 超越 Cyanic 的点：Coda 聚合搜索本来就同时查 QQ / 网易 / 酷狗 / 酷我 /
//       汽水 / LX 六源（Cyanic 搜索基本只走网易），二期做跨源去重 +
//       最佳音质优先排序，同一首歌只留一条、默认给能播的最高音质。
//  注意：iOS 16+ 读剪贴板会弹一次系统横幅（“Coda 已粘贴来自 XX”），
//  这是系统行为，关不掉。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

// 插件自己的版本标识，收纳页按 "CodaVer|Search|" 前缀从这里读，改了功能才动它。
static NSString *const CodaSearchVersionMark = @"CodaVer|Search|1.0";

#pragma mark - 配置

static BOOL CodaSearchBoolValue(id value, BOOL fallback) {
    if ([value isKindOfClass:NSNumber.class]) return [value boolValue];
    if ([value isKindOfClass:NSString.class]) {
        NSString *s = [(NSString *)value lowercaseString];
        if ([s isEqualToString:@"1"] || [s isEqualToString:@"yes"] || [s isEqualToString:@"true"]) return YES;
        if ([s isEqualToString:@"0"] || [s isEqualToString:@"no"] || [s isEqualToString:@"false"]) return NO;
    }
    return fallback;
}

static double CodaSearchDoubleValue(id value, double fallback) {
    if ([value isKindOfClass:NSNumber.class]) return [value doubleValue];
    if ([value isKindOfClass:NSString.class]) return [(NSString *)value doubleValue];
    return fallback;
}

/// 读取 Documents/CodaPlugins.plist（与 AutoPlay 同一份配置）。
/// 可以直接在「文件」App 的「我的 iPhone › Coda」里放这个文件。
static NSDictionary *CodaSearchConfig(void) {
    NSDictionary *loaded = nil;
    @try {
        NSString *documents = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        NSString *path = [documents stringByAppendingPathComponent:@"CodaPlugins.plist"];
        loaded = [NSDictionary dictionaryWithContentsOfFile:path];
    } @catch (__unused NSException *exception) {
        loaded = nil;
    }
    return [loaded isKindOfClass:NSDictionary.class] ? loaded : @{};
}

static BOOL CodaSearchClipboardEnabled(void) {
    return CodaSearchBoolValue(CodaSearchConfig()[@"SearchClipboardEnabled"], YES);
}

static NSTimeInterval CodaSearchCooldown(void) {
    return CodaSearchDoubleValue(CodaSearchConfig()[@"SearchClipboardCooldown"], 300.0);
}

#pragma mark - 链接识别

/// 平台名 + 取 id 的正则。只认能直接取到歌曲 id 的链接形式，
/// 短链（c6.y.qq.com 这类跳一次的）不认，避免弹了卡片却打不开。
static NSArray<NSDictionary *> *CodaSearchLinkPatterns(void) {
    static NSArray<NSDictionary *> *patterns = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        patterns = @[
            @{@"platform": @"网易云音乐", @"pattern": @"music\\.163\\.com/(?:#/)?song\\?[^\\s]*?id=(\\d+)"},
            @{@"platform": @"网易云音乐", @"pattern": @"y\\.music\\.163\\.com/m/song\\?id=(\\d+)"},
            @{@"platform": @"QQ音乐", @"pattern": @"y\\.qq\\.com/n/ryqq/songDetail/([A-Za-z0-9]+)"},
            @{@"platform": @"QQ音乐", @"pattern": @"i\\.y\\.qq\\.com/v8/playsong\\.html\\?[^\\s]*?songid=(\\d+)"},
            @{@"platform": @"酷狗音乐", @"pattern": @"kugou\\.com/song/#hash=([A-Za-z0-9]+)"},
            @{@"platform": @"酷狗音乐", @"pattern": @"www\\.kugou\\.com/mixsong/([A-Za-z0-9]+)\\.html"},
            @{@"platform": @"酷我音乐", @"pattern": @"kuwo\\.cn/play_detail/(\\d+)"},
            @{@"platform": @"汽水音乐", @"pattern": @"music\\.douyin\\.com/qishui/share/track\\?track_id=(\\d+)"},
        ];
    });
    return patterns;
}

/// 在整段文本里找第一个命中的音乐链接。返回 @{platform, songId, url}，没命中返回 nil。
static NSDictionary *CodaSearchMatchLink(NSString *text) {
    if (![text isKindOfClass:NSString.class] || text.length == 0) return nil;
    for (NSDictionary *entry in CodaSearchLinkPatterns()) {
        NSError *error = nil;
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:entry[@"pattern"]
                                                                            options:NSRegularExpressionCaseInsensitive
                                                                              error:&error];
        if (!re) continue;
        NSTextCheckingResult *m = [re firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
        if (!m || m.numberOfRanges < 2) continue;
        NSString *songId = [text substringWithRange:[m rangeAtIndex:1]];
        NSString *url = [text substringWithRange:m.range];
        // 匹配到的往往是没有 scheme 的裸域名（如 music.163.com/song?id=…），补上 https:// 才能打开。
        if (![url hasPrefix:@"http://"] && ![url hasPrefix:@"https://"]) {
            url = [@"https://" stringByAppendingString:url];
        }
        return @{@"platform": entry[@"platform"], @"songId": songId, @"url": url};
    }
    return nil;
}

#pragma mark - 网易云歌名

/// 网易云公开接口取歌名 + 歌手，不用登录。失败就静默放弃，卡片只显示 id。
/// 注意：老版 GET 接口 /api/song/detail/ 已不返回数据，改走 v3 POST 接口
///（实测 2026-12-26 通，返回 {"code":200,"songs":[{"name":…,"ar":[{"name":…}]}]}）。
static void CodaSearchFetchNeteaseTitle(NSString *songId, void (^completion)(NSString *title)) {
    NSURL *url = [NSURL URLWithString:@"https://music.163.com/api/v3/song/detail"];
    if (!url) { completion(nil); return; }
    // body 是 c=[{"id":123}]，方括号、花括号、引号要 percent-encode，id 只含数字可直接拼。
    NSString *bodyString = [NSString stringWithFormat:@"c=%%5B%%7B%%22id%%22%%3A%@%%7D%%5D", songId];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"POST";
    request.timeoutInterval = 8.0;
    request.HTTPBody = [bodyString dataUsingEncoding:NSUTF8StringEncoding];
    [request setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    [request setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15"
   forHTTPHeaderField:@"User-Agent"];
    [[[NSURLSession sharedSession] dataTaskWithRequest:request
                                     completionHandler:^(NSData *data, __unused NSURLResponse *response, NSError *error) {
        NSString *title = nil;
        if (!error && data.length > 0) {
            @try {
                NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                NSArray *songs = json[@"songs"];
                if ([songs isKindOfClass:NSArray.class] && songs.count > 0) {
                    NSDictionary *song = songs[0];
                    NSString *name = song[@"name"];
                    NSArray *artists = song[@"ar"];
                    NSString *artist = nil;
                    if ([artists isKindOfClass:NSArray.class] && artists.count > 0) {
                        artist = artists[0][@"name"];
                    }
                    if ([name isKindOfClass:NSString.class] && name.length > 0) {
                        title = artist.length > 0
                            ? [NSString stringWithFormat:@"《%@》— %@", name, artist]
                            : [NSString stringWithFormat:@"《%@》", name];
                    }
                }
            } @catch (__unused NSException *exception) {
                title = nil;
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(title); });
    }] resume];
}

#pragma mark - 弹卡片

static UIViewController *CodaSearchTopViewController(void) {
    UIWindow *window = nil;
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w.isKeyWindow) { window = w; break; }
    }
    if (!window) window = UIApplication.sharedApplication.windows.firstObject;
    UIViewController *top = window.rootViewController;
    while (top.presentedViewController) top = top.presentedViewController;
    return top;
}

static void CodaSearchShowCard(NSDictionary *link) {
    NSString *platform = link[@"platform"];
    NSString *songId = link[@"songId"];
    NSString *urlString = link[@"url"];
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) return;

    UIViewController *top = CodaSearchTopViewController();
    if (!top || [top isKindOfClass:UIAlertController.class]) return;

    NSString *message = [NSString stringWithFormat:@"%@ · 歌曲 %@", platform, songId];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"检测到歌曲链接"
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];

    UIAlertAction *open = [UIAlertAction actionWithTitle:@"浏览器打开"
                                                   style:UIAlertActionStyleDefault
                                                 handler:^(__unused UIAlertAction *action) {
        [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
    }];
    UIAlertAction *copy = [UIAlertAction actionWithTitle:@"复制链接"
                                                   style:UIAlertActionStyleDefault
                                                 handler:^(__unused UIAlertAction *action) {
        UIPasteboard.generalPasteboard.string = urlString;
    }];
    UIAlertAction *ignore = [UIAlertAction actionWithTitle:@"忽略"
                                                     style:UIAlertActionStyleCancel
                                                   handler:nil];
    [alert addAction:open];
    [alert addAction:copy];
    [alert addAction:ignore];
    alert.preferredAction = open;

    [top presentViewController:alert animated:YES completion:nil];

    // 网易云的链接顺手把真歌名取回来，卡片还在就把 id 换成歌名。
    // （Cyanic 的剪贴板提示只写“发现网易歌曲链接”，不显示歌名，这里超过它。）
    if ([platform isEqualToString:@"网易云音乐"]) {
        __weak UIAlertController *weakAlert = alert;
        CodaSearchFetchNeteaseTitle(songId, ^(NSString *title) {
            UIAlertController *strongAlert = weakAlert;
            if (!title || !strongAlert || !strongAlert.view.window) return;
            strongAlert.message = [NSString stringWithFormat:@"%@ · %@", platform, title];
        });
    }
}

#pragma mark - 入口

static void CodaSearchCheckClipboard(void) {
    if (!CodaSearchClipboardEnabled()) return;
    NSString *text = nil;
    @try {
        UIPasteboard *board = UIPasteboard.generalPasteboard;
        if (!board.hasStrings) return;
        text = board.string;
    } @catch (__unused NSException *exception) {
        return;
    }
    NSDictionary *link = CodaSearchMatchLink(text);
    if (!link) return;

    // 同一条链接冷却期内不再重复弹。
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSString *lastText = [defaults stringForKey:@"CodaSearchLastClipboard"];
    NSDate *lastAt = [defaults objectForKey:@"CodaSearchLastClipboardAt"];
    if ([lastText isEqualToString:text] && lastAt &&
        [[NSDate date] timeIntervalSinceDate:lastAt] < CodaSearchCooldown()) {
        return;
    }
    [defaults setObject:text forKey:@"CodaSearchLastClipboard"];
    [defaults setObject:[NSDate date] forKey:@"CodaSearchLastClipboardAt"];

    NSLog(@"[CodaPlugins/Search] 剪贴板命中 %@ 链接：%@", link[@"platform"], link[@"songId"]);
    CodaSearchShowCard(link);
}

__attribute__((constructor))
static void CodaSearchInitialize(void) {
    @autoreleasepool {
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification
                                                        object:nil
                                                         queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(__unused NSNotification *note) {
            // 等 1 秒再读：刚回前台时登录页、弹窗可能还没落定，避免抢着弹卡片。
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                CodaSearchCheckClipboard();
            });
        }];

        NSLog(@"[CodaPlugins/Search] 已加载 (%@)", CodaSearchVersionMark);
    }
}

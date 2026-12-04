//
//  CarModeDLNA.m
//  Injected tweak for CarMode (iOS).
//
//  Hooks AVSampleBufferDisplayLayer -enqueueSampleBuffer: so every frame CarMode
//  renders (local-screen mode, CarPlay mirror, whatever) is also turned into an
//  MPEG-TS live stream that is announced to a DLNA MediaRenderer over SSDP+SOAP.
//
//  Build:
//    xcrun --sdk iphoneos clang -arch arm64 -dynamiclib -fobjc-arc \
//        -miphoneos-version-min=16.4 -isysroot <sdk> \
//        -framework Foundation -framework UIKit -framework VideoToolbox \
//        -framework CoreMedia -framework CoreVideo -framework Network \
//        -o CarModeDLNA.dylib CarModeDLNA.m
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <objc/runtime.h>
#import <arpa/inet.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <netinet/in.h>
#import <sys/socket.h>
#import <sys/time.h>
#import <unistd.h>
#import <stdlib.h>
#import <string.h>
#import <Block.h>

#pragma mark - TS muxer (C)

#define TS_PKT 188
#define PID_PAT 0x0000
#define PID_PMT 0x1000
#define PID_VID 0x1001

typedef struct {
    uint8_t ccPat, ccPmt, ccVid;
    int64_t lastPts;
    BOOL wroteTables;
} TSMux;

static uint8_t *ts_put_pat(uint8_t *p, uint8_t *cc) {
    uint8_t *q = p;
    *q++ = 0x47;
    *q++ = 0x40;
    *q++ = 0x00;
    *q++ = 0x10 | ((*cc)++ & 0x0F);
    *q++ = 0x00;                      // pointer_field
    uint8_t *sec = q;
    *q++ = 0x00;                      // table_id
    *q++ = 0xB0;                      // section_syntax + len hi
    *q++ = 0x0D;                      // len lo  (13)
    *q++ = 0x00; *q++ = 0x01;         // tsid
    *q++ = 0xC1;                      // version/current
    *q++ = 0x00; *q++ = 0x00;         // section_number / last
    *q++ = 0x00; *q++ = 0x01;         // program 1
    *q++ = 0xE0 | (PID_PMT >> 8);
    *q++ = PID_PMT & 0xFF;
    uint32_t crc = 0xFFFFFFFF;
    for (uint8_t *s = sec; s < q; s++) {
        crc ^= *s;
        for (int i = 0; i < 8; i++) crc = (crc >> 1) ^ (0xEDB88320 & (uint32_t)(-(int32_t)(crc & 1)));
    }
    crc ^= 0xFFFFFFFF;
    *q++ = (crc >> 24) & 0xFF; *q++ = (crc >> 16) & 0xFF;
    *q++ = (crc >> 8) & 0xFF;  *q++ = crc & 0xFF;
    while (q < p + TS_PKT) *q++ = 0xFF;
    return p + TS_PKT;
}

static uint8_t *ts_put_pmt(uint8_t *p, uint8_t *cc) {
    uint8_t *q = p;
    *q++ = 0x47;
    *q++ = 0x40 | ((PID_PMT >> 8) & 0x1F);
    *q++ = PID_PMT & 0xFF;
    *q++ = 0x10 | ((*cc)++ & 0x0F);
    *q++ = 0x00;
    uint8_t *sec = q;
    *q++ = 0x02;
    *q++ = 0xB0;
    *q++ = 0x12;                      // 18: 2+1+1+1+2+2 (before ES) +5 (ES) +4 (CRC)
    *q++ = 0x00; *q++ = 0x01;
    *q++ = 0xC1;
    *q++ = 0x00; *q++ = 0x00;
    *q++ = 0xE0 | (PID_VID >> 8);
    *q++ = PID_VID & 0xFF;
    *q++ = 0xF0; *q++ = 0x00;         // program_info_length 0
    *q++ = 0x1B;                      // stream_type H.264
    *q++ = 0xE0 | (PID_VID >> 8);
    *q++ = PID_VID & 0xFF;
    *q++ = 0xF0; *q++ = 0x00;         // es_info_length 0
    uint32_t crc = 0xFFFFFFFF;
    for (uint8_t *s = sec; s < q; s++) {
        crc ^= *s;
        for (int i = 0; i < 8; i++) crc = (crc >> 1) ^ (0xEDB88320 & (uint32_t)(-(int32_t)(crc & 1)));
    }
    crc ^= 0xFFFFFFFF;
    *q++ = (crc >> 24) & 0xFF; *q++ = (crc >> 16) & 0xFF;
    *q++ = (crc >> 8) & 0xFF;  *q++ = crc & 0xFF;
    while (q < p + TS_PKT) *q++ = 0xFF;
    return p + TS_PKT;
}

// Writes adaptation_field: af[0] = flags, then 6 PCR bytes. Caller sets the
// adaptation_field_length byte separately.
static void ts_write_pcr(uint8_t *af, int64_t pcr90) {
    af[0] = 0x10;                     // PCR_flag
    uint64_t base = (uint64_t)pcr90 & 0x1FFFFFFFFULL;
    af[1] = (uint8_t)(base >> 25);
    af[2] = (uint8_t)(base >> 17);
    af[3] = (uint8_t)(base >> 9);
    af[4] = (uint8_t)(base >> 1);
    af[5] = (uint8_t)(((base & 1) << 7) | 0x7E);
    af[6] = 0x00;                     // reserved(6) + PCR_ext(9)
}

// Feed one Annex-B access unit. `pts90` in 90kHz; keyframe triggers PAT/PMT resend.
static void ts_feed(TSMux *m, NSMutableData *out, const uint8_t *au, size_t len, int64_t pts90, BOOL keyframe) {
    if (!m->wroteTables || keyframe) {
        uint8_t buf[TS_PKT * 2];
        ts_put_pat(buf, &m->ccPat);
        ts_put_pmt(buf + TS_PKT, &m->ccPmt);
        [out appendBytes:buf length:TS_PKT * 2];
        m->wroteTables = YES;
    }
    // PES header
    uint8_t pes[14];
    size_t hdr = 0;
    pes[hdr++] = 0x00; pes[hdr++] = 0x00; pes[hdr++] = 0x01; pes[hdr++] = 0xE0; // video
    pes[hdr++] = 0x00; pes[hdr++] = 0x00;   // PES_packet_length = 0 (unbounded video)
    pes[hdr++] = 0x80;                      // 10 + flags
    pes[hdr++] = 0x80;                      // PTS only
    pes[hdr++] = 0x05;                      // header_data_length
    uint64_t p = (uint64_t)pts90 & 0x1FFFFFFFFULL;
    pes[hdr++] = (uint8_t)(0x21 | ((p >> 29) & 0x0E));
    pes[hdr++] = (uint8_t)((p >> 22) & 0xFF);
    pes[hdr++] = (uint8_t)(0x01 | ((p >> 14) & 0xFE));
    pes[hdr++] = (uint8_t)((p >> 7) & 0xFF);
    pes[hdr++] = (uint8_t)(0x01 | ((p << 1) & 0xFE));

    size_t total = hdr + len;
    size_t sent = 0;
    BOOL first = YES;
    while (sent < total) {
        uint8_t pkt[TS_PKT];
        memset(pkt, 0xFF, TS_PKT);
        pkt[0] = 0x47;
        pkt[1] = (uint8_t)((first ? 0x40 : 0x00) | ((PID_VID >> 8) & 0x1F));
        pkt[2] = (uint8_t)(PID_VID & 0xFF);

        size_t rem = total - sent;
        BOOL needPcr = first;
        // adaptation_field_length counts the flags byte plus any stuffing.
        // 188 = 4 (header) + 1 (af_len) + afLen + payload  =>  payload = 183 - afLen
        size_t afLen = 0;
        BOOL hasAF = NO;
        if (needPcr) { afLen = 7; hasAF = YES; }
        else if (rem <= 183) { afLen = 183 - rem; hasAF = YES; }   // afLen may be 0

        pkt[3] = (uint8_t)(((hasAF ? 0x30 : 0x10)) | (m->ccVid & 0x0F));
        m->ccVid = (m->ccVid + 1) & 0x0F;

        size_t pos = 4;
        if (hasAF) {
            pkt[pos++] = (uint8_t)afLen;
            if (needPcr) {
                uint8_t pcr[7];
                ts_write_pcr(pcr, pts90 * 300);
                memcpy(&pkt[pos], pcr, 7);
                pos += 7;
            } else {
                if (afLen > 0) {
                    pkt[pos++] = 0x00;                       // flags
                    for (size_t k = 1; k < afLen; k++) pkt[pos++] = 0xFF;
                }
            }
        }

        size_t cap = TS_PKT - pos;
        size_t take = rem < cap ? rem : cap;
        for (size_t i = 0; i < take; i++) {
            size_t src = sent + i;
            pkt[pos + i] = src < hdr ? pes[src] : au[src - hdr];
        }
        sent += take;
        [out appendBytes:pkt length:TS_PKT];
        first = NO;
    }
    m->lastPts = pts90;
}

#pragma mark - helpers

static BOOL au_is_keyframe(const uint8_t *b, size_t n) {
    size_t i = 0;
    while (i + 4 < n) {
        if (b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 0 && b[i + 3] == 1) {
            if ((b[i + 4] & 0x1F) == 5) return YES;
            i += 4;
        } else { i++; }
    }
    return NO;
}

static NSString *lan_ip(void) {
    struct ifaddrs *ifa = NULL;
    NSString *best = nil;
    if (getifaddrs(&ifa) != 0) return nil;
    for (struct ifaddrs *p = ifa; p; p = p->ifa_next) {
        if (!p->ifa_addr || p->ifa_addr->sa_family != AF_INET) continue;
        if (!(p->ifa_flags & IFF_UP) || (p->ifa_flags & IFF_LOOPBACK)) continue;
        NSString *ip = [NSString stringWithUTF8String:inet_ntoa(((struct sockaddr_in *)p->ifa_addr)->sin_addr)];
        if (!ip.length || [ip hasPrefix:@"169.254"]) continue;
        if (!best) best = ip;
    }
    freeifaddrs(ifa);
    return best;
}

#pragma mark - HTTP live TS server

@interface CMLiveClient : NSObject
@property (nonatomic, assign) int fd;
@property (nonatomic, assign) BOOL live;
@property (nonatomic, assign) BOOL headSent;
@end

@implementation CMLiveClient
@end

@interface CMLiveServer : NSObject
@property (nonatomic, assign) uint16_t port;
@property (nonatomic, strong) NSMutableData *pending;
@property (nonatomic, strong) NSMutableArray<CMLiveClient *> *clients;
- (BOOL)start;
- (void)pushTS:(NSData *)data;
- (NSString *)streamURL;
@end

@implementation CMLiveServer {
    int _listenFD;
    dispatch_queue_t _readQ;
    dispatch_queue_t _writeQ;
    BOOL _running;
}

- (instancetype)initWithPort:(uint16_t)port {
    if ((self = [super init])) {
        _port = port;
        _clients = [NSMutableArray array];
        _pending = [NSMutableData data];
        _readQ = dispatch_queue_create("carmode.dlna.http.read", DISPATCH_QUEUE_CONCURRENT);
        _writeQ = dispatch_queue_create("carmode.dlna.http.write", DISPATCH_QUEUE_SERIAL);
        _listenFD = -1;
    }
    return self;
}

- (BOOL)start {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return NO;
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in a;
    memset(&a, 0, sizeof(a));
    a.sin_family = AF_INET;
    a.sin_addr.s_addr = htonl(INADDR_ANY);
    a.sin_port = htons(_port);
    if (bind(fd, (struct sockaddr *)&a, sizeof(a)) != 0) { close(fd); return NO; }
    if (listen(fd, 8) != 0) { close(fd); return NO; }
    _listenFD = fd;
    _running = YES;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        while (self->_running) {
            struct sockaddr_in peer;
            socklen_t pl = sizeof(peer);
            int c = accept(self->_listenFD, (struct sockaddr *)&peer, &pl);
            if (c < 0) { usleep(20000); continue; }
            int one2 = 1;
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one2, sizeof(one2));
            setsockopt(c, SOL_SOCKET, SO_SNDTIMEO, &(struct timeval){3, 0}, sizeof(struct timeval));
            CMLiveClient *cl = [CMLiveClient new];
            cl.fd = c;
            dispatch_async(self->_readQ, ^{
                [self handleClient:cl];
            });
        }
    });
    return YES;
}

- (void)handleClient:(CMLiveClient *)cl {
    char buf[4096];
    NSMutableData *req = [NSMutableData data];
    // Blocking-ish read of the request headers only.
    while (req.length < 65536) {
        ssize_t n = recv(cl.fd, buf, sizeof(buf), 0);
        if (n <= 0) { [self dropClient:cl]; return; }
        [req appendBytes:buf length:(NSUInteger)n];
        if ([req rangeOfData:[@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding]
                      options:0 range:NSMakeRange(0, req.length)].location != NSNotFound) break;
    }
    NSString *head = [[NSString alloc] initWithData:req encoding:NSUTF8StringEncoding] ?: @"";
    NSString *path = @"/";
    if ([head hasPrefix:@"GET "]) {
        NSArray *parts = [head componentsSeparatedByString:@" "];
        if (parts.count > 1) path = parts[1];
    }
    if ([path hasPrefix:@"/live.ts"]) {
        NSString *h = @"HTTP/1.1 200 OK\r\n"
                       "Content-Type: video/mp2t\r\n"
                       "Connection: close\r\n"
                       "Transfer-Encoding: chunked\r\n"
                       "Access-Control-Allow-Origin: *\r\n"
                       "Cache-Control: no-cache, no-store\r\n\r\n";
        send(cl.fd, h.UTF8String, strlen(h.UTF8String), 0);
        cl.headSent = YES;
        cl.live = YES;
        @synchronized (self.clients) { [self.clients addObject:cl]; }
        if (self.pending.length) [self writeTS:self.pending to:cl];
        return;
    }
    // Info page so the user can sanity-check from a browser.
    NSString *body = [NSString stringWithFormat:
        @"<!doctype html><meta name=viewport content='width=device-width,initial-scale=1'>"
         "<body style='background:#0b0c0e;color:#e8ecf1;font:16px -apple-system;padding:24px'>"
         "<h2>CarCast DLNA bridge</h2><p>stream: <code>%@</code></p>"
         "<p>state: %@</p></body>",
        [self streamURL], self.clients.count ? @"casting" : @"idle"];
    NSData *b = [body dataUsingEncoding:NSUTF8StringEncoding];
    NSString *h = [NSString stringWithFormat:
        @"HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n"
         "Content-Length: %lu\r\nConnection: close\r\n\r\n", (unsigned long)b.length];
    send(cl.fd, h.UTF8String, strlen(h.UTF8String), 0);
    send(cl.fd, b.bytes, b.length, 0);
    [self dropClient:cl];
}

- (void)writeTS:(NSData *)ts to:(CMLiveClient *)cl {
    if (!cl.live || !cl.headSent || ts.length == 0) return;
    dispatch_async(self->_writeQ, ^{
        if (!cl.live || cl.fd < 0) return;
        NSMutableData *out = [NSMutableData dataWithCapacity:ts.length + 16];
        NSString *hdr = [NSString stringWithFormat:@"%lx\r\n", (unsigned long)ts.length];
        [out appendData:[hdr dataUsingEncoding:NSUTF8StringEncoding]];
        [out appendData:ts];
        [out appendBytes:"\r\n" length:2];
        const uint8_t *p = out.bytes;
        size_t left = out.length;
        while (left > 0) {
            ssize_t w = send(cl.fd, p, left, 0);
            if (w <= 0) { [self dropClient:cl]; return; }
            p += w;
            left -= (size_t)w;
        }
    });
}

- (void)dropClient:(CMLiveClient *)cl {
    @synchronized (self.clients) { [self.clients removeObject:cl]; }
    if (cl.fd >= 0) { close(cl.fd); cl.fd = -1; }
    cl.live = NO;
}

- (void)pushTS:(NSData *)data {
    if (data.length == 0) return;
    @synchronized (self) {
        [self.pending appendData:data];
        // Keep at most ~1.5s of backlog; a stalled sink must not grow memory.
        if (self.pending.length > 1024 * 1024) {
            NSUInteger cut = self.pending.length - 512 * 1024;
            [self.pending replaceBytesInRange:NSMakeRange(0, cut) withBytes:NULL length:0];
        }
    }
    NSArray<CMLiveClient *> *snapshot;
    @synchronized (self.clients) { snapshot = [self.clients copy]; }
    for (CMLiveClient *c in snapshot) [self writeTS:data to:c];
}

- (NSString *)streamURL {
    NSString *ip = lan_ip() ?: @"127.0.0.1";
    return [NSString stringWithFormat:@"http://%@:%u/live.ts", ip, (unsigned)_port];
}
@end

#pragma mark - SSDP discovery + SOAP control

@interface CMSoapRenderer : NSObject
@property (nonatomic, copy) NSString *friendlyName;
@property (nonatomic, copy) NSString *controlURL;
@property (nonatomic, copy) NSString *connectionURL;
@end

@implementation CMSoapRenderer
@end

@interface CMSoap : NSObject
@property (nonatomic, strong) NSMutableArray<CMSoapRenderer *> *found;
@property (nonatomic, strong) dispatch_semaphore_t done;
- (void)discoverWithTimeout:(NSTimeInterval)timeout completion:(void (^)(CMSoapRenderer *))completion;
- (void)playURL:(NSString *)url title:(NSString *)title on:(CMSoapRenderer *)r;
@end

@implementation CMSoap

- (void)discoverWithTimeout:(NSTimeInterval)timeout completion:(void (^)(CMSoapRenderer *))completion {
    self.found = [NSMutableArray array];
    self.done = dispatch_semaphore_create(0);

    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return;
    int ttl = 2;
    setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, sizeof(ttl));
    struct timeval tv = {1, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    const char *msg =
        "M-SEARCH * HTTP/1.1\r\n"
        "HOST: 239.255.255.250:1900\r\n"
        "MAN: \"ssdp:discover\"\r\n"
        "MX: 2\r\n"
        "ST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n\r\n";
    struct sockaddr_in dst;
    memset(&dst, 0, sizeof(dst));
    dst.sin_family = AF_INET;
    dst.sin_port = htons(1900);
    inet_pton(AF_INET, "239.255.255.250", &dst.sin_addr);

    NSMutableSet<NSString *> *locations = [NSMutableSet set];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        while ([deadline timeIntervalSinceNow] > 0) {
            sendto(fd, msg, strlen(msg), 0, (struct sockaddr *)&dst, sizeof(dst));
            char buf[2048];
            struct sockaddr_in from;
            socklen_t fl = sizeof(from);
            ssize_t n = recvfrom(fd, buf, sizeof(buf) - 1, 0, (struct sockaddr *)&from, &fl);
            if (n > 0) {
                buf[n] = 0;
                NSString *resp = [NSString stringWithUTF8String:buf] ?: @"";
                for (NSString *line in [resp componentsSeparatedByString:@"\r\n"]) {
                    if ([line.lowercaseString hasPrefix:@"location:"]) {
                        NSString *loc = [[line substringFromIndex:9]
                            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                        if (loc.length) {
                            @synchronized (self) { [locations addObject:loc]; }
                        }
                    }
                }
            }
            usleep(400000);
        }
        close(fd);
        NSArray *locs;
        @synchronized (self) { locs = locations.allObjects; }
        for (NSString *loc in locs) {
            CMSoapRenderer *r = [self fetchDescription:loc];
            if (r) {
                @synchronized (self) { [self.found addObject:r]; }
                dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(r); });
            }
        }
        dispatch_semaphore_signal(self.done);
    });
}

- (CMSoapRenderer *)fetchDescription:(NSString *)location {
    NSURL *u = [NSURL URLWithString:location];
    if (!u) return nil;
    __block NSData *xml = nil;
    dispatch_semaphore_t s = dispatch_semaphore_create(0);
    NSURLSessionDataTask *t = [[NSURLSession sharedSession]
        dataTaskWithURL:u completionHandler:^(NSData *d, NSURLResponse *resp, NSError *e) {
            xml = d;
            dispatch_semaphore_signal(s);
        }];
    [t resume];
    dispatch_semaphore_wait(s, dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC));

    NSString *text = xml ? [[NSString alloc] initWithData:xml encoding:NSUTF8StringEncoding] : nil;
    if (!text) return nil;

    CMSoapRenderer *r = [CMSoapRenderer new];
    r.friendlyName = [CMSoap tag:@"friendlyName" in:text] ?: @"DLNA";
    NSString *base = [NSString stringWithFormat:@"%@://%@", u.scheme, u.host];
    NSString *ctl = [CMSoap serviceControlURLin:text];
    r.controlURL = ctl.length ? [CMSoap absolute:ctl base:base] : nil;
    r.connectionURL = r.controlURL;
    return r.controlURL.length ? r : nil;
}

+ (NSString *)tag:(NSString *)name in:(NSString *)text {
    NSString *open = [NSString stringWithFormat:@"<%@>", name];
    NSString *close = [NSString stringWithFormat:@"</%@>", name];
    NSRange a = [text rangeOfString:open];
    if (a.location == NSNotFound) return nil;
    NSRange b = [text rangeOfString:close options:0
                               range:NSMakeRange(NSMaxRange(a), text.length - NSMaxRange(a))];
    if (b.location == NSNotFound) return nil;
    return [text substringWithRange:NSMakeRange(NSMaxRange(a), b.location - NSMaxRange(a))];
}

+ (NSString *)serviceControlURLin:(NSString *)text {
    // Prefer the AVTransport service block.
    NSRange av = [text rangeOfString:@"urn:schemas-upnp-org:service:AVTransport:1"];
    if (av.location == NSNotFound) return nil;
    NSString *tail = [text substringFromIndex:av.location];
    NSRange end = [tail rangeOfString:@"</service>"];
    NSString *block = end.location == NSNotFound ? tail : [tail substringToIndex:NSMaxRange(end)];
    return [self tag:@"controlURL" in:block];
}

+ (NSString *)absolute:(NSString *)path base:(NSString *)base {
    if ([path hasPrefix:@"http://"] || [path hasPrefix:@"https://"]) return path;
    if ([path hasPrefix:@"/"]) return [base stringByAppendingString:path];
    return [base stringByAppendingFormat:@"/%@", path];
}

- (void)playURL:(NSString *)url title:(NSString *)title on:(CMSoapRenderer *)r {
    if (!r.controlURL) return;
    NSString *safeTitle = [(title ?: @"CarCast") stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"];
    NSString *meta = [NSString stringWithFormat:
        @"&lt;DIDL-Lite xmlns=&quot;urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/&quot; "
         "xmlns:dc=&quot;http://purl.org/dc/elements/1.1/&quot; "
         "xmlns:upnp=&quot;urn:schemas-upnp-org:metadata-1-0/upnp/&quot;&gt;"
         "&lt;item id=&quot;0&quot; parentID=&quot;-1&quot; restricted=&quot;1&quot;&gt;"
         "&lt;dc:title&gt;%@&lt;/dc:title&gt;"
         "&lt;upnp:class&gt;object.item.videoItem&lt;/upnp:class&gt;"
         "&lt;res protocolInfo=&quot;http-get:*:video/mp2t:DLNA.ORG_OP=00;DLNA.ORG_CI=0;"
         "DLNA.ORG_FLAGS=01700000000000000000000000000000&quot;&gt;%@&lt;/res&gt;"
         "&lt;/item&gt;&lt;/DIDL-Lite&gt;", safeTitle, url];

    [self post:r.controlURL service:@"AVTransport" action:@"SetAVTransportURI"
          args:@{@"InstanceID": @"0", @"CurrentURI": url, @"CurrentURIMetaData": meta}
          then:^(BOOL ok) {
        [self post:r.controlURL service:@"AVTransport" action:@"Play"
              args:@{@"InstanceID": @"0", @"Speed": @"1"} then:^(BOOL ok2) {
            NSLog(@"[CarCast] DLNA play %@ -> %@", ok ? @"uri ok" : @"uri fail", ok2 ? @"ok" : @"fail");
        }];
    }];
}

- (void)post:(NSString *)controlURL service:(NSString *)service action:(NSString *)action
        args:(NSDictionary<NSString *, NSString *> *)args then:(void (^)(BOOL))then {
    NSMutableString *body = [NSMutableString string];
    [body appendFormat:@"<?xml version=\"1.0\" encoding=\"utf-8\"?>"
        "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" "
        "s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body>"
        "<u:%@ xmlns:u=\"urn:schemas-upnp-org:service:%@:1\">", action, service];
    for (NSString *k in args) {
        [body appendFormat:@"<%@>%@</%@>", k, args[k], k];
    }
    [body appendFormat:@"</u:%@></s:Body></s:Envelope>", action];

    NSMutableURLRequest *rq = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:controlURL]];
    rq.HTTPMethod = @"POST";
    rq.timeoutInterval = 6;
    [rq setValue:[NSString stringWithFormat:@"\"urn:schemas-upnp-org:service:%@:1#%@\"", service, action]
          forHTTPHeaderField:@"SOAPACTION"];
    [rq setValue:@"text/xml; charset=\"utf-8\"" forHTTPHeaderField:@"Content-Type"];
    rq.HTTPBody = [body dataUsingEncoding:NSUTF8StringEncoding];

    [[[NSURLSession sharedSession] dataTaskWithRequest:rq
        completionHandler:^(NSData *d, NSURLResponse *resp, NSError *e) {
            NSInteger code = [(NSHTTPURLResponse *)resp statusCode];
            BOOL ok = (code >= 200 && code < 300);
            if (!ok && d) {
                NSLog(@"[CarCast] SOAP %@ -> %ld %@", action, (long)code,
                      [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding]);
            }
            if (then) then(ok);
        }] resume];
}
@end

#pragma mark - Synthetic frames (fallback when CarMode has nothing to decode)

typedef void (^CMSynthHandler)(CMSampleBufferRef sb);

@interface CMSynth : NSObject
@property (nonatomic, copy) CMSynthHandler handler;
@property (nonatomic, assign) BOOL running;
- (void)start;
- (void)stop;
@end

// Declared after the interface so the callback body can reach the property.
static void cm_synth_encode_cb(void *refcon, void *frameRefcon, OSStatus status,
                               VTEncodeInfoFlags flags, CMSampleBufferRef sb) {
    if (status != noErr || !sb) return;
    CMSynth *s = (__bridge CMSynth *)refcon;
    CMSynthHandler h = s.handler;
    if (h) h(sb);
}

@implementation CMSynth {
    VTCompressionSessionRef _session;
    dispatch_source_t _timer;
    uint64_t _frame;
    size_t _w, _h;
}

- (instancetype)init {
    if ((self = [super init])) { _w = 1280; _h = 480; }
    return self;
}

- (BOOL)setupEncoder {
    if (_session) return YES;
    NSDictionary *spec = @{
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (__bridge NSString *)kCVPixelBufferWidthKey: @(_w),
        (__bridge NSString *)kCVPixelBufferHeightKey: @(_h),
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{}
    };
    OSStatus st = VTCompressionSessionCreate(kCFAllocatorDefault, (int32_t)_w, (int32_t)_h,
                                             kCMVideoCodecType_H264, NULL,
                                             (__bridge CFDictionaryRef)spec, NULL,
                                             cm_synth_encode_cb, (__bridge void *)self, &_session);
    if (st != noErr || !_session) {
        NSLog(@"[CarCast] synth encoder unavailable (%d)", (int)st);
        _session = NULL;
        return NO;
    }
    VTSessionSetProperty(_session, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    VTSessionSetProperty(_session, kVTCompressionPropertyKey_ProfileLevel,
                         kVTProfileLevel_H264_Main_AutoLevel);
    VTSessionSetProperty(_session, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    VTSessionSetProperty(_session, kVTCompressionPropertyKey_AverageBitRate,
                         (__bridge CFTypeRef)@(2500000));
    VTSessionSetProperty(_session, kVTCompressionPropertyKey_MaxKeyFrameInterval,
                         (__bridge CFTypeRef)@(15));
    VTCompressionSessionPrepareToEncodeFrames(_session);
    return YES;
}

- (void)drawInto:(CGContextRef)c index:(uint64_t)idx {
    const CGFloat W = _w, H = _h;

    // Background
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGFloat top[4] = {0.055f, 0.062f, 0.075f, 1.0f};
    CGFloat bot[4] = {0.020f, 0.024f, 0.030f, 1.0f};
    CGColorRef c1 = CGColorCreate(rgb, top);
    CGColorRef c2 = CGColorCreate(rgb, bot);
    CGGradientRef grad = CGGradientCreateWithColors(rgb, (__bridge CFArrayRef)@[
        (__bridge id)c1, (__bridge id)c2], NULL);
    CGContextDrawLinearGradient(c, grad, CGPointMake(0, H), CGPointMake(0, 0), 0);
    CGGradientRelease(grad);
    CGColorRelease(c1); CGColorRelease(c2);
    CGColorSpaceRelease(rgb);

    UIGraphicsPushContext(c);

    // Cards
    CGFloat cardY = H * 0.30f;
    CGFloat cardH = H * 0.50f;
    CGFloat leftW = W * 0.56f;
    UIBezierPath *left = [UIBezierPath bezierPathWithRoundedRect:
        CGRectMake(W * 0.035f, cardY, leftW, cardH) cornerRadius:18];
    [[UIColor colorWithWhite:1.0 alpha:0.06f] setFill];
    [left fill];

    CGFloat rx = W * 0.035f + leftW + W * 0.025f;
    CGFloat rightW = W - rx - W * 0.035f;
    UIBezierPath *right = [UIBezierPath bezierPathWithRoundedRect:
        CGRectMake(rx, cardY, rightW, cardH) cornerRadius:18];
    [[UIColor colorWithWhite:1.0 alpha:0.06f] setFill];
    [right fill];

    // Left card: now playing
    NSDictionary *big = @{ NSFontAttributeName: [UIFont systemFontOfSize:34 weight:UIFontWeightSemibold],
                           NSForegroundColorAttributeName: [UIColor whiteColor] };
    NSDictionary *small = @{ NSFontAttributeName: [UIFont systemFontOfSize:19 weight:UIFontWeightRegular],
                             NSForegroundColorAttributeName: [UIColor colorWithWhite:0.65f alpha:1.0f] };
    [[NSString stringWithFormat:@"CarMode DLNA"] drawAtPoint:CGPointMake(W * 0.065f, cardY + 24) withAttributes:big];
    [[NSString stringWithFormat:@"已连接 · 车机投屏中"] drawAtPoint:CGPointMake(W * 0.065f, cardY + 68) withAttributes:small];

    // Progress bar animating so the sink sees motion
    CGFloat pw = leftW - W * 0.06f;
    CGFloat py = cardY + cardH - 46;
    UIBezierPath *track = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(W * 0.065f, py, pw, 6) cornerRadius:3];
    [[UIColor colorWithWhite:1.0 alpha:0.14f] setFill];
    [track fill];
    CGFloat prog = (CGFloat)((idx % 150) / 150.0);
    UIBezierPath *fillbar = [UIBezierPath bezierPathWithRoundedRect:
        CGRectMake(W * 0.065f, py, MAX(6.0f, pw * prog), 6) cornerRadius:3];
    [[UIColor colorWithRed:0.235f green:0.784f blue:0.635f alpha:1.0f] setFill];
    [fillbar fill];

    // Right card: clock + status
    NSDateFormatter *df = [NSDateFormatter new];
    df.dateFormat = @"HH:mm";
    NSString *clock = [df stringFromDate:[NSDate date]];
    NSDictionary *clockAttrs = @{ NSFontAttributeName: [UIFont monospacedDigitSystemFontOfSize:64 weight:UIFontWeightLight],
                                  NSForegroundColorAttributeName: [UIColor whiteColor] };
    CGSize cs = [clock sizeWithAttributes:clockAttrs];
    [clock drawAtPoint:CGPointMake(rx + (rightW - cs.width) / 2, cardY + 34) withAttributes:clockAttrs];
    NSString *state = [NSString stringWithFormat:@"HTTP :8080  ·  %llu 帧", idx];
    CGSize ss = [state sizeWithAttributes:small];
    [state drawAtPoint:CGPointMake(rx + (rightW - ss.width) / 2, cardY + cardH - 52) withAttributes:small];

    // Status bar
    NSDictionary *bar = @{ NSFontAttributeName: [UIFont systemFontOfSize:17 weight:UIFontWeightMedium],
                           NSForegroundColorAttributeName: [UIColor colorWithWhite:0.72f alpha:1.0f] };
    [@"< CarMode" drawAtPoint:CGPointMake(W * 0.035f, 18) withAttributes:bar];
    CGSize bs = [clock sizeWithAttributes:bar];
    [clock drawAtPoint:CGPointMake((W - bs.width) / 2, 18) withAttributes:bar];

    // Dock
    CGFloat dockY = H - 74;
    UIBezierPath *dock = [UIBezierPath bezierPathWithRoundedRect:
        CGRectMake(W * 0.13f, dockY, W * 0.74f, 62) cornerRadius:16];
    [[UIColor colorWithWhite:1.0 alpha:0.08f] setFill];
    [dock fill];

    NSArray *glyphs = @[@"📞", @"🗺", @"♫", @"⚙"];
    NSDictionary *glyphAttrs = @{ NSFontAttributeName: [UIFont systemFontOfSize:26] };
    CGFloat step = (W * 0.74f) / glyphs.count;
    for (NSUInteger i = 0; i < glyphs.count; i++) {
        CGSize gs = [glyphs[i] sizeWithAttributes:glyphAttrs];
        CGFloat cx = W * 0.13f + step * i + (step - gs.width) / 2;
        [glyphs[i] drawAtPoint:CGPointMake(cx, dockY + (62 - gs.height) / 2) withAttributes:glyphAttrs];
    }

    UIGraphicsPopContext();
}

- (void)tick {
    if (!_session && ![self setupEncoder]) return;

    CVPixelBufferRef pb = NULL;
    NSDictionary *attrs = @{ (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{} };
    if (CVPixelBufferCreate(kCFAllocatorDefault, _w, _h, kCVPixelFormatType_32BGRA,
                            (__bridge CFDictionaryRef)attrs, &pb) != kCVReturnSuccess || !pb) {
        return;
    }

    CVPixelBufferLockBaseAddress(pb, 0);
    void *base = CVPixelBufferGetBaseAddress(pb);
    size_t bpr = CVPixelBufferGetBytesPerRow(pb);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef c = CGBitmapContextCreate(base, _w, _h, 8, bpr, cs,
        kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    if (c) {
        [self drawInto:c index:_frame];
        CGContextRelease(c);
    }
    CGColorSpaceRelease(cs);
    CVPixelBufferUnlockBaseAddress(pb, 0);

    // Ask for a keyframe through the per-frame options; the property form of
    // this is not available on every iOS build.
    NSDictionary *frameProps = nil;
    if (_frame % 15 == 0) {
        frameProps = @{ (__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame: @YES };
    }

    CMTime pts = CMTimeMake((int64_t)(_frame * (90000 / 15)), 90000);
    VTCompressionSessionEncodeFrame(_session, pb, pts, CMTimeMake(1, 15),
                                    (__bridge CFDictionaryRef)frameProps, NULL, NULL);
    CVPixelBufferRelease(pb);
    _frame++;
}

- (void)start {
    if (self.running) return;
    if (![self setupEncoder]) return;
    self.running = YES;

    dispatch_queue_t q = dispatch_queue_create("carmode.dlna.synth", DISPATCH_QUEUE_SERIAL);
    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_timer(_timer, dispatch_time(DISPATCH_TIME_NOW, 0),
                              NSEC_PER_SEC / 15, NSEC_PER_MSEC * 5);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(_timer, ^{ [weakSelf tick]; });
    dispatch_resume(_timer);
    NSLog(@"[CarCast] fallback renderer started (%zux%zu @15fps)", _w, _h);
}

- (void)stop {
    if (!self.running) return;
    self.running = NO;
    if (_timer) {
        dispatch_source_cancel(_timer);
        _timer = nil;
    }
    NSLog(@"[CarCast] fallback renderer stopped");
}

- (void)dealloc {
    if (_session) {
        VTCompressionSessionInvalidate(_session);
        CFRelease(_session);
    }
}

@end

#pragma mark - Bridge

@interface CMBridge : NSObject
@property (nonatomic, assign) TSMux *muxer;      // calloc'd, lives for the app's life
@property (nonatomic, strong) CMLiveServer *server;
@property (nonatomic, strong) CMSoap *soap;
@property (nonatomic, strong) CMSynth *synth;
@property (nonatomic, strong) NSTimer *watchdog;
@property (nonatomic, assign) NSTimeInterval lastRealFrameAt;
@property (nonatomic, assign) int64_t ptsOffset;
@property (nonatomic, assign) BOOL started;
@property (nonatomic, assign) BOOL haveOffset;
@property (nonatomic, assign) uint64_t frameCount;
@end

static CMBridge *gBridge = nil;

@implementation CMBridge

+ (instancetype)shared {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gBridge = [CMBridge new];
        gBridge.muxer = calloc(1, sizeof(TSMux));
        gBridge.server = [[CMLiveServer alloc] initWithPort:8080];
        gBridge.soap = [CMSoap new];
        gBridge.synth = [CMSynth new];
        __weak CMBridge *weakBridge = gBridge;
        gBridge.synth.handler = ^(CMSampleBufferRef sb) {
            [weakBridge feedEncodedSampleBuffer:sb isSynthetic:YES];
        };
    });
    return gBridge;
}

- (void)startIfNeeded {
    if (self.started) return;
    self.started = YES;
    BOOL ok = [self.server start];
    NSLog(@"[CarCast] http server %@ url=%@", ok ? @"up" : @"fail", self.server.streamURL);
    if (!ok) return;

    // CarMode only produces frames while it is actually decoding something. With
    // no CarPlay accessory there is nothing to decode, so start our own renderer
    // as the fallback producer and turn it off once real frames show up.
    [self.synth start];
    [self startWatchdog];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self.soap discoverWithTimeout:3.0 completion:^(CMSoapRenderer *r) {
            if (!r.controlURL) {
                NSLog(@"[CarCast] no DLNA renderer found");
                return;
            }
            NSLog(@"[CarCast] renderer %@ -> %@", r.friendlyName, r.controlURL);
            [self.soap playURL:self.server.streamURL title:@"CarMode DLNA" on:r];
        }];
    });
}

// Switch back to the synthetic renderer if real frames stop arriving, so the
// stream never dies on the sink mid-session.
- (void)startWatchdog {
    if (self.watchdog) return;
    self.watchdog = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *t) {
        if (self.synth.running) return;
        NSTimeInterval idle = [NSDate date].timeIntervalSince1970 - self.lastRealFrameAt;
        if (idle > 3.0) {
            NSLog(@"[CarCast] no frames for %.0fs, falling back to synthetic", idle);
            [self resetMuxState];
            [self.synth start];
        }
    }];
}

- (void)resetMuxState {
    // Only force the tables to be re-emitted. Continuity counters and the PTS
    // clock stay as they are: a sink that sees PTS jump backwards or a CC jump
    // mid-stream tends to tear the picture down instead of resyncing.
    self.muxer->wroteTables = NO;
    self.haveOffset = NO;
}

- (void)feedSampleBuffer:(CMSampleBufferRef)sb {
    [self processSampleBuffer:sb synthetic:NO];
}

- (void)feedEncodedSampleBuffer:(CMSampleBufferRef)sb isSynthetic:(BOOL)synthetic {
    [self processSampleBuffer:sb synthetic:synthetic];
}

- (void)processSampleBuffer:(CMSampleBufferRef)sb synthetic:(BOOL)synthetic {
    if (!CMSampleBufferDataIsReady(sb)) return;
    if (!synthetic) {
        self.lastRealFrameAt = [NSDate date].timeIntervalSince1970;
        if (self.synth.running) {
            NSLog(@"[CarCast] real frames arrived, stopping fallback renderer");
            [self.synth stop];
            [self resetMuxState];
        }
    }

    CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sb);
    if (!fmt || CMFormatDescriptionGetMediaType(fmt) != kCMMediaType_Video) return;
    if (CMFormatDescriptionGetMediaSubType(fmt) != kCMVideoCodecType_H264) return;

    // Sample buffers from CarPlay arrive as AVCC (length-prefixed) NAL units.
    // Some are non-contiguous; make a contiguous copy before walking them.
    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
    if (!bb) return;

    size_t totalLen = CMBlockBufferGetDataLength(bb);
    if (totalLen < 4) return;

    uint8_t *data = NULL;
    size_t contiguous = 0;
    size_t len = 0;
    CMBlockBufferRef flat = NULL;

    OSStatus st = CMBlockBufferGetDataPointer(bb, 0, &contiguous, &len, (char **)&data);
    if (st != noErr || data == NULL || contiguous < len) {
        // Non-contiguous block buffer: flatten it once.
        if (flat) { CFRelease(flat); flat = NULL; }
        if (CMBlockBufferCreateContiguous(kCFAllocatorDefault, bb, kCFAllocatorDefault, NULL, 0,
                                          totalLen, 0, &flat) != noErr || !flat) {
            return;
        }
        st = CMBlockBufferGetDataPointer(flat, 0, NULL, &len, (char **)&data);
        if (st != noErr || !data || len < 4) {
            CFRelease(flat);
            return;
        }
    }

    size_t psCount = 0;
    int nalLenSize = 4;
    if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, 0, NULL, NULL, &psCount, &nalLenSize) != noErr) {
        if (flat) CFRelease(flat);
        return;
    }
    if (nalLenSize != 4 && nalLenSize != 2 && nalLenSize != 1) nalLenSize = 4;

    // Pass 1: find whether this access unit carries an IDR slice.
    size_t i = 0;
    BOOL keyframe = NO;
    while (i + (size_t)nalLenSize <= len) {
        uint32_t nalLen = 0;
        for (int b = 0; b < nalLenSize; b++) nalLen = (nalLen << 8) | (uint8_t)data[i + b];
        i += nalLenSize;
        if (nalLen == 0 || i + nalLen > len) break;
        if ((data[i] & 0x1F) == 5) keyframe = YES;
        i += nalLen;
    }

    NSMutableData *annexb = [NSMutableData dataWithCapacity:len + 128];
    const uint8_t sc[4] = {0, 0, 0, 1};

    if (keyframe) {
        for (size_t k = 0; k < psCount; k++) {
            const uint8_t *p = NULL;
            size_t pl = 0;
            int ls = 4;
            if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, k, &p, &pl, NULL, &ls) == noErr && p && pl) {
                [annexb appendBytes:sc length:4];
                [annexb appendBytes:p length:pl];
            }
        }
    }

    // Pass 2: AVCC -> Annex-B.
    i = 0;
    while (i + (size_t)nalLenSize <= len) {
        uint32_t nalLen = 0;
        for (int b = 0; b < nalLenSize; b++) nalLen = (nalLen << 8) | (uint8_t)data[i + b];
        i += nalLenSize;
        if (nalLen == 0 || i + nalLen > len) break;
        [annexb appendBytes:sc length:4];
        [annexb appendBytes:data + i length:nalLen];
        i += nalLen;
    }
    if (flat) CFRelease(flat);
    if (annexb.length == 0) return;

    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
    int64_t t90 = CMTIME_IS_VALID(pts) ? (int64_t)(CMTimeGetSeconds(pts) * 90000.0) : 0;
    int64_t out90;
    if (synthetic) {
        // The fallback renderer numbers frames from zero itself, but the muxer's
        // clock is already running, so lay them on top of the current PTS at the
        // renderer's own 15fps cadence.
        out90 = self.muxer->lastPts + (90000 / 15);
    } else {
        if (!self.haveOffset) {
            // Rebase so the first frame lands near zero; some sinks dislike large PTS.
            self.ptsOffset = -t90;
            self.haveOffset = YES;
        }
        out90 = t90 + self.ptsOffset;
    }
    if (out90 < 0) out90 = 0;
    // A sink will drop the stream if PTS ever goes backwards.
    if (out90 <= self.muxer->lastPts) out90 = self.muxer->lastPts + 3000;
    self.muxer->lastPts = out90;

    [self startIfNeeded];

    NSMutableData *ts = [NSMutableData dataWithCapacity:annexb.length + 4096];
    ts_feed(self.muxer, ts, annexb.bytes, annexb.length, out90, keyframe);
    [self.server pushTS:ts];
}

@end

#pragma mark - Hook

static IMP gOrigEnqueue = NULL;

static void cm_enqueue(id self, SEL _cmd, CMSampleBufferRef sb) {
    @try {
        [[CMBridge shared] feedSampleBuffer:sb];
    } @catch (NSException *e) {
        NSLog(@"[CarCast] feed error %@", e);
    }
    if (gOrigEnqueue) {
        ((void (*)(id, SEL, CMSampleBufferRef))gOrigEnqueue)(self, _cmd, sb);
    }
}

__attribute__((constructor))
static void cm_init(void) {
    Class cls = NSClassFromString(@"AVSampleBufferDisplayLayer");
    if (!cls) return;
    SEL sel = sel_registerName("enqueueSampleBuffer:");
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    gOrigEnqueue = method_getImplementation(m);
    method_setImplementation(m, (IMP)cm_enqueue);
    NSLog(@"[CarCast] hooked AVSampleBufferDisplayLayer enqueueSampleBuffer:");
}

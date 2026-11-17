#import <Cocoa/Cocoa.h>
#import <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <mach/processor_info.h>
#include <mach/mach_host.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <sys/un.h>
#include <unistd.h>

#include <algorithm>
#include <sstream>
#include <string>
#include <vector>

static const char* kSockPathReal = "/var/run/hardwarehub.sock";

struct CurvePt {
    int temp;
    int pct;
};

struct SystemTelemetry {
    bool daemonConnected = false;
    std::string mode = "auto";
    int cpuTemp = 0;
    int gpuTemp = 0;
    int f1Rpm = 0;
    int f2Rpm = 0;
    int f1Pct = 0;
    int f2Pct = 0;
    int man1 = 30;
    int man2 = 30;
    std::vector<CurvePt> curve = {{48, 0}, {55, 22}, {65, 40}, {75, 65}, {85, 100}};

    double cpuUsagePct = 0.0;
    int igpuUsagePct = 0;
    int dgpuUsagePct = 0;
    int dgpuTemp = 0;
    double memUsedGB = 0.0;
    double memTotalGB = 0.0;
    int memUsagePct = 0;
    double diskUsedGB = 0.0;
    double diskTotalGB = 0.0;
    int diskUsagePct = 0;
};

static std::string sendDaemonCmd(const std::string& cmd) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return "";
    sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    std::strncpy(addr.sun_path, kSockPathReal, sizeof(addr.sun_path) - 1);
    if (connect(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) < 0) {
        close(fd);
        return "";
    }
    std::string msg = cmd + "\n";
    write(fd, msg.data(), msg.size());
    char buf[1024];
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (n <= 0) return "";
    buf[n] = '\0';
    return std::string(buf);
}

static bool readFallbackIOReg(SystemTelemetry& st) {
    CFMutableDictionaryRef matching = IOServiceMatching("ClevoFanProbe");
    if (!matching) return false;
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, matching);
    if (svc == IO_OBJECT_NULL) return false;

    auto readInt = [&](CFStringRef key) -> int {
        CFTypeRef ref = IORegistryEntryCreateCFProperty(svc, key, kCFAllocatorDefault, 0);
        if (!ref) return 0;
        int val = 0;
        if (CFGetTypeID(ref) == CFNumberGetTypeID()) {
            CFNumberGetValue(static_cast<CFNumberRef>(ref), kCFNumberSInt32Type, &val);
        }
        CFRelease(ref);
        return val;
    };

    st.cpuTemp = readInt(CFSTR("CPU_Temp1"));
    st.gpuTemp = readInt(CFSTR("DEVT_Fan2Temp"));
    st.f1Rpm = readInt(CFSTR("DEVT_Fan1RPM"));
    st.f2Rpm = readInt(CFSTR("DEVT_Fan2RPM"));
    int d1 = readInt(CFSTR("DEVT_Fan1Duty"));
    int d2 = readInt(CFSTR("DEVT_Fan2Duty"));
    st.f1Pct = (d1 * 100 + 127) / 255;
    st.f2Pct = (d2 * 100 + 127) / 255;
    IOObjectRelease(svc);
    return true;
}

static double sampleCpuUsage() {
    static uint64_t prevTotal = 0;
    static uint64_t prevIdle = 0;

    natural_t numCPUs = 0;
    processor_info_array_t cpuInfo = nullptr;
    mach_msg_type_number_t numCpuInfo = 0;
    kern_return_t kr = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &numCPUs, &cpuInfo, &numCpuInfo);
    if (kr != KERN_SUCCESS || !cpuInfo) return 0.0;

    uint64_t total = 0, idle = 0;
    for (natural_t i = 0; i < numCPUs; ++i) {
        uint64_t u = static_cast<uint32_t>(cpuInfo[CPU_STATE_MAX * i + CPU_STATE_USER]);
        uint64_t s = static_cast<uint32_t>(cpuInfo[CPU_STATE_MAX * i + CPU_STATE_SYSTEM]);
        uint64_t n = static_cast<uint32_t>(cpuInfo[CPU_STATE_MAX * i + CPU_STATE_NICE]);
        uint64_t id = static_cast<uint32_t>(cpuInfo[CPU_STATE_MAX * i + CPU_STATE_IDLE]);
        total += u + s + n + id;
        idle += id;
    }
    vm_deallocate(mach_task_self(), reinterpret_cast<vm_address_t>(cpuInfo), numCpuInfo * sizeof(integer_t));

    double pct = 0.0;
    if (prevTotal > 0 && total > prevTotal) {
        uint64_t dt = total - prevTotal;
        uint64_t didle = idle - prevIdle;
        pct = 100.0 * static_cast<double>(dt - didle) / static_cast<double>(dt);
    }
    prevTotal = total;
    prevIdle = idle;
    return std::clamp(pct, 0.0, 100.0);
}

static void sampleGpus(SystemTelemetry& st) {
    CFMutableDictionaryRef matching = IOServiceMatching("IOAccelerator");
    if (!matching) return;
    io_iterator_t iter = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) != KERN_SUCCESS) {
        return;
    }
    auto readDictInt = [](CFDictionaryRef dict, CFStringRef key) -> int {
        const void* val = CFDictionaryGetValue(dict, key);
        if (val && CFGetTypeID(val) == CFNumberGetTypeID()) {
            int u = 0;
            CFNumberGetValue(static_cast<CFNumberRef>(val), kCFNumberIntType, &u);
            return u;
        }
        return 0;
    };

    io_service_t obj = IO_OBJECT_NULL;
    while ((obj = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
        io_name_t clsName{};
        IOObjectGetClass(obj, clsName);
        CFTypeRef statsRef = IORegistryEntryCreateCFProperty(obj, CFSTR("PerformanceStatistics"), kCFAllocatorDefault, 0);
        if (statsRef && CFGetTypeID(statsRef) == CFDictionaryGetTypeID()) {
            CFDictionaryRef dict = static_cast<CFDictionaryRef>(statsRef);
            if (std::strstr(clsName, "NV") != nullptr) {
                int dev = readDictInt(dict, CFSTR("Device Utilization %"));
                int core = readDictInt(dict, CFSTR("GPU Core Utilization %"));
                int vid = readDictInt(dict, CFSTR("GPU Video Engine Utilization %"));
                st.dgpuUsagePct = std::clamp(std::max({dev, core, vid}), 0, 100);
                int t = readDictInt(dict, CFSTR("Temperature(C)"));
                if (t > 0) st.dgpuTemp = t;
            } else {
                int dev = readDictInt(dict, CFSTR("Device Utilization %"));
                if (dev == 0) dev = readDictInt(dict, CFSTR("GPU Activity(%)"));
                st.igpuUsagePct = std::clamp(dev, 0, 100);
            }
        }
        if (statsRef) CFRelease(statsRef);
        IOObjectRelease(obj);
    }
    IOObjectRelease(iter);
}

static void sampleMemory(SystemTelemetry& st) {
    uint64_t totalBytes = 0;
    size_t len = sizeof(totalBytes);
    sysctlbyname("hw.memsize", &totalBytes, &len, nullptr, 0);
    st.memTotalGB = static_cast<double>(totalBytes) / (1024.0 * 1024.0 * 1024.0);

    vm_size_t pageSize = 4096;
    host_page_size(mach_host_self(), &pageSize);
    vm_statistics64_data_t vm{};
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    if (host_statistics64(mach_host_self(), HOST_VM_INFO64, reinterpret_cast<host_info64_t>(&vm), &count) == KERN_SUCCESS && totalBytes > 0) {
        uint64_t usedPages = vm.active_count + vm.wire_count + vm.compressor_page_count;
        uint64_t usedBytes = usedPages * static_cast<uint64_t>(pageSize);
        st.memUsedGB = static_cast<double>(usedBytes) / (1024.0 * 1024.0 * 1024.0);
        st.memUsagePct = static_cast<int>(std::clamp(100.0 * st.memUsedGB / st.memTotalGB, 0.0, 100.0));
    }
}

static void sampleDisk(SystemTelemetry& st) {
    NSDictionary* attrs = [[NSFileManager defaultManager] attributesOfFileSystemForPath:@"/" error:nil];
    if (!attrs) return;
    double total = [attrs[NSFileSystemSize] doubleValue];
    double avail = [attrs[NSFileSystemFreeSize] doubleValue];
    if (total > 0) {
        double used = total - avail;
        st.diskTotalGB = total / 1e9;
        st.diskUsedGB = used / 1e9;
        st.diskUsagePct = static_cast<int>(std::clamp(100.0 * used / total, 0.0, 100.0));
    }
}

static SystemTelemetry queryAllTelemetry() {
    SystemTelemetry st;
    std::string resp = sendDaemonCmd("STATUS");
    if (resp.rfind("OK ", 0) == 0) {
        st.daemonConnected = true;
        std::istringstream iss(resp.substr(3));
        std::string tok;
        while (iss >> tok) {
            auto eq = tok.find('=');
            if (eq == std::string::npos) continue;
            std::string k = tok.substr(0, eq);
            std::string v = tok.substr(eq + 1);
            if (k == "mode") st.mode = v;
            else if (k == "cpu_t") st.cpuTemp = std::atoi(v.c_str());
            else if (k == "gpu_t") st.gpuTemp = std::atoi(v.c_str());
            else if (k == "f1_rpm") st.f1Rpm = std::atoi(v.c_str());
            else if (k == "f2_rpm") st.f2Rpm = std::atoi(v.c_str());
            else if (k == "f1_pct") st.f1Pct = std::atoi(v.c_str());
            else if (k == "f2_pct") st.f2Pct = std::atoi(v.c_str());
            else if (k == "man1") st.man1 = std::atoi(v.c_str());
            else if (k == "man2") st.man2 = std::atoi(v.c_str());
            else if (k == "curve") {
                std::vector<CurvePt> pts;
                std::stringstream ss(v);
                std::string item;
                while (std::getline(ss, item, ',')) {
                    auto col = item.find(':');
                    if (col != std::string::npos) {
                        pts.push_back({std::atoi(item.substr(0, col).c_str()),
                                       std::atoi(item.substr(col + 1).c_str())});
                    }
                }
                if (pts.size() >= 2) st.curve = pts;
            }
        }
    } else {
        st.daemonConnected = false;
        readFallbackIOReg(st);
    }

    st.cpuUsagePct = sampleCpuUsage();
    sampleGpus(st);
    sampleMemory(st);
    sampleDisk(st);
    return st;
}

static NSColor* tempColor(int temp) {
    if (temp >= 78) return [NSColor systemRedColor];
    if (temp >= 62) return [NSColor systemOrangeColor];
    return [NSColor labelColor];
}

// Clean flat card view
@interface FlatCardView : NSView
@property (assign) double barFraction;
@property (strong) NSColor* barColor;
@end

@implementation FlatCardView
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect b = NSInsetRect(self.bounds, 0.5, 0.5);
    NSBezierPath* bg = [NSBezierPath bezierPathWithRoundedRect:b xRadius:10 yRadius:10];
    [[[NSColor controlBackgroundColor] colorWithAlphaComponent:0.55] setFill];
    [bg fill];
    [[[NSColor separatorColor] colorWithAlphaComponent:0.25] setStroke];
    bg.lineWidth = 0.75;
    [bg stroke];

    if (self.barColor) {
        CGFloat barW = b.size.width - 24;
        NSRect track = NSMakeRect(12, 8, barW, 3.5);
        NSBezierPath* trackPath = [NSBezierPath bezierPathWithRoundedRect:track xRadius:1.75 yRadius:1.75];
        [[[NSColor separatorColor] colorWithAlphaComponent:0.25] setFill];
        [trackPath fill];

        double frac = std::clamp(self.barFraction, 0.0, 1.0);
        if (frac > 0.0) {
            NSRect fill = NSMakeRect(12, 8, std::max(4.0, barW * frac), 3.5);
            NSBezierPath* fillPath = [NSBezierPath bezierPathWithRoundedRect:fill xRadius:1.75 yRadius:1.75];
            [self.barColor setFill];
            [fillPath fill];
        }
    }
}
@end

@interface FanCurveView : NSView
@property (assign) std::vector<CurvePt> points;
@property (assign) int currentTemp;
@property (assign) int currentPct;
@end

@implementation FanCurveView
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect b = NSInsetRect(self.bounds, 0.5, 0.5);
    NSBezierPath* bg = [NSBezierPath bezierPathWithRoundedRect:b xRadius:10 yRadius:10];
    [[[NSColor controlBackgroundColor] colorWithAlphaComponent:0.55] setFill];
    [bg fill];
    [[[NSColor separatorColor] colorWithAlphaComponent:0.25] setStroke];
    bg.lineWidth = 0.75;
    [bg stroke];

    CGFloat padL = 32, padR = 14, padT = 12, padB = 20;
    CGFloat w = b.size.width - padL - padR;
    CGFloat h = b.size.height - padT - padB;

    auto xForTemp = [&](int t) -> CGFloat {
        return padL + std::clamp((t - 30.0) / 65.0, 0.0, 1.0) * w;
    };
    auto yForPct = [&](int p) -> CGFloat {
        return padB + std::clamp(p / 100.0, 0.0, 1.0) * h;
    };

    NSDictionary* attrs = @{
        NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:9 weight:NSFontWeightRegular],
        NSForegroundColorAttributeName: [NSColor tertiaryLabelColor]
    };

    for (int p : {0, 50, 100}) {
        CGFloat y = yForPct(p);
        NSBezierPath* line = [NSBezierPath bezierPath];
        [line moveToPoint:NSMakePoint(padL, y)];
        [line lineToPoint:NSMakePoint(padL + w, y)];
        [[[NSColor separatorColor] colorWithAlphaComponent:0.25] setStroke];
        line.lineWidth = 0.5;
        [line stroke];
        [[NSString stringWithFormat:@"%d%%", p] drawAtPoint:NSMakePoint(4, y - 5) withAttributes:attrs];
    }

    for (int t : {40, 60, 80}) {
        CGFloat x = xForTemp(t);
        NSBezierPath* line = [NSBezierPath bezierPath];
        [line moveToPoint:NSMakePoint(x, padB)];
        [line lineToPoint:NSMakePoint(x, padB + h)];
        [[[NSColor separatorColor] colorWithAlphaComponent:0.25] setStroke];
        line.lineWidth = 0.5;
        [line stroke];
        [[NSString stringWithFormat:@"%d°", t] drawAtPoint:NSMakePoint(x - 8, 4) withAttributes:attrs];
    }

    if (self.points.size() >= 2) {
        NSBezierPath* curvePath = [NSBezierPath bezierPath];
        NSBezierPath* fillPath = [NSBezierPath bezierPath];

        CGFloat firstX = xForTemp(30);
        CGFloat firstY = yForPct(self.points.front().pct);
        [curvePath moveToPoint:NSMakePoint(firstX, firstY)];
        [fillPath moveToPoint:NSMakePoint(firstX, padB)];
        [fillPath lineToPoint:NSMakePoint(firstX, firstY)];

        for (const auto& pt : self.points) {
            [curvePath lineToPoint:NSMakePoint(xForTemp(pt.temp), yForPct(pt.pct))];
            [fillPath lineToPoint:NSMakePoint(xForTemp(pt.temp), yForPct(pt.pct))];
        }

        CGFloat lastX = xForTemp(95);
        CGFloat lastY = yForPct(self.points.back().pct);
        [curvePath lineToPoint:NSMakePoint(lastX, lastY)];
        [fillPath lineToPoint:NSMakePoint(lastX, lastY)];
        [fillPath lineToPoint:NSMakePoint(lastX, padB)];
        [fillPath closePath];

        NSGradient* grad = [[NSGradient alloc]
            initWithStartingColor:[[NSColor systemBlueColor] colorWithAlphaComponent:0.22]
                      endingColor:[[NSColor systemBlueColor] colorWithAlphaComponent:0.02]];
        [grad drawInBezierPath:fillPath angle:-90];

        [[NSColor systemBlueColor] setStroke];
        curvePath.lineWidth = 2.0;
        curvePath.lineJoinStyle = NSLineJoinStyleRound;
        [curvePath stroke];

        for (const auto& pt : self.points) {
            CGFloat px = xForTemp(pt.temp);
            CGFloat py = yForPct(pt.pct);
            NSBezierPath* dot = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(px - 2.5, py - 2.5, 5, 5)];
            [[NSColor whiteColor] setFill];
            [dot fill];
            [[NSColor systemBlueColor] setStroke];
            dot.lineWidth = 1.2;
            [dot stroke];
        }
    }

    if (self.currentTemp > 0) {
        CGFloat cx = xForTemp(self.currentTemp);
        CGFloat cy = yForPct(self.currentPct);
        NSBezierPath* halo = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(cx - 6, cy - 6, 12, 12)];
        [[[NSColor systemGreenColor] colorWithAlphaComponent:0.28] setFill];
        [halo fill];
        NSBezierPath* live = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(cx - 3.5, cy - 3.5, 7, 7)];
        [[NSColor systemGreenColor] setFill];
        [live fill];
    }
}
@end

@interface FanDriveController : NSObject <NSApplicationDelegate, NSWindowDelegate>
@property (strong) NSStatusItem* statusItem;
@property (strong) NSWindow* window;
@property (strong) NSPopover* popover;
@property (strong) NSViewController* mainVC;
@property (strong) NSTimer* pollTimer;

@property (strong) NSSegmentedControl* tabControl;
@property (strong) NSView* dashboardView;
@property (strong) NSView* settingsView;
@property (strong) NSTextField* daemonBadge;

// Dashboard cards
@property (strong) FlatCardView* cpuCard;
@property (strong) NSTextField* cpuMetricLabel;
@property (strong) NSTextField* cpuSubLabel;
@property (strong) NSTextField* cpuPctLabel;

@property (strong) FlatCardView* gpuCard;
@property (strong) NSTextField* gpuMetricLabel;
@property (strong) NSTextField* gpuSubLabel;
@property (strong) NSTextField* gpuPctLabel;

@property (strong) FlatCardView* memCard;
@property (strong) NSTextField* memMetricLabel;
@property (strong) NSTextField* memSubLabel;
@property (strong) NSTextField* memPctLabel;

@property (strong) FlatCardView* diskCard;
@property (strong) NSTextField* diskMetricLabel;
@property (strong) NSTextField* diskSubLabel;
@property (strong) NSTextField* diskPctLabel;

// Fan controls
@property (strong) NSSegmentedControl* modeControl;
@property (strong) FanCurveView* curveView;
@property (strong) NSSegmentedControl* presetControl;
@property (strong) NSSlider* fan1Slider;
@property (strong) NSSlider* fan2Slider;
@property (strong) NSTextField* fan1ValLabel;
@property (strong) NSTextField* fan2ValLabel;
@property (strong) NSButton* linkFansCheck;

// Settings controls
@property (strong) NSSegmentedControl* windowModeControl;
@property (strong) NSSegmentedControl* intervalControl;
@property (strong) NSButton* mbIconCheck;
@property (strong) NSButton* mbCpuTempCheck;
@property (strong) NSButton* mbCpuLoadCheck;
@property (strong) NSButton* mbGpuTempCheck;
@property (strong) NSButton* mbGpuLoadCheck;
@property (strong) NSButton* mbFanRpmCheck;
@property (strong) NSButton* mbMemCheck;
@property (strong) NSButton* mbDiskCheck;
@property (strong) NSButton* launchAtLoginCheck;

@property (assign) NSTimeInterval lastSliderSend;
@end

@implementation FanDriveController

- (void)registerDefaults {
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{
        @"windowMode": @0, // 0 = 普通窗口, 1 = 菜单栏弹窗
        @"refreshInterval": @1.5,
        @"mbShowIcon": @YES,
        @"mbShowCpuTemp": @YES,
        @"mbShowCpuLoad": @NO,
        @"mbShowGpuTemp": @NO,
        @"mbShowGpuLoad": @NO,
        @"mbShowFanRpm": @YES,
        @"mbShowMem": @NO,
        @"mbShowDisk": @NO
    }];
}

- (NSString*)launchAgentPath {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/LaunchAgents/com.hardwarehub.app.plist"];
}

- (BOOL)isLaunchAtLoginEnabled {
    return [[NSFileManager defaultManager] fileExistsAtPath:[self launchAgentPath]];
}

- (void)setLaunchAtLogin:(BOOL)enabled {
    NSString* path = [self launchAgentPath];
    if (enabled) {
        NSString* dir = [path stringByDeletingLastPathComponent];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString* execPath = [[NSBundle mainBundle] executablePath];
        NSDictionary* plist = @{
            @"Label": @"com.hardwarehub.app",
            @"ProgramArguments": @[execPath],
            @"RunAtLoad": @YES,
            @"KeepAlive": @NO
        };
        [plist writeToFile:path atomically:YES];
    } else {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    }
}

- (void)applicationDidFinishLaunching:(NSNotification*)note {
    (void)note;
    [self registerDefaults];

    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    if (self.statusItem.button) {
        self.statusItem.button.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium];
        self.statusItem.button.target = self;
        self.statusItem.button.action = @selector(toggleWindow:);
    }

    [self buildMainWindow];
    [self startOrRestartTimer];
    [self refreshUI];
    [self showCurrentContainer];
}

- (void)startOrRestartTimer {
    if (self.pollTimer) {
        [self.pollTimer invalidate];
        self.pollTimer = nil;
    }
    double interval = [[NSUserDefaults standardUserDefaults] doubleForKey:@"refreshInterval"];
    if (interval < 0.5) interval = 1.5;
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:interval
                                                      target:self
                                                    selector:@selector(refreshUI)
                                                    userInfo:nil
                                                     repeats:YES];
}

- (NSTextField*)makeLabel:(NSString*)text frame:(NSRect)frame size:(CGFloat)sz weight:(NSFontWeight)w color:(NSColor*)col {
    NSTextField* lbl = [NSTextField labelWithString:text];
    lbl.frame = frame;
    lbl.font = [NSFont monospacedDigitSystemFontOfSize:sz weight:w];
    if (col) lbl.textColor = col;
    return lbl;
}

- (void)buildMetricCard:(FlatCardView*)card
                  title:(NSString*)title
             symbolName:(NSString*)symbol
            metricLabel:(NSTextField* __strong *)outMetric
               subLabel:(NSTextField* __strong *)outSub
               pctLabel:(NSTextField* __strong *)outPct {
    NSImage* sym = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:title];
    if (sym) {
        [sym setTemplate:YES];
        NSImageView* iv = [[NSImageView alloc] initWithFrame:NSMakeRect(12, 48, 14, 14)];
        iv.image = sym;
        iv.contentTintColor = [NSColor secondaryLabelColor];
        [card addSubview:iv];
    }
    [card addSubview:[self makeLabel:title frame:NSMakeRect(sym ? 30 : 12, 46, 70, 16) size:12 weight:NSFontWeightSemibold color:[NSColor secondaryLabelColor]]];

    *outMetric = [self makeLabel:@"--" frame:NSMakeRect(96, 42, 130, 22) size:17 weight:NSFontWeightBold color:nil];
    (*outMetric).alignment = NSTextAlignmentRight;
    [card addSubview:*outMetric];

    *outSub = [self makeLabel:@"--" frame:NSMakeRect(12, 18, 168, 16) size:11 weight:NSFontWeightMedium color:[NSColor secondaryLabelColor]];
    [card addSubview:*outSub];

    *outPct = [self makeLabel:@"--%" frame:NSMakeRect(182, 18, 44, 16) size:11 weight:NSFontWeightSemibold color:[NSColor labelColor]];
    (*outPct).alignment = NSTextAlignmentRight;
    [card addSubview:*outPct];
}

- (void)buildMainWindow {
    NSRect frame = NSMakeRect(0, 0, 520, 560);
    NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable;
    self.window = [[NSWindow alloc] initWithContentRect:frame styleMask:style backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"Hardware Hub";
    self.window.delegate = self;
    [self.window center];

    self.mainVC = [[NSViewController alloc] init];
    NSView* root = [[NSView alloc] initWithFrame:frame];
    self.mainVC.view = root;

    self.popover = [[NSPopover alloc] init];
    self.popover.behavior = NSPopoverBehaviorTransient;
    self.popover.contentSize = frame.size;

    // Header bar (y: 506..546)
    NSImageView* appIconView = [[NSImageView alloc] initWithFrame:NSMakeRect(18, 510, 32, 32)];
    appIconView.image = [NSApp applicationIconImage];
    appIconView.imageScaling = NSImageScaleProportionallyUpOrDown;
    [root addSubview:appIconView];

    [root addSubview:[self makeLabel:@"Hardware Hub" frame:NSMakeRect(58, 524, 140, 20) size:15 weight:NSFontWeightBold color:nil]];
    [root addSubview:[self makeLabel:@"系统监控与蓝天温控" frame:NSMakeRect(58, 508, 160, 14) size:11 weight:NSFontWeightRegular color:[NSColor secondaryLabelColor]]];

    self.tabControl = [NSSegmentedControl segmentedControlWithLabels:@[@"监控与温控", @"显示与设置"]
                                                        trackingMode:NSSegmentSwitchTrackingSelectOne
                                                              target:self
                                                              action:@selector(tabChanged:)];
    self.tabControl.frame = NSMakeRect(216, 512, 176, 26);
    self.tabControl.selectedSegment = 0;
    [root addSubview:self.tabControl];

    self.daemonBadge = [self makeLabel:@"● 检测中" frame:NSMakeRect(400, 516, 102, 18) size:11 weight:NSFontWeightMedium color:[NSColor secondaryLabelColor]];
    self.daemonBadge.alignment = NSTextAlignmentRight;
    [root addSubview:self.daemonBadge];

    // Divider
    NSBox* sep = [[NSBox alloc] initWithFrame:NSMakeRect(18, 498, 484, 1)];
    sep.boxType = NSBoxSeparator;
    [root addSubview:sep];

    // Tab 1: Dashboard (y: 0..496)
    self.dashboardView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 520, 496)];
    [root addSubview:self.dashboardView];

    // 2x2 Cards (width=236, height=74, gap=12)
    self.cpuCard = [[FlatCardView alloc] initWithFrame:NSMakeRect(18, 408, 236, 74)];
    self.cpuCard.barColor = [NSColor systemBlueColor];
    [self buildMetricCard:self.cpuCard title:@"CPU" symbolName:@"cpu" metricLabel:&_cpuMetricLabel subLabel:&_cpuSubLabel pctLabel:&_cpuPctLabel];
    [self.dashboardView addSubview:self.cpuCard];

    self.gpuCard = [[FlatCardView alloc] initWithFrame:NSMakeRect(266, 408, 236, 74)];
    self.gpuCard.barColor = [NSColor systemTealColor];
    [self buildMetricCard:self.gpuCard title:@"GPU" symbolName:@"display" metricLabel:&_gpuMetricLabel subLabel:&_gpuSubLabel pctLabel:&_gpuPctLabel];
    [self.dashboardView addSubview:self.gpuCard];

    self.memCard = [[FlatCardView alloc] initWithFrame:NSMakeRect(18, 322, 236, 74)];
    self.memCard.barColor = [NSColor systemIndigoColor];
    [self buildMetricCard:self.memCard title:@"内存" symbolName:@"memorychip" metricLabel:&_memMetricLabel subLabel:&_memSubLabel pctLabel:&_memPctLabel];
    [self.dashboardView addSubview:self.memCard];

    self.diskCard = [[FlatCardView alloc] initWithFrame:NSMakeRect(266, 322, 236, 74)];
    self.diskCard.barColor = [NSColor systemGrayColor];
    [self buildMetricCard:self.diskCard title:@"磁盘" symbolName:@"internaldrive" metricLabel:&_diskMetricLabel subLabel:&_diskSubLabel pctLabel:&_diskPctLabel];
    [self.dashboardView addSubview:self.diskCard];

    // Mode Control
    self.modeControl = [NSSegmentedControl segmentedControlWithLabels:@[@"EC 自动", @"智能曲线", @"手动无级"]
                                                         trackingMode:NSSegmentSwitchTrackingSelectOne
                                                               target:self
                                                               action:@selector(modeChanged:)];
    self.modeControl.frame = NSMakeRect(18, 280, 484, 28);
    [self.dashboardView addSubview:self.modeControl];

    // Fan Curve Graph
    self.curveView = [[FanCurveView alloc] initWithFrame:NSMakeRect(18, 162, 484, 108)];
    [self.dashboardView addSubview:self.curveView];

    // Presets
    [self.dashboardView addSubview:[self makeLabel:@"曲线预设" frame:NSMakeRect(18, 130, 72, 18) size:12 weight:NSFontWeightMedium color:[NSColor secondaryLabelColor]]];
    self.presetControl = [NSSegmentedControl segmentedControlWithLabels:@[@"静音优先", @"均衡模式", @"强冷模式"]
                                                           trackingMode:NSSegmentSwitchTrackingMomentary
                                                                 target:self
                                                                 action:@selector(presetClicked:)];
    self.presetControl.frame = NSMakeRect(96, 127, 406, 24);
    [self.dashboardView addSubview:self.presetControl];

    // Stepless Sliders Card
    FlatCardView* sliderCard = [[FlatCardView alloc] initWithFrame:NSMakeRect(18, 18, 484, 96)];
    [self.dashboardView addSubview:sliderCard];

    [sliderCard addSubview:[self makeLabel:@"Fan 1 (CPU)" frame:NSMakeRect(14, 66, 90, 18) size:12 weight:NSFontWeightMedium color:nil]];
    self.fan1Slider = [[NSSlider alloc] initWithFrame:NSMakeRect(108, 64, 312, 22)];
    self.fan1Slider.minValue = 0;
    self.fan1Slider.maxValue = 100;
    self.fan1Slider.continuous = YES;
    self.fan1Slider.target = self;
    self.fan1Slider.action = @selector(sliderChanged:);
    [sliderCard addSubview:self.fan1Slider];
    self.fan1ValLabel = [self makeLabel:@"0%" frame:NSMakeRect(426, 66, 44, 18) size:12 weight:NSFontWeightSemibold color:nil];
    self.fan1ValLabel.alignment = NSTextAlignmentRight;
    [sliderCard addSubview:self.fan1ValLabel];

    [sliderCard addSubview:[self makeLabel:@"Fan 2 (GPU)" frame:NSMakeRect(14, 36, 90, 18) size:12 weight:NSFontWeightMedium color:nil]];
    self.fan2Slider = [[NSSlider alloc] initWithFrame:NSMakeRect(108, 34, 312, 22)];
    self.fan2Slider.minValue = 0;
    self.fan2Slider.maxValue = 100;
    self.fan2Slider.continuous = YES;
    self.fan2Slider.target = self;
    self.fan2Slider.action = @selector(sliderChanged:);
    [sliderCard addSubview:self.fan2Slider];
    self.fan2ValLabel = [self makeLabel:@"0%" frame:NSMakeRect(426, 36, 44, 18) size:12 weight:NSFontWeightSemibold color:nil];
    self.fan2ValLabel.alignment = NSTextAlignmentRight;
    [sliderCard addSubview:self.fan2ValLabel];

    self.linkFansCheck = [NSButton checkboxWithTitle:@"双风扇同步无级调节" target:nil action:nil];
    self.linkFansCheck.frame = NSMakeRect(14, 8, 180, 20);
    self.linkFansCheck.font = [NSFont systemFontOfSize:12];
    self.linkFansCheck.state = NSControlStateValueOn;
    [sliderCard addSubview:self.linkFansCheck];

    // Tab 2: Settings (hidden initially)
    self.settingsView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 520, 496)];
    self.settingsView.hidden = YES;
    [root addSubview:self.settingsView];

    // Refresh Rate Card
    FlatCardView* rateCard = [[FlatCardView alloc] initWithFrame:NSMakeRect(18, 404, 484, 78)];
    [self.settingsView addSubview:rateCard];
    [rateCard addSubview:[self makeLabel:@"数据刷新频率" frame:NSMakeRect(14, 48, 200, 18) size:13 weight:NSFontWeightSemibold color:nil]];
    self.intervalControl = [NSSegmentedControl segmentedControlWithLabels:@[@"0.5s", @"1.0s", @"1.5s", @"2.0s", @"3.0s", @"5.0s"]
                                                             trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                   target:self
                                                                   action:@selector(intervalChanged:)];
    self.intervalControl.frame = NSMakeRect(14, 14, 456, 26);
    double curInt = [[NSUserDefaults standardUserDefaults] doubleForKey:@"refreshInterval"];
    NSArray* vals = @[@0.5, @1.0, @1.5, @2.0, @3.0, @5.0];
    NSInteger selIdx = 2;
    for (NSUInteger i = 0; i < vals.count; ++i) {
        if (std::abs([vals[i] doubleValue] - curInt) < 0.1) { selIdx = static_cast<NSInteger>(i); break; }
    }
    self.intervalControl.selectedSegment = selIdx;
    [rateCard addSubview:self.intervalControl];

    // Menu Bar Elements Card
    FlatCardView* mbCard = [[FlatCardView alloc] initWithFrame:NSMakeRect(18, 204, 484, 186)];
    [self.settingsView addSubview:mbCard];
    [mbCard addSubview:[self makeLabel:@"菜单栏显示元素" frame:NSMakeRect(14, 156, 200, 18) size:13 weight:NSFontWeightSemibold color:nil]];

    auto makeCheck = [&](NSString* title, NSString* key, NSRect r) -> NSButton* {
        NSButton* cb = [NSButton checkboxWithTitle:title target:self action:@selector(menuBarSettingChanged:)];
        cb.frame = r;
        cb.font = [NSFont systemFontOfSize:12];
        cb.state = [[NSUserDefaults standardUserDefaults] boolForKey:key] ? NSControlStateValueOn : NSControlStateValueOff;
        [mbCard addSubview:cb];
        return cb;
    };

    self.mbIconCheck    = makeCheck(@"四方块图标", @"mbShowIcon",    NSMakeRect(16, 122, 180, 22));
    self.mbCpuTempCheck = makeCheck(@"CPU 温度",   @"mbShowCpuTemp", NSMakeRect(250, 122, 180, 22));
    self.mbCpuLoadCheck = makeCheck(@"CPU 占用率", @"mbShowCpuLoad", NSMakeRect(16, 92, 180, 22));
    self.mbGpuTempCheck = makeCheck(@"GPU 温度",   @"mbShowGpuTemp", NSMakeRect(250, 92, 180, 22));
    self.mbGpuLoadCheck = makeCheck(@"GPU 占用率", @"mbShowGpuLoad", NSMakeRect(16, 62, 180, 22));
    self.mbFanRpmCheck  = makeCheck(@"风扇转速 (RPM)", @"mbShowFanRpm", NSMakeRect(250, 62, 180, 22));
    self.mbMemCheck     = makeCheck(@"内存占用",   @"mbShowMem",     NSMakeRect(16, 32, 180, 22));
    self.mbDiskCheck    = makeCheck(@"磁盘占用",   @"mbShowDisk",    NSMakeRect(250, 32, 180, 22));

    // Startup & Window Mode Card
    FlatCardView* sysCard = [[FlatCardView alloc] initWithFrame:NSMakeRect(18, 74, 484, 116)];
    [self.settingsView addSubview:sysCard];
    [sysCard addSubview:[self makeLabel:@"窗口与启动" frame:NSMakeRect(14, 86, 200, 18) size:13 weight:NSFontWeightSemibold color:nil]];

    [sysCard addSubview:[self makeLabel:@"界面形态" frame:NSMakeRect(16, 54, 72, 18) size:12 weight:NSFontWeightMedium color:[NSColor secondaryLabelColor]]];
    self.windowModeControl = [NSSegmentedControl segmentedControlWithLabels:@[@"普通窗口", @"菜单栏弹窗"]
                                                               trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                     target:self
                                                                     action:@selector(windowModeChanged:)];
    self.windowModeControl.frame = NSMakeRect(94, 50, 220, 26);
    self.windowModeControl.selectedSegment = [[NSUserDefaults standardUserDefaults] integerForKey:@"windowMode"] == 1 ? 1 : 0;
    [sysCard addSubview:self.windowModeControl];

    self.launchAtLoginCheck = [NSButton checkboxWithTitle:@"开机自动启动 Hardware Hub 菜单栏" target:self action:@selector(launchAtLoginToggled:)];
    self.launchAtLoginCheck.frame = NSMakeRect(16, 16, 260, 22);
    self.launchAtLoginCheck.font = [NSFont systemFontOfSize:12];
    self.launchAtLoginCheck.state = [self isLaunchAtLoginEnabled] ? NSControlStateValueOn : NSControlStateValueOff;
    [sysCard addSubview:self.launchAtLoginCheck];

    NSButton* quitBtn = [NSButton buttonWithTitle:@"完全退出" target:self action:@selector(quitApp:)];
    quitBtn.frame = NSMakeRect(360, 14, 108, 26);
    [sysCard addSubview:quitBtn];

    [self attachMainViewToCurrentMode];
}

- (void)attachMainViewToCurrentMode {
    NSInteger mode = [[NSUserDefaults standardUserDefaults] integerForKey:@"windowMode"];
    if (mode == 1) {
        self.window.contentViewController = nil;
        self.popover.contentViewController = self.mainVC;
    } else {
        self.popover.contentViewController = nil;
        self.window.contentViewController = self.mainVC;
    }
}

- (BOOL)windowShouldClose:(NSWindow*)sender {
    [sender orderOut:nil];
    return NO; // Hide to menu bar instead of quitting
}

- (void)showCurrentContainer {
    NSInteger mode = [[NSUserDefaults standardUserDefaults] integerForKey:@"windowMode"];
    if (mode == 1) {
        [self.window orderOut:nil];
        [self attachMainViewToCurrentMode];
        if (self.statusItem.button) {
            [self.popover showRelativeToRect:self.statusItem.button.bounds
                                      ofView:self.statusItem.button
                               preferredEdge:NSRectEdgeMinY];
            [NSApp activateIgnoringOtherApps:YES];
        }
    } else {
        if (self.popover.isShown) [self.popover performClose:nil];
        [self attachMainViewToCurrentMode];
        [self.window makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];
    }
}

- (void)toggleWindow:(id)sender {
    (void)sender;
    NSInteger mode = [[NSUserDefaults standardUserDefaults] integerForKey:@"windowMode"];
    if (mode == 1) {
        if (self.popover.isShown) {
            [self.popover performClose:nil];
        } else {
            [self refreshUI];
            [self showCurrentContainer];
        }
    } else {
        if (self.window.isVisible && [NSApp isActive]) {
            [self.window orderOut:nil];
        } else {
            [self refreshUI];
            [self showCurrentContainer];
        }
    }
}

- (void)windowModeChanged:(NSSegmentedControl*)sender {
    NSInteger mode = sender.selectedSegment;
    [[NSUserDefaults standardUserDefaults] setInteger:mode forKey:@"windowMode"];
    if (self.popover.isShown) [self.popover performClose:nil];
    [self.window orderOut:nil];
    [self showCurrentContainer];
}

- (void)tabChanged:(NSSegmentedControl*)sender {
    bool isDash = (sender.selectedSegment == 0);
    self.dashboardView.hidden = !isDash;
    self.settingsView.hidden = isDash;
}

- (void)updateMenuBarWithTelemetry:(const SystemTelemetry&)st {
    if (!self.statusItem.button) return;
    NSUserDefaults* ud = [NSUserDefaults standardUserDefaults];

    if ([ud boolForKey:@"mbShowIcon"]) {
        NSImage* icon = [NSImage imageWithSystemSymbolName:@"square.grid.2x2.fill" accessibilityDescription:@"Hardware Hub"];
        if (!icon) icon = [NSImage imageWithSystemSymbolName:@"square.grid.2x2" accessibilityDescription:@"Hardware Hub"];
        if (icon) {
            [icon setTemplate:YES];
            self.statusItem.button.image = icon;
            self.statusItem.button.imagePosition = NSImageLeft;
        }
    } else {
        self.statusItem.button.image = nil;
    }

    NSMutableArray* parts = [NSMutableArray array];
    if ([ud boolForKey:@"mbShowCpuTemp"]) [parts addObject:[NSString stringWithFormat:@"%d°C", st.cpuTemp]];
    if ([ud boolForKey:@"mbShowCpuLoad"]) [parts addObject:[NSString stringWithFormat:@"CPU %.0f%%", st.cpuUsagePct]];
    int gpuT = (st.dgpuTemp > 0) ? st.dgpuTemp : st.gpuTemp;
    if ([ud boolForKey:@"mbShowGpuTemp"]) [parts addObject:[NSString stringWithFormat:@"GPU %d°C", gpuT]];
    if ([ud boolForKey:@"mbShowGpuLoad"]) [parts addObject:[NSString stringWithFormat:@"U%d%%/N%d%%", st.igpuUsagePct, st.dgpuUsagePct]];
    if ([ud boolForKey:@"mbShowFanRpm"])  [parts addObject:[NSString stringWithFormat:@"%d RPM", st.f1Rpm]];
    if ([ud boolForKey:@"mbShowMem"])     [parts addObject:[NSString stringWithFormat:@"Mem %d%%", st.memUsagePct]];
    if ([ud boolForKey:@"mbShowDisk"])    [parts addObject:[NSString stringWithFormat:@"Disk %d%%", st.diskUsagePct]];

    if (parts.count > 0) {
        NSString* prefix = [ud boolForKey:@"mbShowIcon"] ? @" " : @"";
        self.statusItem.button.title = [prefix stringByAppendingString:[parts componentsJoinedByString:@" · "]];
    } else {
        self.statusItem.button.title = [ud boolForKey:@"mbShowIcon"] ? @"" : @" Hardware Hub";
    }
}

- (void)refreshUI {
    SystemTelemetry st = queryAllTelemetry();
    [self updateMenuBarWithTelemetry:st];

    // CPU Card
    self.cpuMetricLabel.stringValue = [NSString stringWithFormat:@"%d°C · %.0f%%", st.cpuTemp, st.cpuUsagePct];
    self.cpuMetricLabel.textColor = tempColor(st.cpuTemp);
    self.cpuSubLabel.stringValue = [NSString stringWithFormat:@"Fan1: %d RPM", st.f1Rpm];
    self.cpuPctLabel.stringValue = [NSString stringWithFormat:@"%d%%", st.f1Pct];
    self.cpuCard.barFraction = st.cpuUsagePct / 100.0;
    [self.cpuCard setNeedsDisplay:YES];

    // GPU Card
    int shownGpuT = (st.dgpuTemp > 0) ? st.dgpuTemp : st.gpuTemp;
    self.gpuMetricLabel.stringValue = [NSString stringWithFormat:@"%d°C · U%d%%/N%d%%", shownGpuT, st.igpuUsagePct, st.dgpuUsagePct];
    self.gpuMetricLabel.font = [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightBold];
    self.gpuMetricLabel.textColor = tempColor(shownGpuT);
    self.gpuSubLabel.stringValue = [NSString stringWithFormat:@"Fan2: %d RPM", st.f2Rpm];
    self.gpuPctLabel.stringValue = [NSString stringWithFormat:@"%d%%", st.f2Pct];
    self.gpuCard.barFraction = std::max(st.igpuUsagePct, st.dgpuUsagePct) / 100.0;
    [self.gpuCard setNeedsDisplay:YES];

    // Memory Card
    self.memMetricLabel.stringValue = [NSString stringWithFormat:@"%.1f / %.0f GB", st.memUsedGB, st.memTotalGB];
    self.memSubLabel.stringValue = @"物理与压缩内存";
    self.memPctLabel.stringValue = [NSString stringWithFormat:@"%d%%", st.memUsagePct];
    self.memCard.barFraction = st.memUsagePct / 100.0;
    [self.memCard setNeedsDisplay:YES];

    // Disk Card
    self.diskMetricLabel.stringValue = [NSString stringWithFormat:@"%.0f / %.0f GB", st.diskUsedGB, st.diskTotalGB];
    self.diskSubLabel.stringValue = @"系统卷 (/)";
    self.diskPctLabel.stringValue = [NSString stringWithFormat:@"%d%%", st.diskUsagePct];
    self.diskCard.barFraction = st.diskUsagePct / 100.0;
    [self.diskCard setNeedsDisplay:YES];

    // Curve
    self.curveView.points = st.curve;
    self.curveView.currentTemp = std::max(st.cpuTemp, st.gpuTemp);
    self.curveView.currentPct = st.f1Pct;
    [self.curveView setNeedsDisplay:YES];

    if (st.daemonConnected) {
        self.daemonBadge.stringValue = @"● 服务已连接";
        self.daemonBadge.textColor = [NSColor systemGreenColor];
        if (st.mode == "auto") self.modeControl.selectedSegment = 0;
        else if (st.mode == "curve") self.modeControl.selectedSegment = 1;
        else self.modeControl.selectedSegment = 2;

        if ([[NSDate date] timeIntervalSince1970] - self.lastSliderSend > 0.5) {
            int p1 = (st.mode == "manual") ? st.man1 : st.f1Pct;
            int p2 = (st.mode == "manual") ? st.man2 : st.f2Pct;
            self.fan1Slider.integerValue = p1;
            self.fan2Slider.integerValue = p2;
            self.fan1ValLabel.stringValue = [NSString stringWithFormat:@"%d%%", p1];
            self.fan2ValLabel.stringValue = [NSString stringWithFormat:@"%d%%", p2];
        }
    } else {
        self.daemonBadge.stringValue = @"● 未安装服务";
        self.daemonBadge.textColor = [NSColor systemOrangeColor];
    }
}

- (void)modeChanged:(NSSegmentedControl*)sender {
    NSInteger idx = sender.selectedSegment;
    if (idx == 0) sendDaemonCmd("AUTO");
    else if (idx == 1) sendDaemonCmd("CURVE");
    else {
        int p1 = static_cast<int>(self.fan1Slider.integerValue);
        int p2 = static_cast<int>(self.fan2Slider.integerValue);
        sendDaemonCmd("SET " + std::to_string(p1) + " " + std::to_string(p2));
    }
    [self refreshUI];
}

- (void)sliderChanged:(NSSlider*)sender {
    int val = static_cast<int>(sender.integerValue);
    if (self.linkFansCheck.state == NSControlStateValueOn) {
        self.fan1Slider.integerValue = val;
        self.fan2Slider.integerValue = val;
    }
    int p1 = static_cast<int>(self.fan1Slider.integerValue);
    int p2 = static_cast<int>(self.fan2Slider.integerValue);
    self.fan1ValLabel.stringValue = [NSString stringWithFormat:@"%d%%", p1];
    self.fan2ValLabel.stringValue = [NSString stringWithFormat:@"%d%%", p2];

    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    NSEvent* ev = [NSApp currentEvent];
    bool isMouseUp = (ev && ev.type == NSEventTypeLeftMouseUp);
    if (isMouseUp || now - self.lastSliderSend > 0.08) {
        self.lastSliderSend = now;
        self.modeControl.selectedSegment = 2;
        sendDaemonCmd("SET " + std::to_string(p1) + " " + std::to_string(p2));
    }
}

- (void)presetClicked:(NSSegmentedControl*)sender {
    NSInteger idx = sender.selectedSegment;
    if (idx == 0) sendDaemonCmd("SETCURVE 48:0,55:22,65:40,75:65,85:100");
    else if (idx == 1) sendDaemonCmd("SETCURVE 42:20,55:35,65:55,75:80,85:100");
    else if (idx == 2) sendDaemonCmd("SETCURVE 35:35,50:55,65:80,75:100");
    [self refreshUI];
}

- (void)intervalChanged:(NSSegmentedControl*)sender {
    double vals[] = {0.5, 1.0, 1.5, 2.0, 3.0, 5.0};
    NSInteger idx = sender.selectedSegment;
    if (idx >= 0 && idx < 6) {
        [[NSUserDefaults standardUserDefaults] setDouble:vals[idx] forKey:@"refreshInterval"];
        [self startOrRestartTimer];
    }
}

- (void)menuBarSettingChanged:(NSButton*)sender {
    NSUserDefaults* ud = [NSUserDefaults standardUserDefaults];
    if (sender == self.mbIconCheck)    [ud setBool:(sender.state == NSControlStateValueOn) forKey:@"mbShowIcon"];
    if (sender == self.mbCpuTempCheck) [ud setBool:(sender.state == NSControlStateValueOn) forKey:@"mbShowCpuTemp"];
    if (sender == self.mbCpuLoadCheck) [ud setBool:(sender.state == NSControlStateValueOn) forKey:@"mbShowCpuLoad"];
    if (sender == self.mbGpuTempCheck) [ud setBool:(sender.state == NSControlStateValueOn) forKey:@"mbShowGpuTemp"];
    if (sender == self.mbGpuLoadCheck) [ud setBool:(sender.state == NSControlStateValueOn) forKey:@"mbShowGpuLoad"];
    if (sender == self.mbFanRpmCheck)  [ud setBool:(sender.state == NSControlStateValueOn) forKey:@"mbShowFanRpm"];
    if (sender == self.mbMemCheck)     [ud setBool:(sender.state == NSControlStateValueOn) forKey:@"mbShowMem"];
    if (sender == self.mbDiskCheck)    [ud setBool:(sender.state == NSControlStateValueOn) forKey:@"mbShowDisk"];
    [self refreshUI];
}

- (void)launchAtLoginToggled:(NSButton*)sender {
    [self setLaunchAtLogin:(sender.state == NSControlStateValueOn)];
}

- (void)quitApp:(id)sender {
    (void)sender;
    [NSApp terminate:nil];
}

@end

int main(int argc, const char* argv[]) {
    (void)argc;
    (void)argv;
    @autoreleasepool {
        NSApplication* app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        FanDriveController* ctrl = [[FanDriveController alloc] init];
        [app setDelegate:ctrl];
        [app run];
    }
    return 0;
}

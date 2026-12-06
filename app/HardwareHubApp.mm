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
#include <cmath>
#include <csignal>
#include <cstdint>
#include <cstring>
#include <deque>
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
    std::vector<CurvePt> curve = {{40, 12}, {58, 18}, {68, 28}, {76, 50}, {85, 90}};

    double cpuUsagePct = 0.0;
    int igpuUsagePct = 0;
    bool dgpuPresent = false;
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
    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
    timeval tv{0, 500000}; // 500ms timeout
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    std::strncpy(addr.sun_path, kSockPathReal, sizeof(addr.sun_path) - 1);
    if (connect(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) < 0) {
        close(fd);
        return "";
    }
    std::string msg = cmd + "\n";
    if (write(fd, msg.data(), msg.size()) < 0) {
        close(fd);
        return "";
    }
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

    int cpuT1 = readInt(CFSTR("CPU_Temp1"));
    int fan2T = readInt(CFSTR("DEVT_Fan2Temp"));
    st.cpuTemp = std::max(cpuT1, fan2T);
    st.gpuTemp = readInt(CFSTR("GPU_Temp1"));
    st.f1Rpm = readInt(CFSTR("DEVT_Fan1RPM"));
    st.f2Rpm = readInt(CFSTR("DEVT_Fan2RPM"));
    int d1 = readInt(CFSTR("DEVT_Fan1Duty"));
    int d2 = readInt(CFSTR("DEVT_Fan2Duty"));
    st.f1Pct = (d1 * 100 + 127) / 255;
    st.f2Pct = (d2 * 100 + 127) / 255;
    IOObjectRelease(svc);
    return true;
}

static int sampleAppleSmcCpuTemp() {
    struct SMCKeyData_vers_t { uint8_t major, minor, build, reserved, release[2]; };
    struct SMCKeyData_pLimitData_t { uint16_t version, length; uint32_t cpuPLimit, gpuPLimit, memPLimit; };
    struct SMCKeyData_keyInfo_t { uint32_t dataSize, dataType; uint8_t dataAttributes; };
    struct SMCKeyData_t {
        uint32_t key;
        SMCKeyData_vers_t vers;
        SMCKeyData_pLimitData_t pLimitData;
        SMCKeyData_keyInfo_t keyInfo;
        uint8_t result, status, data8;
        uint32_t data32;
        uint8_t bytes[32];
    };

    auto strToKey = [](const char* s) -> uint32_t {
        return (static_cast<uint32_t>(static_cast<uint8_t>(s[0])) << 24) |
               (static_cast<uint32_t>(static_cast<uint8_t>(s[1])) << 16) |
               (static_cast<uint32_t>(static_cast<uint8_t>(s[2])) << 8) |
               static_cast<uint32_t>(static_cast<uint8_t>(s[3]));
    };

    CFMutableDictionaryRef matching = IOServiceMatching("AppleSMC");
    if (!matching) return 0;
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, matching);
    if (svc == IO_OBJECT_NULL) return 0;

    io_connect_t conn = IO_OBJECT_NULL;
    kern_return_t kr = IOServiceOpen(svc, mach_task_self(), 0, &conn);
    IOObjectRelease(svc);
    if (kr != KERN_SUCCESS || conn == IO_OBJECT_NULL) return 0;

    int resultTemp = 0;
    const uint32_t sp78Type = strToKey("sp78");
    for (const char* keyName : {"TC0P", "TC0D", "TC0E", "TC0F"}) {
        SMCKeyData_t in{}, out{};
        size_t outSz = sizeof(out);
        in.key = strToKey(keyName);
        in.data8 = 9; // kSMCGetKeyInfo
        if (IOConnectCallStructMethod(conn, 2, &in, sizeof(in), &out, &outSz) != KERN_SUCCESS ||
            out.result != 0 || out.keyInfo.dataSize != 2 || out.keyInfo.dataType != sp78Type) {
            continue;
        }

        std::memset(&in, 0, sizeof(in));
        std::memset(&out, 0, sizeof(out));
        in.key = strToKey(keyName);
        in.keyInfo.dataSize = 2;
        in.data8 = 5; // kSMCReadKey
        outSz = sizeof(out);
        if (IOConnectCallStructMethod(conn, 2, &in, sizeof(in), &out, &outSz) != KERN_SUCCESS ||
            out.result != 0) {
            continue;
        }

        int16_t raw = static_cast<int16_t>((static_cast<uint16_t>(out.bytes[0]) << 8) | out.bytes[1]);
        double celsius = raw / 256.0;
        if (celsius > 0.0 && celsius < 120.0) {
            resultTemp = static_cast<int>(std::lround(celsius));
            break;
        }
    }

    IOServiceClose(conn);
    return resultTemp;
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
        if (std::strstr(clsName, "NV") != nullptr || std::strstr(clsName, "GeForce") != nullptr) {
            st.dgpuPresent = true;
            if (statsRef && CFGetTypeID(statsRef) == CFDictionaryGetTypeID()) {
                CFDictionaryRef dict = static_cast<CFDictionaryRef>(statsRef);
                int dev = readDictInt(dict, CFSTR("Device Utilization %"));
                int core = readDictInt(dict, CFSTR("GPU Core Utilization %"));
                int vid = readDictInt(dict, CFSTR("GPU Video Engine Utilization %"));
                st.dgpuUsagePct = std::clamp(std::max({dev, core, vid}), 0, 100);
                int t = readDictInt(dict, CFSTR("Temperature(C)"));
                if (t > 0) st.dgpuTemp = t;
            }
        } else if (statsRef && CFGetTypeID(statsRef) == CFDictionaryGetTypeID()) {
            CFDictionaryRef dict = static_cast<CFDictionaryRef>(statsRef);
            int dev = readDictInt(dict, CFSTR("Device Utilization %"));
            if (dev == 0) dev = readDictInt(dict, CFSTR("GPU Activity(%)"));
            st.igpuUsagePct = std::clamp(dev, 0, 100);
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
    if (int smcCpuTemp = sampleAppleSmcCpuTemp(); smcCpuTemp > 0) {
        st.cpuTemp = smcCpuTemp;
    }
    sampleMemory(st);
    sampleDisk(st);
    return st;
}

static NSColor* tempColor(int temp) {
    if (temp >= 80) return [NSColor systemRedColor];
    if (temp >= 65) return [NSColor systemOrangeColor];
    return [NSColor labelColor];
}

static int evalCurveLocal(const std::vector<CurvePt>& pts, int temp) {
    if (pts.empty()) return 0;
    if (temp <= pts.front().temp) return pts.front().pct;
    if (temp >= pts.back().temp) return pts.back().pct;
    for (size_t i = 0; i + 1 < pts.size(); ++i) {
        if (temp >= pts[i].temp && temp <= pts[i + 1].temp) {
            int dt = pts[i + 1].temp - pts[i].temp;
            if (dt <= 0) return pts[i + 1].pct;
            int dp = pts[i + 1].pct - pts[i].pct;
            return pts[i].pct + (dp * (temp - pts[i].temp) + dt / 2) / dt;
        }
    }
    return pts.back().pct;
}

static NSInteger matchingPresetIndex(const std::vector<CurvePt>& pts) {
    auto eq = [&](const std::vector<CurvePt>& target) -> bool {
        if (pts.size() != target.size()) return false;
        for (size_t i = 0; i < pts.size(); ++i) {
            if (pts[i].temp != target[i].temp || pts[i].pct != target[i].pct) return false;
        }
        return true;
    };
    if (eq({{40, 12}, {58, 18}, {68, 28}, {76, 50}, {85, 90}})) return 0;
    if (eq({{42, 20}, {55, 35}, {65, 55}, {75, 80}, {85, 100}})) return 1;
    if (eq({{35, 35}, {50, 55}, {65, 80}, {75, 100}})) return 2;
    return -1;
}

// Lightweight progress bar view for multi-metric cards
@interface BarMeterView : NSView
@property (assign) double fraction;
@property (strong) NSColor* barColor;
@end

@implementation BarMeterView
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect b = self.bounds;
    CGFloat r = b.size.height / 2.0;
    NSBezierPath* track = [NSBezierPath bezierPathWithRoundedRect:b xRadius:r yRadius:r];
    [[[NSColor separatorColor] colorWithAlphaComponent:0.22] setFill];
    [track fill];

    double frac = std::clamp(self.fraction, 0.0, 1.0);
    if (frac > 0.0) {
        NSRect fill = NSMakeRect(0, 0, std::max(b.size.height, b.size.width * frac), b.size.height);
        NSBezierPath* fillPath = [NSBezierPath bezierPathWithRoundedRect:fill xRadius:r yRadius:r];
        [(self.barColor ? self.barColor : [NSColor systemBlueColor]) setFill];
        [fillPath fill];
    }
}
@end

// Crisp macOS Stats/iStat-style surface card
@interface MonitorCardView : NSView
@property (assign) double barFraction;
@property (strong) NSColor* barColor;
@property (assign) CGFloat barInsetY;
@end

@implementation MonitorCardView
- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        _barInsetY = 9.0;
    }
    return self;
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect b = NSInsetRect(self.bounds, 0.5, 0.5);
    NSBezierPath* bg = [NSBezierPath bezierPathWithRoundedRect:b xRadius:11 yRadius:11];
    [[[NSColor controlBackgroundColor] colorWithAlphaComponent:0.68] setFill];
    [bg fill];
    [[[NSColor separatorColor] colorWithAlphaComponent:0.28] setStroke];
    bg.lineWidth = 0.75;
    [bg stroke];

    if (self.barColor) {
        CGFloat barW = b.size.width - 20;
        NSRect track = NSMakeRect(10, self.barInsetY, barW, 4);
        NSBezierPath* trackPath = [NSBezierPath bezierPathWithRoundedRect:track xRadius:2 yRadius:2];
        [[[NSColor separatorColor] colorWithAlphaComponent:0.22] setFill];
        [trackPath fill];

        double frac = std::clamp(self.barFraction, 0.0, 1.0);
        if (frac > 0.0) {
            NSRect fill = NSMakeRect(10, self.barInsetY, std::max(4.0, barW * frac), 4);
            NSBezierPath* fillPath = [NSBezierPath bezierPathWithRoundedRect:fill xRadius:2 yRadius:2];
            [self.barColor setFill];
            [fillPath fill];
        }
    }
}
@end

// Live history sparkline (Stats / iStat Menus style)
@interface SparklineView : NSView
@property (strong) NSColor* lineColor;
@property (assign) BOOL inactive;
@end

@implementation SparklineView {
    std::deque<double> _values;
}

- (void)pushValue:(double)norm {
    double clamped = std::clamp(norm, 0.0, 1.0);
    _values.push_back(clamped);
    while (_values.size() > 30) {
        _values.pop_front();
    }
    [self setNeedsDisplay:YES];
}

- (void)clearValues {
    _values.clear();
    [self setNeedsDisplay:YES];
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect b = NSInsetRect(self.bounds, 0.5, 0.5);
    NSBezierPath* box = [NSBezierPath bezierPathWithRoundedRect:b xRadius:6 yRadius:6];
    [[[NSColor tertiaryLabelColor] colorWithAlphaComponent:0.07] setFill];
    [box fill];

    CGFloat padX = 4.0, padY = 4.0;
    CGFloat w = b.size.width - padX * 2;
    CGFloat h = b.size.height - padY * 2;
    if (w <= 2 || h <= 2) return;

    if (self.inactive || _values.empty()) {
        NSBezierPath* dash = [NSBezierPath bezierPath];
        [dash moveToPoint:NSMakePoint(padX, padY + 2)];
        [dash lineToPoint:NSMakePoint(padX + w, padY + 2)];
        CGFloat pattern[2] = {3.0, 3.0};
        [dash setLineDash:pattern count:2 phase:0.0];
        [[[NSColor tertiaryLabelColor] colorWithAlphaComponent:0.4] setStroke];
        dash.lineWidth = 1.0;
        [dash stroke];
        return;
    }

    NSColor* accent = self.lineColor ? self.lineColor : [NSColor systemBlueColor];
    NSBezierPath* line = [NSBezierPath bezierPath];
    NSBezierPath* area = [NSBezierPath bezierPath];

    size_t n = _values.size();
    CGFloat stepX = (n > 1) ? (w / static_cast<CGFloat>(n - 1)) : w;
    CGFloat startX = (n == 1) ? (padX + w) : (padX + (30 - n) * (w / 29.0));
    if (n >= 2) {
        startX = padX;
        stepX = w / static_cast<CGFloat>(n - 1);
    }

    CGFloat firstX = (n == 1) ? padX : startX;
    CGFloat firstY = padY + static_cast<CGFloat>(_values.front()) * h;
    [line moveToPoint:NSMakePoint(firstX, firstY)];
    [area moveToPoint:NSMakePoint(firstX, padY)];
    [area lineToPoint:NSMakePoint(firstX, firstY)];

    CGFloat lastX = firstX, lastY = firstY;
    for (size_t i = 1; i < n; ++i) {
        CGFloat px = startX + static_cast<CGFloat>(i) * stepX;
        CGFloat py = padY + static_cast<CGFloat>(_values[i]) * h;
        [line lineToPoint:NSMakePoint(px, py)];
        [area lineToPoint:NSMakePoint(px, py)];
        lastX = px;
        lastY = py;
    }
    if (n == 1) {
        lastX = padX + w;
        [line lineToPoint:NSMakePoint(lastX, firstY)];
        [area lineToPoint:NSMakePoint(lastX, firstY)];
    }

    [area lineToPoint:NSMakePoint(lastX, padY)];
    [area closePath];

    NSGradient* grad = [[NSGradient alloc]
        initWithStartingColor:[accent colorWithAlphaComponent:0.26]
                  endingColor:[accent colorWithAlphaComponent:0.02]];
    [grad drawInBezierPath:area angle:-90];

    [accent setStroke];
    line.lineWidth = 1.5;
    line.lineJoinStyle = NSLineJoinStyleRound;
    [line stroke];

    NSBezierPath* dot = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(lastX - 2.2, lastY - 2.2, 4.4, 4.4)];
    [accent setFill];
    [dot fill];
}
@end

@interface FanCurveView : NSView
@property (assign) std::vector<CurvePt> points;
@property (assign) int currentTemp;
@property (assign) int currentPct;
@property (copy) NSString* statusSummary;
@end

@implementation FanCurveView
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect b = NSInsetRect(self.bounds, 0.5, 0.5);
    NSBezierPath* bg = [NSBezierPath bezierPathWithRoundedRect:b xRadius:11 yRadius:11];
    [[[NSColor controlBackgroundColor] colorWithAlphaComponent:0.68] setFill];
    [bg fill];
    [[[NSColor separatorColor] colorWithAlphaComponent:0.28] setStroke];
    bg.lineWidth = 0.75;
    [bg stroke];

    CGFloat padL = 34, padR = 14, padT = 26, padB = 20;
    CGFloat w = b.size.width - padL - padR;
    CGFloat h = b.size.height - padT - padB;

    NSDictionary* titleAttrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:11 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName: [NSColor secondaryLabelColor]
    };
    [@"智能温控曲线" drawAtPoint:NSMakePoint(12, b.size.height - 19) withAttributes:titleAttrs];

    if (self.statusSummary.length > 0) {
        NSDictionary* sumAttrs = @{
            NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightMedium],
            NSForegroundColorAttributeName: [NSColor secondaryLabelColor]
        };
        NSSize sz = [self.statusSummary sizeWithAttributes:sumAttrs];
        [self.statusSummary drawAtPoint:NSMakePoint(b.size.width - 12 - sz.width, b.size.height - 19) withAttributes:sumAttrs];
    }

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
        [[[NSColor separatorColor] colorWithAlphaComponent:0.22] setStroke];
        line.lineWidth = 0.5;
        [line stroke];
        [[NSString stringWithFormat:@"%d%%", p] drawAtPoint:NSMakePoint(5, y - 5) withAttributes:attrs];
    }

    for (int t : {40, 60, 80}) {
        CGFloat x = xForTemp(t);
        NSBezierPath* line = [NSBezierPath bezierPath];
        [line moveToPoint:NSMakePoint(x, padB)];
        [line lineToPoint:NSMakePoint(x, padB + h)];
        [[[NSColor separatorColor] colorWithAlphaComponent:0.22] setStroke];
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

        NSBezierPath* guide = [NSBezierPath bezierPath];
        [guide moveToPoint:NSMakePoint(cx, padB)];
        [guide lineToPoint:NSMakePoint(cx, padB + h)];
        CGFloat dash[2] = {2.5, 2.5};
        [guide setLineDash:dash count:2 phase:0.0];
        [[[NSColor systemGreenColor] colorWithAlphaComponent:0.45] setStroke];
        guide.lineWidth = 1.0;
        [guide stroke];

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

// Dashboard cards (1 Large: CPU + 核显, 2 Small: 独显 + 内存·磁盘)
@property (strong) MonitorCardView* cpuCard;
@property (strong) NSTextField* cpuTempLabel;
@property (strong) NSTextField* cpuFanLabel;
@property (strong) NSTextField* cpuFanPctLabel;
@property (strong) NSTextField* cpuLoadLabel;
@property (strong) SparklineView* cpuSparkline;
@property (strong) BarMeterView* cpuBar;
@property (strong) NSTextField* igpuLoadLabel;
@property (strong) SparklineView* igpuSparkline;
@property (strong) BarMeterView* igpuBar;

@property (strong) MonitorCardView* gpuCard;
@property (strong) NSTextField* gpuTempLabel;
@property (strong) NSTextField* gpuStateLabel;
@property (strong) SparklineView* gpuSparkline;
@property (strong) NSTextField* gpuFanLabel;
@property (strong) NSTextField* gpuFanPctLabel;

@property (strong) MonitorCardView* sysResCard;
@property (strong) NSTextField* memMetricLabel;
@property (strong) NSTextField* memPctLabel;
@property (strong) BarMeterView* memBar;
@property (strong) NSTextField* diskMetricLabel;
@property (strong) NSTextField* diskPctLabel;
@property (strong) BarMeterView* diskBar;

// Fan controls
@property (strong) NSSegmentedControl* modeControl;
@property (strong) FanCurveView* curveView;
@property (strong) NSSegmentedControl* presetControl;
@property (strong) NSSlider* fan1Slider;
@property (strong) NSSlider* fan2Slider;
@property (strong) NSTextField* fan1ValLabel;
@property (strong) NSTextField* fan2ValLabel;
@property (strong) NSButton* linkFansCheck;
@property (strong) NSTextField* rpmSummaryLabel;

// Settings controls
@property (strong) NSSegmentedControl* windowModeControl;
@property (strong) NSSegmentedControl* intervalControl;
@property (strong) NSButton* mbIconCheck;
@property (strong) NSButton* mbCpuTempCheck;
@property (strong) NSButton* mbCpuLoadCheck;
@property (strong) NSButton* mbIgpuLoadCheck;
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
        @"mbShowIgpuLoad": @NO,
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

- (void)addHeaderToCard:(NSView*)card title:(NSString*)title symbol:(NSString*)symbol y:(CGFloat)y {
    NSImage* sym = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:title];
    if (sym) {
        [sym setTemplate:YES];
        NSImageView* iv = [[NSImageView alloc] initWithFrame:NSMakeRect(12, y + 1, 13, 13)];
        iv.image = sym;
        iv.contentTintColor = [NSColor secondaryLabelColor];
        [card addSubview:iv];
    }
    [card addSubview:[self makeLabel:title
                               frame:NSMakeRect(sym ? 29 : 12, y, 100, 16)
                                size:11.5
                              weight:NSFontWeightSemibold
                               color:[NSColor secondaryLabelColor]]];
}

- (void)buildMainWindow {
    NSRect frame = NSMakeRect(0, 0, 540, 596);
    NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable;
    self.window = [[NSWindow alloc] initWithContentRect:frame styleMask:style backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"Hardware Hub";
    self.window.delegate = self;
    [self.window center];

    self.mainVC = [[NSViewController alloc] init];
    NSVisualEffectView* root = [[NSVisualEffectView alloc] initWithFrame:frame];
    root.material = NSVisualEffectMaterialPopover;
    root.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    root.state = NSVisualEffectStateFollowsWindowActiveState;
    self.mainVC.view = root;

    self.popover = [[NSPopover alloc] init];
    self.popover.behavior = NSPopoverBehaviorTransient;
    self.popover.contentSize = frame.size;

    // Header bar (y: 540..596)
    NSImageView* appIconView = [[NSImageView alloc] initWithFrame:NSMakeRect(18, 551, 30, 30)];
    appIconView.image = [NSApp applicationIconImage];
    appIconView.imageScaling = NSImageScaleProportionallyUpOrDown;
    [root addSubview:appIconView];

    [root addSubview:[self makeLabel:@"Hardware Hub" frame:NSMakeRect(56, 566, 124, 18) size:14 weight:NSFontWeightBold color:nil]];
    [root addSubview:[self makeLabel:@"macOS 监控与温控" frame:NSMakeRect(56, 549, 124, 14) size:10.5 weight:NSFontWeightRegular color:[NSColor secondaryLabelColor]]];

    self.tabControl = [NSSegmentedControl segmentedControlWithLabels:@[@"监控", @"设置"]
                                                        trackingMode:NSSegmentSwitchTrackingSelectOne
                                                              target:self
                                                              action:@selector(tabChanged:)];
    self.tabControl.frame = NSMakeRect(188, 553, 134, 26);
    self.tabControl.selectedSegment = 0;
    [root addSubview:self.tabControl];

    NSButton* actMonBtn = [NSButton buttonWithTitle:@"活动监视器" target:self action:@selector(openActivityMonitor:)];
    actMonBtn.frame = NSMakeRect(330, 553, 114, 26);
    actMonBtn.bezelStyle = NSBezelStyleRounded;
    actMonBtn.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
    NSImage* actSym = [NSImage imageWithSystemSymbolName:@"waveform.path.ecg" accessibilityDescription:@"活动监视器"];
    if (actSym) {
        [actSym setTemplate:YES];
        actMonBtn.image = actSym;
        actMonBtn.imagePosition = NSImageLeading;
    }
    [root addSubview:actMonBtn];

    self.daemonBadge = [self makeLabel:@"● 检测中" frame:NSMakeRect(450, 557, 72, 18) size:11 weight:NSFontWeightMedium color:[NSColor secondaryLabelColor]];
    self.daemonBadge.alignment = NSTextAlignmentRight;
    [root addSubview:self.daemonBadge];

    // Divider
    NSBox* sep = [[NSBox alloc] initWithFrame:NSMakeRect(18, 540, 504, 1)];
    sep.boxType = NSBoxSeparator;
    [root addSubview:sep];

    // Tab 1: Dashboard (y: 0..540)
    self.dashboardView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 540, 540)];
    [root addSubview:self.dashboardView];

    // Bento Grid (1 Large + 2 Small, total height 176px: y 350..526)
    // Large Card (Left): CPU + 核显 (shared package temp)
    self.cpuCard = [[MonitorCardView alloc] initWithFrame:NSMakeRect(18, 350, 246, 176)];
    [self addHeaderToCard:self.cpuCard title:@"CPU · 核显" symbol:@"cpu" y:150];
    NSTextField* pkgBadge = [self makeLabel:@"共享封装" frame:NSMakeRect(156, 150, 78, 16) size:10.5 weight:NSFontWeightMedium color:[NSColor secondaryLabelColor]];
    pkgBadge.alignment = NSTextAlignmentRight;
    [self.cpuCard addSubview:pkgBadge];

    self.cpuTempLabel = [self makeLabel:@"--°C" frame:NSMakeRect(12, 112, 96, 32) size:26 weight:NSFontWeightBold color:nil];
    [self.cpuCard addSubview:self.cpuTempLabel];
    self.cpuFanLabel = [self makeLabel:@"Fan 1 · -- RPM" frame:NSMakeRect(110, 128, 124, 15) size:10.5 weight:NSFontWeightMedium color:[NSColor secondaryLabelColor]];
    self.cpuFanLabel.alignment = NSTextAlignmentRight;
    [self.cpuCard addSubview:self.cpuFanLabel];
    self.cpuFanPctLabel = [self makeLabel:@"占空比 --%" frame:NSMakeRect(110, 113, 124, 15) size:10.5 weight:NSFontWeightSemibold color:[NSColor labelColor]];
    self.cpuFanPctLabel.alignment = NSTextAlignmentRight;
    [self.cpuCard addSubview:self.cpuFanPctLabel];

    NSBox* innerSep = [[NSBox alloc] initWithFrame:NSMakeRect(12, 105, 222, 1)];
    innerSep.boxType = NSBoxSeparator;
    [self.cpuCard addSubview:innerSep];

    // CPU load + sparkline + bar
    [self.cpuCard addSubview:[self makeLabel:@"CPU 负载" frame:NSMakeRect(12, 83, 66, 15) size:11 weight:NSFontWeightMedium color:[NSColor secondaryLabelColor]]];
    self.cpuLoadLabel = [self makeLabel:@"--%" frame:NSMakeRect(12, 62, 66, 20) size:16 weight:NSFontWeightBold color:nil];
    [self.cpuCard addSubview:self.cpuLoadLabel];
    self.cpuSparkline = [[SparklineView alloc] initWithFrame:NSMakeRect(84, 63, 150, 30)];
    self.cpuSparkline.lineColor = [NSColor systemBlueColor];
    [self.cpuCard addSubview:self.cpuSparkline];
    self.cpuBar = [[BarMeterView alloc] initWithFrame:NSMakeRect(12, 54, 222, 4)];
    self.cpuBar.barColor = [NSColor systemBlueColor];
    [self.cpuCard addSubview:self.cpuBar];

    // Integrated GPU load + sparkline + bar
    [self.cpuCard addSubview:[self makeLabel:@"核显负载" frame:NSMakeRect(12, 36, 66, 15) size:11 weight:NSFontWeightMedium color:[NSColor secondaryLabelColor]]];
    self.igpuLoadLabel = [self makeLabel:@"--%" frame:NSMakeRect(12, 15, 66, 20) size:16 weight:NSFontWeightBold color:nil];
    [self.cpuCard addSubview:self.igpuLoadLabel];
    self.igpuSparkline = [[SparklineView alloc] initWithFrame:NSMakeRect(84, 16, 150, 30)];
    self.igpuSparkline.lineColor = [NSColor systemCyanColor];
    [self.cpuCard addSubview:self.igpuSparkline];
    self.igpuBar = [[BarMeterView alloc] initWithFrame:NSMakeRect(12, 8, 222, 4)];
    self.igpuBar.barColor = [NSColor systemCyanColor];
    [self.cpuCard addSubview:self.igpuBar];
    [self.dashboardView addSubview:self.cpuCard];

    // Small Card 1 (Top Right): 独显
    self.gpuCard = [[MonitorCardView alloc] initWithFrame:NSMakeRect(276, 444, 246, 82)];
    self.gpuCard.barColor = [NSColor systemTealColor];
    self.gpuCard.barInsetY = 21.0;
    [self addHeaderToCard:self.gpuCard title:@"独显" symbol:@"display" y:59];
    self.gpuStateLabel = [self makeLabel:@"未启用" frame:NSMakeRect(118, 59, 116, 16) size:10.5 weight:NSFontWeightMedium color:[NSColor secondaryLabelColor]];
    self.gpuStateLabel.alignment = NSTextAlignmentRight;
    [self.gpuCard addSubview:self.gpuStateLabel];
    self.gpuTempLabel = [self makeLabel:@"未启用" frame:NSMakeRect(12, 30, 88, 23) size:15.5 weight:NSFontWeightSemibold color:[NSColor secondaryLabelColor]];
    [self.gpuCard addSubview:self.gpuTempLabel];
    self.gpuSparkline = [[SparklineView alloc] initWithFrame:NSMakeRect(104, 28, 130, 26)];
    self.gpuSparkline.lineColor = [NSColor systemTealColor];
    self.gpuSparkline.inactive = YES;
    [self.gpuCard addSubview:self.gpuSparkline];
    self.gpuFanLabel = [self makeLabel:@"Fan 2 · -- RPM" frame:NSMakeRect(12, 5, 168, 14) size:10.5 weight:NSFontWeightMedium color:[NSColor secondaryLabelColor]];
    [self.gpuCard addSubview:self.gpuFanLabel];
    self.gpuFanPctLabel = [self makeLabel:@"--%" frame:NSMakeRect(184, 5, 50, 14) size:10.5 weight:NSFontWeightSemibold color:[NSColor labelColor]];
    self.gpuFanPctLabel.alignment = NSTextAlignmentRight;
    [self.gpuCard addSubview:self.gpuFanPctLabel];
    [self.dashboardView addSubview:self.gpuCard];

    // Small Card 2 (Bottom Right): 内存 · 磁盘
    self.sysResCard = [[MonitorCardView alloc] initWithFrame:NSMakeRect(276, 350, 246, 82)];
    NSImage* memSym = [NSImage imageWithSystemSymbolName:@"memorychip" accessibilityDescription:@"内存"];
    if (memSym) {
        [memSym setTemplate:YES];
        NSImageView* miv = [[NSImageView alloc] initWithFrame:NSMakeRect(12, 59, 12, 12)];
        miv.image = memSym;
        miv.contentTintColor = [NSColor secondaryLabelColor];
        [self.sysResCard addSubview:miv];
    }
    [self.sysResCard addSubview:[self makeLabel:@"内存" frame:NSMakeRect(28, 57, 36, 15) size:11 weight:NSFontWeightSemibold color:[NSColor secondaryLabelColor]]];
    self.memMetricLabel = [self makeLabel:@"--" frame:NSMakeRect(66, 57, 124, 15) size:11 weight:NSFontWeightMedium color:nil];
    self.memMetricLabel.alignment = NSTextAlignmentRight;
    [self.sysResCard addSubview:self.memMetricLabel];
    self.memPctLabel = [self makeLabel:@"--%" frame:NSMakeRect(194, 57, 40, 15) size:11 weight:NSFontWeightBold color:nil];
    self.memPctLabel.alignment = NSTextAlignmentRight;
    [self.sysResCard addSubview:self.memPctLabel];
    self.memBar = [[BarMeterView alloc] initWithFrame:NSMakeRect(12, 48, 222, 4)];
    self.memBar.barColor = [NSColor systemIndigoColor];
    [self.sysResCard addSubview:self.memBar];

    NSImage* diskSym = [NSImage imageWithSystemSymbolName:@"internaldrive" accessibilityDescription:@"磁盘"];
    if (diskSym) {
        [diskSym setTemplate:YES];
        NSImageView* div = [[NSImageView alloc] initWithFrame:NSMakeRect(12, 23, 12, 12)];
        div.image = diskSym;
        div.contentTintColor = [NSColor secondaryLabelColor];
        [self.sysResCard addSubview:div];
    }
    [self.sysResCard addSubview:[self makeLabel:@"磁盘" frame:NSMakeRect(28, 21, 36, 15) size:11 weight:NSFontWeightSemibold color:[NSColor secondaryLabelColor]]];
    self.diskMetricLabel = [self makeLabel:@"--" frame:NSMakeRect(66, 21, 124, 15) size:11 weight:NSFontWeightMedium color:nil];
    self.diskMetricLabel.alignment = NSTextAlignmentRight;
    [self.sysResCard addSubview:self.diskMetricLabel];
    self.diskPctLabel = [self makeLabel:@"--%" frame:NSMakeRect(194, 21, 40, 15) size:11 weight:NSFontWeightBold color:nil];
    self.diskPctLabel.alignment = NSTextAlignmentRight;
    [self.sysResCard addSubview:self.diskPctLabel];
    self.diskBar = [[BarMeterView alloc] initWithFrame:NSMakeRect(12, 12, 222, 4)];
    self.diskBar.barColor = [NSColor systemGrayColor];
    [self.sysResCard addSubview:self.diskBar];
    [self.dashboardView addSubview:self.sysResCard];

    // Mode Control
    self.modeControl = [NSSegmentedControl segmentedControlWithLabels:@[@"EC 自动", @"智能曲线", @"手动无级"]
                                                         trackingMode:NSSegmentSwitchTrackingSelectOne
                                                               target:self
                                                               action:@selector(modeChanged:)];
    self.modeControl.frame = NSMakeRect(18, 310, 504, 28);
    [self.dashboardView addSubview:self.modeControl];

    // Fan Curve Graph
    self.curveView = [[FanCurveView alloc] initWithFrame:NSMakeRect(18, 164, 504, 136)];
    [self.dashboardView addSubview:self.curveView];

    // Presets
    [self.dashboardView addSubview:[self makeLabel:@"曲线预设" frame:NSMakeRect(18, 131, 64, 18) size:12 weight:NSFontWeightMedium color:[NSColor secondaryLabelColor]]];
    self.presetControl = [NSSegmentedControl segmentedControlWithLabels:@[@"静音优先", @"均衡模式", @"强冷模式"]
                                                           trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                 target:self
                                                                 action:@selector(presetClicked:)];
    self.presetControl.frame = NSMakeRect(88, 128, 434, 24);
    [self.dashboardView addSubview:self.presetControl];

    // Stepless Sliders Card
    MonitorCardView* sliderCard = [[MonitorCardView alloc] initWithFrame:NSMakeRect(18, 16, 504, 100)];
    [self.dashboardView addSubview:sliderCard];

    [sliderCard addSubview:[self makeLabel:@"Fan 1 (CPU)" frame:NSMakeRect(14, 68, 92, 18) size:12 weight:NSFontWeightMedium color:nil]];
    self.fan1Slider = [[NSSlider alloc] initWithFrame:NSMakeRect(110, 66, 330, 22)];
    self.fan1Slider.minValue = 0;
    self.fan1Slider.maxValue = 100;
    self.fan1Slider.continuous = YES;
    self.fan1Slider.target = self;
    self.fan1Slider.action = @selector(sliderChanged:);
    [sliderCard addSubview:self.fan1Slider];
    self.fan1ValLabel = [self makeLabel:@"0%" frame:NSMakeRect(446, 68, 44, 18) size:12 weight:NSFontWeightSemibold color:nil];
    self.fan1ValLabel.alignment = NSTextAlignmentRight;
    [sliderCard addSubview:self.fan1ValLabel];

    [sliderCard addSubview:[self makeLabel:@"Fan 2 (副扇)" frame:NSMakeRect(14, 38, 92, 18) size:12 weight:NSFontWeightMedium color:nil]];
    self.fan2Slider = [[NSSlider alloc] initWithFrame:NSMakeRect(110, 36, 330, 22)];
    self.fan2Slider.minValue = 0;
    self.fan2Slider.maxValue = 100;
    self.fan2Slider.continuous = YES;
    self.fan2Slider.target = self;
    self.fan2Slider.action = @selector(sliderChanged:);
    [sliderCard addSubview:self.fan2Slider];
    self.fan2ValLabel = [self makeLabel:@"0%" frame:NSMakeRect(446, 38, 44, 18) size:12 weight:NSFontWeightSemibold color:nil];
    self.fan2ValLabel.alignment = NSTextAlignmentRight;
    [sliderCard addSubview:self.fan2ValLabel];

    self.linkFansCheck = [NSButton checkboxWithTitle:@"双风扇同步无级调节" target:nil action:nil];
    self.linkFansCheck.frame = NSMakeRect(14, 10, 176, 20);
    self.linkFansCheck.font = [NSFont systemFontOfSize:12];
    self.linkFansCheck.state = NSControlStateValueOn;
    [sliderCard addSubview:self.linkFansCheck];

    self.rpmSummaryLabel = [self makeLabel:@"双扇实时 -- / -- RPM" frame:NSMakeRect(220, 11, 270, 16) size:11 weight:NSFontWeightRegular color:[NSColor secondaryLabelColor]];
    self.rpmSummaryLabel.alignment = NSTextAlignmentRight;
    [sliderCard addSubview:self.rpmSummaryLabel];

    // Tab 2: Settings (hidden initially)
    self.settingsView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 540, 540)];
    self.settingsView.hidden = YES;
    [root addSubview:self.settingsView];

    // Refresh Rate Card
    MonitorCardView* rateCard = [[MonitorCardView alloc] initWithFrame:NSMakeRect(18, 446, 504, 80)];
    [self.settingsView addSubview:rateCard];
    [rateCard addSubview:[self makeLabel:@"数据刷新频率" frame:NSMakeRect(14, 50, 200, 18) size:13 weight:NSFontWeightSemibold color:nil]];
    self.intervalControl = [NSSegmentedControl segmentedControlWithLabels:@[@"0.5s", @"1.0s", @"1.5s", @"2.0s", @"3.0s", @"5.0s"]
                                                             trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                   target:self
                                                                   action:@selector(intervalChanged:)];
    self.intervalControl.frame = NSMakeRect(14, 15, 476, 26);
    double curInt = [[NSUserDefaults standardUserDefaults] doubleForKey:@"refreshInterval"];
    NSArray* vals = @[@0.5, @1.0, @1.5, @2.0, @3.0, @5.0];
    NSInteger selIdx = 2;
    for (NSUInteger i = 0; i < vals.count; ++i) {
        if (std::abs([vals[i] doubleValue] - curInt) < 0.1) { selIdx = static_cast<NSInteger>(i); break; }
    }
    self.intervalControl.selectedSegment = selIdx;
    [rateCard addSubview:self.intervalControl];

    // Menu Bar Elements Card
    MonitorCardView* mbCard = [[MonitorCardView alloc] initWithFrame:NSMakeRect(18, 234, 504, 200)];
    [self.settingsView addSubview:mbCard];
    [mbCard addSubview:[self makeLabel:@"菜单栏显示元素" frame:NSMakeRect(14, 170, 200, 18) size:13 weight:NSFontWeightSemibold color:nil]];

    auto makeCheck = [&](NSString* title, NSString* key, NSRect r) -> NSButton* {
        NSButton* cb = [NSButton checkboxWithTitle:title target:self action:@selector(menuBarSettingChanged:)];
        cb.frame = r;
        cb.font = [NSFont systemFontOfSize:12];
        cb.state = [[NSUserDefaults standardUserDefaults] boolForKey:key] ? NSControlStateValueOn : NSControlStateValueOff;
        [mbCard addSubview:cb];
        return cb;
    };

    self.mbIconCheck     = makeCheck(@"四方块图标",     @"mbShowIcon",     NSMakeRect(16, 138, 200, 22));
    self.mbCpuTempCheck  = makeCheck(@"CPU 温度",       @"mbShowCpuTemp",  NSMakeRect(260, 138, 200, 22));
    self.mbCpuLoadCheck  = makeCheck(@"CPU 占用率",     @"mbShowCpuLoad",  NSMakeRect(16, 110, 200, 22));
    self.mbIgpuLoadCheck = makeCheck(@"核显占用率",     @"mbShowIgpuLoad", NSMakeRect(260, 110, 200, 22));
    self.mbGpuTempCheck  = makeCheck(@"独显温度",       @"mbShowGpuTemp",  NSMakeRect(16, 82, 200, 22));
    self.mbGpuLoadCheck  = makeCheck(@"独显占用率",     @"mbShowGpuLoad",  NSMakeRect(260, 82, 200, 22));
    self.mbFanRpmCheck   = makeCheck(@"风扇转速 (RPM)", @"mbShowFanRpm",   NSMakeRect(16, 54, 200, 22));
    self.mbMemCheck      = makeCheck(@"内存占用",       @"mbShowMem",      NSMakeRect(260, 54, 200, 22));
    self.mbDiskCheck     = makeCheck(@"磁盘占用",       @"mbShowDisk",     NSMakeRect(16, 26, 200, 22));

    // Startup & Window Mode Card
    MonitorCardView* sysCard = [[MonitorCardView alloc] initWithFrame:NSMakeRect(18, 102, 504, 120)];
    [self.settingsView addSubview:sysCard];
    [sysCard addSubview:[self makeLabel:@"窗口与系统" frame:NSMakeRect(14, 90, 200, 18) size:13 weight:NSFontWeightSemibold color:nil]];

    [sysCard addSubview:[self makeLabel:@"界面形态" frame:NSMakeRect(16, 56, 72, 18) size:12 weight:NSFontWeightMedium color:[NSColor secondaryLabelColor]]];
    self.windowModeControl = [NSSegmentedControl segmentedControlWithLabels:@[@"普通窗口", @"菜单栏弹窗"]
                                                               trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                     target:self
                                                                     action:@selector(windowModeChanged:)];
    self.windowModeControl.frame = NSMakeRect(96, 52, 220, 26);
    self.windowModeControl.selectedSegment = [[NSUserDefaults standardUserDefaults] integerForKey:@"windowMode"] == 1 ? 1 : 0;
    [sysCard addSubview:self.windowModeControl];

    self.launchAtLoginCheck = [NSButton checkboxWithTitle:@"开机自动启动 Hardware Hub 菜单栏" target:self action:@selector(launchAtLoginToggled:)];
    self.launchAtLoginCheck.frame = NSMakeRect(16, 16, 260, 22);
    self.launchAtLoginCheck.font = [NSFont systemFontOfSize:12];
    self.launchAtLoginCheck.state = [self isLaunchAtLoginEnabled] ? NSControlStateValueOn : NSControlStateValueOff;
    [sysCard addSubview:self.launchAtLoginCheck];

    NSButton* quitBtn = [NSButton buttonWithTitle:@"完全退出" target:self action:@selector(quitApp:)];
    quitBtn.frame = NSMakeRect(380, 14, 108, 26);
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

- (void)openActivityMonitor:(id)sender {
    (void)sender;
    NSURL* appURL = [[NSWorkspace sharedWorkspace] URLForApplicationWithBundleIdentifier:@"com.apple.ActivityMonitor"];
    if (!appURL) {
        appURL = [NSURL fileURLWithPath:@"/System/Applications/Utilities/Activity Monitor.app"];
    }
    if (appURL) {
        NSWorkspaceOpenConfiguration* cfg = [NSWorkspaceOpenConfiguration configuration];
        cfg.activates = YES;
        [[NSWorkspace sharedWorkspace] openApplicationAtURL:appURL configuration:cfg completionHandler:nil];
    }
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

    int gpuT = (st.dgpuTemp > 0) ? st.dgpuTemp : st.gpuTemp;
    bool dgpuActive = (st.dgpuPresent || gpuT > 0 || st.dgpuUsagePct > 0);

    NSMutableArray* parts = [NSMutableArray array];
    if ([ud boolForKey:@"mbShowCpuTemp"]) [parts addObject:[NSString stringWithFormat:@"%d°C", st.cpuTemp]];
    if ([ud boolForKey:@"mbShowCpuLoad"]) [parts addObject:[NSString stringWithFormat:@"CPU %.0f%%", st.cpuUsagePct]];
    if ([ud boolForKey:@"mbShowIgpuLoad"]) [parts addObject:[NSString stringWithFormat:@"核显 %d%%", st.igpuUsagePct]];
    if ([ud boolForKey:@"mbShowGpuTemp"]) {
        if (!dgpuActive) [parts addObject:@"独显未启用"];
        else if (gpuT > 0) [parts addObject:[NSString stringWithFormat:@"独显 %d°C", gpuT]];
        else [parts addObject:@"独显待机"];
    }
    if ([ud boolForKey:@"mbShowGpuLoad"]) {
        if (!dgpuActive) [parts addObject:@"独显 未启用"];
        else [parts addObject:[NSString stringWithFormat:@"独显 %d%%", st.dgpuUsagePct]];
    }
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

    // Large Card: CPU + 核显 (shared package temp)
    self.cpuTempLabel.stringValue = (st.cpuTemp > 0) ? [NSString stringWithFormat:@"%d°C", st.cpuTemp] : @"--°C";
    self.cpuTempLabel.textColor = tempColor(st.cpuTemp);
    self.cpuFanLabel.stringValue = [NSString stringWithFormat:@"Fan 1 · %d RPM", st.f1Rpm];
    self.cpuFanPctLabel.stringValue = [NSString stringWithFormat:@"占空比 %d%%", st.f1Pct];

    self.cpuLoadLabel.stringValue = [NSString stringWithFormat:@"%.0f%%", st.cpuUsagePct];
    [self.cpuSparkline pushValue:st.cpuUsagePct / 100.0];
    self.cpuBar.fraction = st.cpuUsagePct / 100.0;
    [self.cpuBar setNeedsDisplay:YES];

    self.igpuLoadLabel.stringValue = [NSString stringWithFormat:@"%d%%", st.igpuUsagePct];
    [self.igpuSparkline pushValue:st.igpuUsagePct / 100.0];
    self.igpuBar.fraction = st.igpuUsagePct / 100.0;
    [self.igpuBar setNeedsDisplay:YES];

    // Small Card 1: 独显
    int shownGpuT = (st.dgpuTemp > 0) ? st.dgpuTemp : st.gpuTemp;
    bool dgpuEnabled = (st.dgpuPresent || shownGpuT > 0 || st.dgpuUsagePct > 0);
    if (!dgpuEnabled) {
        self.gpuStateLabel.stringValue = @"未启用";
        self.gpuStateLabel.textColor = [NSColor secondaryLabelColor];
        self.gpuTempLabel.stringValue = @"未启用";
        self.gpuTempLabel.font = [NSFont systemFontOfSize:15.5 weight:NSFontWeightSemibold];
        self.gpuTempLabel.textColor = [NSColor secondaryLabelColor];
        self.gpuSparkline.inactive = YES;
        [self.gpuSparkline clearValues];
        self.gpuCard.barFraction = 0.0;
    } else {
        self.gpuStateLabel.stringValue = (shownGpuT > 0 || st.dgpuUsagePct > 0)
            ? [NSString stringWithFormat:@"负载 %d%%", st.dgpuUsagePct]
            : @"已启用 · 待机";
        self.gpuStateLabel.textColor = [NSColor secondaryLabelColor];
        if (shownGpuT > 0) {
            self.gpuTempLabel.stringValue = [NSString stringWithFormat:@"%d°C", shownGpuT];
            self.gpuTempLabel.font = [NSFont monospacedDigitSystemFontOfSize:19 weight:NSFontWeightBold];
            self.gpuTempLabel.textColor = tempColor(shownGpuT);
        } else {
            self.gpuTempLabel.stringValue = @"待机";
            self.gpuTempLabel.font = [NSFont systemFontOfSize:15.5 weight:NSFontWeightSemibold];
            self.gpuTempLabel.textColor = [NSColor labelColor];
        }
        self.gpuSparkline.inactive = NO;
        [self.gpuSparkline pushValue:st.dgpuUsagePct / 100.0];
        self.gpuCard.barFraction = st.dgpuUsagePct / 100.0;
    }
    self.gpuFanLabel.stringValue = [NSString stringWithFormat:@"Fan 2 · %d RPM", st.f2Rpm];
    self.gpuFanPctLabel.stringValue = [NSString stringWithFormat:@"%d%%", st.f2Pct];
    [self.gpuCard setNeedsDisplay:YES];

    // Small Card 2: 内存 · 磁盘
    self.memMetricLabel.stringValue = [NSString stringWithFormat:@"%.1f / %.0f GB", st.memUsedGB, st.memTotalGB];
    self.memPctLabel.stringValue = [NSString stringWithFormat:@"%d%%", st.memUsagePct];
    self.memBar.fraction = st.memUsagePct / 100.0;
    [self.memBar setNeedsDisplay:YES];

    self.diskMetricLabel.stringValue = [NSString stringWithFormat:@"%.0f / %.0f GB", st.diskUsedGB, st.diskTotalGB];
    self.diskPctLabel.stringValue = [NSString stringWithFormat:@"%d%%", st.diskUsagePct];
    self.diskBar.fraction = st.diskUsagePct / 100.0;
    [self.diskBar setNeedsDisplay:YES];

    // Curve
    int curveTemp = std::max({st.cpuTemp, st.gpuTemp, st.dgpuTemp});
    self.curveView.points = st.curve;
    self.curveView.currentTemp = curveTemp;
    self.curveView.currentPct = st.f1Pct;
    if (st.mode == "auto") {
        self.curveView.statusSummary = @"EC 固件接管";
    } else if (st.mode == "manual") {
        self.curveView.statusSummary = [NSString stringWithFormat:@"手动固定 %d%% / %d%%", st.man1, st.man2];
    } else {
        int expectedPct = evalCurveLocal(st.curve, curveTemp);
        self.curveView.statusSummary = [NSString stringWithFormat:@"当前 %d°C → 曲线目标 %d%%", curveTemp, expectedPct];
    }
    [self.curveView setNeedsDisplay:YES];

    NSInteger presetIdx = matchingPresetIndex(st.curve);
    self.presetControl.selectedSegment = presetIdx;

    self.rpmSummaryLabel.stringValue = [NSString stringWithFormat:@"实时转速 %d / %d RPM", st.f1Rpm, st.f2Rpm];

    if (st.daemonConnected) {
        self.daemonBadge.stringValue = @"● 已连接";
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
        self.daemonBadge.stringValue = @"● 未连接";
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
    if (idx == 0) sendDaemonCmd("SETCURVE 40:12,58:18,68:28,76:50,85:90");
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
    if (sender == self.mbCpuLoadCheck)  [ud setBool:(sender.state == NSControlStateValueOn) forKey:@"mbShowCpuLoad"];
    if (sender == self.mbIgpuLoadCheck) [ud setBool:(sender.state == NSControlStateValueOn) forKey:@"mbShowIgpuLoad"];
    if (sender == self.mbGpuTempCheck)  [ud setBool:(sender.state == NSControlStateValueOn) forKey:@"mbShowGpuTemp"];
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
    std::signal(SIGPIPE, SIG_IGN);
    @autoreleasepool {
        NSApplication* app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        FanDriveController* ctrl = [[FanDriveController alloc] init];
        [app setDelegate:ctrl];
        [app run];
    }
    return 0;
}

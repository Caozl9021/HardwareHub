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

enum MBMetric : NSInteger {
    MBMetricDualAuto = -1, // 仅双环模式：自动显示 外环·内环 双数字
    MBMetricNone     = 0,  // 不显示
    MBMetricCpuLoad  = 1,  // CPU 占用 (%)
    MBMetricMem      = 2,  // 内存占用 (%)
    MBMetricGpuLoad  = 3,  // 显卡占用 (核显/独显智能 %)
    MBMetricIgpuLoad = 4,  // 核显占用 (%)
    MBMetricDgpuLoad = 5,  // 独显占用 (%)
    MBMetricDisk     = 6,  // 磁盘占用 (%)
    MBMetricCpuTemp  = 7,  // CPU 温度 (°C)
    MBMetricGpuTemp  = 8,  // 独显温度 (°C)
    MBMetricFanPct   = 9,  // 风扇占空比 (%)
    MBMetricFanRpm   = 10  // 风扇转速 (RPM)
};

struct EvaluatedMetric {
    double fraction = 0.0;   // 0.0 .. 1.0 for bars / rings / beakers
    int levelForColor = 0;   // 0 .. 100+ compared against yellow / red thresholds
    NSString* shortText = @"";   // With compact unit: "38%", "54°", "2400r"
    NSString* bareNumText = @""; // Bare number for dual readout: "38", "54"
};

static EvaluatedMetric evaluateMetric(MBMetric m, const SystemTelemetry& st) {
    EvaluatedMetric out;
    int gpuT = (st.dgpuTemp > 0) ? st.dgpuTemp : st.gpuTemp;
    int smartGpuPct = std::max(st.igpuUsagePct, st.dgpuUsagePct);

    switch (m) {
        case MBMetricCpuLoad: {
            int v = static_cast<int>(std::lround(st.cpuUsagePct));
            out.fraction = std::clamp(st.cpuUsagePct / 100.0, 0.0, 1.0);
            out.levelForColor = v;
            out.shortText = [NSString stringWithFormat:@"%d%%", v];
            out.bareNumText = [NSString stringWithFormat:@"%d", v];
            break;
        }
        case MBMetricMem: {
            int v = std::clamp(st.memUsagePct, 0, 100);
            out.fraction = v / 100.0;
            out.levelForColor = v;
            out.shortText = [NSString stringWithFormat:@"%d%%", v];
            out.bareNumText = [NSString stringWithFormat:@"%d", v];
            break;
        }
        case MBMetricGpuLoad: {
            int v = std::clamp(smartGpuPct, 0, 100);
            out.fraction = v / 100.0;
            out.levelForColor = v;
            out.shortText = [NSString stringWithFormat:@"%d%%", v];
            out.bareNumText = [NSString stringWithFormat:@"%d", v];
            break;
        }
        case MBMetricIgpuLoad: {
            int v = std::clamp(st.igpuUsagePct, 0, 100);
            out.fraction = v / 100.0;
            out.levelForColor = v;
            out.shortText = [NSString stringWithFormat:@"%d%%", v];
            out.bareNumText = [NSString stringWithFormat:@"%d", v];
            break;
        }
        case MBMetricDgpuLoad: {
            int v = std::clamp(st.dgpuUsagePct, 0, 100);
            out.fraction = v / 100.0;
            out.levelForColor = v;
            out.shortText = [NSString stringWithFormat:@"%d%%", v];
            out.bareNumText = [NSString stringWithFormat:@"%d", v];
            break;
        }
        case MBMetricDisk: {
            int v = std::clamp(st.diskUsagePct, 0, 100);
            out.fraction = v / 100.0;
            out.levelForColor = v;
            out.shortText = [NSString stringWithFormat:@"%d%%", v];
            out.bareNumText = [NSString stringWithFormat:@"%d", v];
            break;
        }
        case MBMetricCpuTemp: {
            int t = st.cpuTemp;
            out.fraction = (t > 0) ? std::clamp((t - 25.0) / 70.0, 0.05, 1.0) : 0.0;
            out.levelForColor = t;
            out.shortText = (t > 0) ? [NSString stringWithFormat:@"%d°", t] : @"--°";
            out.bareNumText = (t > 0) ? [NSString stringWithFormat:@"%d°", t] : @"--";
            break;
        }
        case MBMetricGpuTemp: {
            out.fraction = (gpuT > 0) ? std::clamp((gpuT - 25.0) / 70.0, 0.05, 1.0) : 0.0;
            out.levelForColor = gpuT;
            out.shortText = (gpuT > 0) ? [NSString stringWithFormat:@"%d°", gpuT] : @"--°";
            out.bareNumText = (gpuT > 0) ? [NSString stringWithFormat:@"%d°", gpuT] : @"--";
            break;
        }
        case MBMetricFanPct: {
            int v = std::clamp(st.f1Pct, 0, 100);
            out.fraction = v / 100.0;
            out.levelForColor = v;
            out.shortText = [NSString stringWithFormat:@"%d%%", v];
            out.bareNumText = [NSString stringWithFormat:@"%d", v];
            break;
        }
        case MBMetricFanRpm: {
            int v = std::clamp(st.f1Pct, 0, 100);
            out.fraction = v / 100.0;
            out.levelForColor = v;
            out.shortText = [NSString stringWithFormat:@"%dr", st.f1Rpm];
            out.bareNumText = [NSString stringWithFormat:@"%d", st.f1Rpm];
            break;
        }
        default:
            break;
    }
    return out;
}

static NSColor* menuBarThresholdColor(int level, bool colorEnabled, int yellowTh, int redTh, bool isDarkBar, CGFloat normalAlpha = 0.95) {
    NSColor* baseFg = isDarkBar
        ? [NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:normalAlpha]
        : [NSColor colorWithSRGBRed:0.07 green:0.09 blue:0.13 alpha:std::min<CGFloat>(1.0, normalAlpha)];
    if (!colorEnabled) return baseFg;
    if (level >= redTh) {
        return isDarkBar
            ? [NSColor colorWithSRGBRed:1.0 green:0.30 blue:0.27 alpha:1.0]
            : [NSColor colorWithSRGBRed:0.86 green:0.15 blue:0.15 alpha:1.0];
    }
    if (level >= yellowTh) {
        return isDarkBar
            ? [NSColor colorWithSRGBRed:1.0 green:0.83 blue:0.08 alpha:1.0]
            : [NSColor colorWithSRGBRed:0.87 green:0.58 blue:0.0 alpha:1.0];
    }
    return baseFg;
}

// Hand-crafted crisp 12pt hardware vector icons for the 18pt menu bar canvas (y: 3..15)
static CGFloat hardwareVectorWidth(MBMetric m) {
    switch (m) {
        case MBMetricMem: return 13.0;
        case MBMetricGpuLoad:
        case MBMetricIgpuLoad:
        case MBMetricDgpuLoad:
        case MBMetricGpuTemp: return 13.5;
        case MBMetricDisk: return 10.6;
        case MBMetricCpuTemp: return 9.4;
        case MBMetricFanPct:
        case MBMetricFanRpm: return 11.6;
        default: return 12.0; // CPU die
    }
}

static void drawHardwareVector(MBMetric m, CGFloat x, CGFloat y, NSColor* strokeCol) {
    [strokeCol setStroke];
    [strokeCol setFill];

    switch (m) {
        case MBMetricMem: {
            // Exquisite DDR RAM module stick: notched PCB + 3 DRAM chips + bottom gold fingers
            NSBezierPath* pcb = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(x + 0.6, y + 3.4, 11.8, 6.4) xRadius:1.1 yRadius:1.1];
            pcb.lineWidth = 1.1;
            [pcb stroke];

            // 3 solid DRAM IC packages on the module
            for (int i = 0; i < 3; ++i) {
                NSRect chip = NSMakeRect(x + 2.0 + i * 3.35, y + 5.0, 2.1, 3.2);
                [[NSBezierPath bezierPathWithRoundedRect:chip xRadius:0.45 yRadius:0.45] fill];
            }

            // Gold-finger edge pins with asymmetric DDR key notch
            NSBezierPath* pins = [NSBezierPath bezierPath];
            const CGFloat pxList[] = {2.2, 3.9, 5.6, 8.2, 9.9};
            for (CGFloat px : pxList) {
                [pins moveToPoint:NSMakePoint(x + px, y + 1.4)];
                [pins lineToPoint:NSMakePoint(x + px, y + 3.3)];
            }
            pins.lineWidth = 1.05;
            pins.lineCapStyle = NSLineCapStyleRound;
            [pins stroke];
            break;
        }
        case MBMetricGpuLoad:
        case MBMetricIgpuLoad:
        case MBMetricDgpuLoad:
        case MBMetricGpuTemp: {
            // Exquisite PCIe Graphics Card: L-bracket + shroud + axial fan impeller + heatsink fins + PCIe connector
            NSBezierPath* bracket = [NSBezierPath bezierPath];
            [bracket moveToPoint:NSMakePoint(x + 0.4, y + 10.7)];
            [bracket lineToPoint:NSMakePoint(x + 1.8, y + 10.7)];
            [bracket lineToPoint:NSMakePoint(x + 1.8, y + 1.5)];
            bracket.lineWidth = 1.15;
            bracket.lineCapStyle = NSLineCapStyleRound;
            bracket.lineJoinStyle = NSLineJoinStyleRound;
            [bracket stroke];

            NSBezierPath* shroud = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(x + 1.8, y + 3.1, 11.0, 6.7) xRadius:1.2 yRadius:1.2];
            shroud.lineWidth = 1.1;
            [shroud stroke];

            // PCIe x16 finger tab below shroud
            NSBezierPath* pcie = [NSBezierPath bezierPath];
            [pcie moveToPoint:NSMakePoint(x + 3.6, y + 1.8)];
            [pcie lineToPoint:NSMakePoint(x + 9.2, y + 1.8)];
            pcie.lineWidth = 1.15;
            pcie.lineCapStyle = NSLineCapStyleRound;
            [[strokeCol colorWithAlphaComponent:0.75] setStroke];
            [pcie stroke];
            [strokeCol setStroke];

            // Axial cooling fan (left-center of shroud)
            CGFloat cx = x + 5.6, cy = y + 6.45;
            NSBezierPath* fanRing = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(cx - 2.2, cy - 2.2, 4.4, 4.4)];
            fanRing.lineWidth = 0.95;
            [fanRing stroke];
            [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(cx - 0.75, cy - 0.75, 1.5, 1.5)] fill];

            // Heatsink cooling fins (right side of shroud)
            NSBezierPath* fins = [NSBezierPath bezierPath];
            for (CGFloat fy : {4.95, 6.45, 7.95}) {
                [fins moveToPoint:NSMakePoint(x + 9.1, y + fy)];
                [fins lineToPoint:NSMakePoint(x + 11.3, y + fy)];
            }
            fins.lineWidth = 0.95;
            fins.lineCapStyle = NSLineCapStyleRound;
            [fins stroke];
            break;
        }
        case MBMetricDisk: {
            // Exquisite Storage Drive: rounded enclosure + open platter arc + spindle + read-head arm + LED bay
            NSBezierPath* body = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(x + 0.8, y + 0.9, 9.0, 10.2) xRadius:1.6 yRadius:1.6];
            body.lineWidth = 1.1;
            [body stroke];

            CGFloat cx = x + 5.3, cy = y + 6.9;
            NSBezierPath* platter = [NSBezierPath bezierPath];
            [platter appendBezierPathWithArcWithCenter:NSMakePoint(cx, cy) radius:2.35 startAngle:15 endAngle:295 clockwise:NO];
            platter.lineWidth = 1.0;
            platter.lineCapStyle = NSLineCapStyleRound;
            [platter stroke];
            [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(cx - 0.7, cy - 0.7, 1.4, 1.4)] fill];

            // Actuator arm sweeping onto platter
            NSBezierPath* arm = [NSBezierPath bezierPath];
            [arm moveToPoint:NSMakePoint(x + 7.9, y + 4.2)];
            [arm lineToPoint:NSMakePoint(x + 6.2, y + 5.9)];
            arm.lineWidth = 1.1;
            arm.lineCapStyle = NSLineCapStyleRound;
            [arm stroke];

            // Bottom bay line + status LED
            NSBezierPath* bay = [NSBezierPath bezierPath];
            [bay moveToPoint:NSMakePoint(x + 1.2, y + 3.0)];
            [bay lineToPoint:NSMakePoint(x + 9.4, y + 3.0)];
            bay.lineWidth = 0.85;
            [[strokeCol colorWithAlphaComponent:0.55] setStroke];
            [bay stroke];
            [strokeCol setFill];
            [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x + 7.2, y + 1.55, 1.3, 1.3)] fill];
            break;
        }
        case MBMetricCpuTemp: {
            // Sleek laboratory thermometer
            NSBezierPath* stem = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(x + 2.9, y + 3.4, 2.4, 7.6) xRadius:1.2 yRadius:1.2];
            stem.lineWidth = 1.05;
            [stem stroke];
            [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x + 2.1, y + 1.0, 4.0, 4.0)] fill];

            NSBezierPath* ticks = [NSBezierPath bezierPath];
            for (CGFloat ty : {5.6, 7.6, 9.6}) {
                [ticks moveToPoint:NSMakePoint(x + 6.4, y + ty)];
                [ticks lineToPoint:NSMakePoint(x + 8.1, y + ty)];
            }
            ticks.lineWidth = 0.95;
            ticks.lineCapStyle = NSLineCapStyleRound;
            [ticks stroke];
            break;
        }
        case MBMetricFanPct:
        case MBMetricFanRpm: {
            // Precision 4-blade cooling fan housing
            NSBezierPath* frame = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(x + 0.8, y + 1.0, 10.0, 10.0) xRadius:2.3 yRadius:2.3];
            frame.lineWidth = 1.05;
            [frame stroke];

            CGFloat cx = x + 5.8, cy = y + 6.0;
            [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(cx - 1.15, cy - 1.15, 2.3, 2.3)] fill];
            for (int i = 0; i < 4; ++i) {
                double a = i * M_PI_2 + 0.35;
                double a2 = a + 0.65;
                NSBezierPath* blade = [NSBezierPath bezierPath];
                [blade moveToPoint:NSMakePoint(cx + 1.0 * std::cos(a), cy + 1.0 * std::sin(a))];
                [blade curveToPoint:NSMakePoint(cx + 3.4 * std::cos(a2), cy + 3.4 * std::sin(a2))
                      controlPoint1:NSMakePoint(cx + 2.6 * std::cos(a - 0.2), cy + 2.6 * std::sin(a - 0.2))
                      controlPoint2:NSMakePoint(cx + 3.6 * std::cos(a + 0.2), cy + 3.6 * std::sin(a + 0.2))];
                blade.lineWidth = 1.35;
                blade.lineCapStyle = NSLineCapStyleRound;
                [blade stroke];
            }
            break;
        }
        default: {
            // Exquisite CPU Processor Die: package + 12 pins + inner silicon core
            NSBezierPath* pkg = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(x + 2.3, y + 2.3, 7.4, 7.4) xRadius:1.4 yRadius:1.4];
            pkg.lineWidth = 1.1;
            [pkg stroke];

            NSRect core = NSMakeRect(x + 4.35, y + 4.35, 3.3, 3.3);
            [[NSBezierPath bezierPathWithRoundedRect:core xRadius:0.65 yRadius:0.65] fill];

            NSBezierPath* pins = [NSBezierPath bezierPath];
            const CGFloat offs[] = {3.9, 6.0, 8.1};
            for (CGFloat o : offs) {
                // Top & bottom pins
                [pins moveToPoint:NSMakePoint(x + o, y + 9.7)];
                [pins lineToPoint:NSMakePoint(x + o, y + 11.4)];
                [pins moveToPoint:NSMakePoint(x + o, y + 0.6)];
                [pins lineToPoint:NSMakePoint(x + o, y + 2.3)];
                // Left & right pins
                [pins moveToPoint:NSMakePoint(x + 0.6, y + o)];
                [pins lineToPoint:NSMakePoint(x + 2.3, y + o)];
                [pins moveToPoint:NSMakePoint(x + 9.7, y + o)];
                [pins lineToPoint:NSMakePoint(x + 11.4, y + o)];
            }
            pins.lineWidth = 1.05;
            pins.lineCapStyle = NSLineCapStyleRound;
            [pins stroke];
            break;
        }
    }
}

// Draws a vertical slim straight-walled beaker (width ~6.7pt, height ~14.3pt inside 18pt canvas)
static CGFloat drawSlimBeaker(CGFloat x, double fraction, NSColor* liquidCol, NSColor* glassCol) {
    const CGFloat wallL = x + 0.55;
    const CGFloat wallR = x + 6.15;
    const CGFloat wallW = wallR - wallL; // 5.6pt
    const CGFloat botY  = 1.7;
    const CGFloat topY  = 16.0;
    const CGFloat rad   = 2.3;

    // Subtle translucent glass cavity fill (straight top mouth, rounded U-bottom)
    NSBezierPath* cavity = [NSBezierPath bezierPath];
    [cavity moveToPoint:NSMakePoint(wallL, topY)];
    [cavity lineToPoint:NSMakePoint(wallL, botY + rad)];
    [cavity appendBezierPathWithArcWithCenter:NSMakePoint(wallL + rad, botY + rad)
                                       radius:rad
                                   startAngle:180
                                     endAngle:270
                                    clockwise:NO];
    [cavity lineToPoint:NSMakePoint(wallR - rad, botY)];
    [cavity appendBezierPathWithArcWithCenter:NSMakePoint(wallR - rad, botY + rad)
                                       radius:rad
                                   startAngle:270
                                     endAngle:360
                                    clockwise:NO];
    [cavity lineToPoint:NSMakePoint(wallR, topY)];
    [cavity closePath];
    [[glassCol colorWithAlphaComponent:0.11] setFill];
    [cavity fill];

    // Liquid column rising from bottom U-base
    double clamped = std::clamp(fraction, 0.0, 1.0);
    if (clamped > 0.01) {
        const CGFloat inset = 1.05;
        const CGFloat liqX = wallL + inset;
        const CGFloat liqW = wallW - inset * 2.0; // 3.5pt
        const CGFloat maxH = (topY - botY) - inset - 0.55; // ~12.7pt
        const CGFloat liqH = std::max<CGFloat>(1.8, maxH * clamped);
        NSBezierPath* liq = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(liqX, botY + inset, liqW, liqH)
                                                            xRadius:1.45
                                                            yRadius:1.45];
        [liquidCol setFill];
        [liq fill];
    }

    // Straight vertical open-top beaker glass walls (no outward-flared rim)
    NSBezierPath* glass = [NSBezierPath bezierPath];
    [glass moveToPoint:NSMakePoint(wallL, topY)];
    [glass lineToPoint:NSMakePoint(wallL, botY + rad)];
    [glass appendBezierPathWithArcWithCenter:NSMakePoint(wallL + rad, botY + rad)
                                      radius:rad
                                  startAngle:180
                                    endAngle:270
                                   clockwise:NO];
    [glass lineToPoint:NSMakePoint(wallR - rad, botY)];
    [glass appendBezierPathWithArcWithCenter:NSMakePoint(wallR - rad, botY + rad)
                                      radius:rad
                                  startAngle:270
                                    endAngle:360
                                   clockwise:NO];
    [glass lineToPoint:NSMakePoint(wallR, topY)];
    glass.lineWidth = 1.1;
    glass.lineCapStyle = NSLineCapStyleRound;
    glass.lineJoinStyle = NSLineJoinStyleRound;
    [[glassCol colorWithAlphaComponent:0.68] setStroke];
    [glass stroke];

    // Micro graduation scale ticks on right glass wall (35% & 70%)
    NSBezierPath* ticks = [NSBezierPath bezierPath];
    [ticks moveToPoint:NSMakePoint(wallR - 1.5, botY + 4.8)];
    [ticks lineToPoint:NSMakePoint(wallR - 0.2, botY + 4.8)];
    [ticks moveToPoint:NSMakePoint(wallR - 1.5, botY + 9.4)];
    [ticks lineToPoint:NSMakePoint(wallR - 0.2, botY + 9.4)];
    ticks.lineWidth = 0.85;
    ticks.lineCapStyle = NSLineCapStyleRound;
    [[glassCol colorWithAlphaComponent:0.42] setStroke];
    [ticks stroke];

    return 6.7;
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

@interface MenuBarPopupPanel : NSPanel
@property (copy) void (^onCancel)(void);
@end

@implementation MenuBarPopupPanel
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return NO; }
- (void)cancelOperation:(id)sender {
    (void)sender;
    if (self.onCancel) self.onCancel();
}
@end

@interface PopupRimOverlayView : NSView
@property (assign) CGFloat cornerRadius;
@end

@implementation PopupRimOverlayView
- (NSView*)hitTest:(NSPoint)point {
    (void)point;
    return nil;
}
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect b = NSInsetRect(self.bounds, 0.5, 0.5);
    NSBezierPath* rim = [NSBezierPath bezierPathWithRoundedRect:b xRadius:self.cornerRadius yRadius:self.cornerRadius];
    [[[NSColor separatorColor] colorWithAlphaComponent:0.42] setStroke];
    rim.lineWidth = 1.0;
    [rim stroke];
}
@end

static NSImage* makeRoundedMaskImage(CGFloat radius) {
    CGFloat edge = radius * 2.0 + 2.0;
    NSImage* img = [NSImage imageWithSize:NSMakeSize(edge, edge) flipped:NO drawingHandler:^BOOL(NSRect rect) {
        [[NSColor blackColor] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:rect xRadius:radius yRadius:radius] fill];
        return YES;
    }];
    img.capInsets = NSEdgeInsetsMake(radius, radius, radius, radius);
    img.resizingMode = NSImageResizingModeStretch;
    return img;
}

@interface FanDriveController : NSObject <NSApplicationDelegate, NSWindowDelegate>
@property (strong) NSStatusItem* statusItem;
@property (strong) NSWindow* window;
@property (strong) MenuBarPopupPanel* popupPanel;
@property (strong) NSVisualEffectView* rootEffectView;
@property (strong) PopupRimOverlayView* popupRimView;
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
@property (strong) NSSegmentedControl* mbStyleControl;
@property (strong) NSView* mbPanelB;
@property (strong) NSView* mbPanelD;
@property (strong) NSView* mbPanelBeaker;
@property (strong) NSView* mbPanelClassic;
@property (strong) NSView* mbThresholdBar;

// Style B (Dual Tracks) controls
@property (strong) NSPopUpButton* mbBLeftPopup;
@property (strong) NSPopUpButton* mbBTopPopup;
@property (strong) NSPopUpButton* mbBBottomPopup;
@property (strong) NSSlider* mbBWidthSlider;
@property (strong) NSTextField* mbBWidthLabel;

// Style D (Concentric Rings) controls
@property (strong) NSPopUpButton* mbDOuterPopup;
@property (strong) NSPopUpButton* mbDInnerPopup;
@property (strong) NSPopUpButton* mbDTextPopup;

// Style Beaker controls
@property (strong) NSButton* mbBkCpuCheck;
@property (strong) NSButton* mbBkMemCheck;
@property (strong) NSButton* mbBkGpuCheck;
@property (strong) NSButton* mbBkDiskCheck;
@property (strong) NSButton* mbBkTempCheck;
@property (strong) NSButton* mbBkFanCheck;
@property (strong) NSButton* mbBkIconCheck;
@property (strong) NSButton* mbBkTextCheck;

// Color thresholds (White -> Yellow -> Red)
@property (strong) NSButton* mbColorEnableCheck;
@property (strong) NSSlider* mbYellowSlider;
@property (strong) NSSlider* mbRedSlider;
@property (strong) NSTextField* mbYellowValLabel;
@property (strong) NSTextField* mbRedValLabel;

// Classic pure-text controls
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

@implementation FanDriveController {
    SystemTelemetry _lastTelemetry;
    bool _hasLastTelemetry;
    id _globalClickMonitor;
    bool _closedNearStatusBtn;
    NSTimeInterval _lastAutoCloseTime;
}

- (void)registerDefaults {
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{
        @"windowMode": @0, // 0 = 普通窗口, 1 = 菜单栏弹窗
        @"refreshInterval": @1.5,
        // Menu Bar Style: 0 = 上下双轨(B), 1 = 同心双环(D), 2 = 竖向细烧杯, 3 = 经典文字
        @"mbStyle": @0,
        // Style B defaults (no leading dots, customizable left readout + top/bottom bars)
        @"mbBLeftMetric": @(MBMetricCpuTemp),
        @"mbBTopMetric": @(MBMetricCpuLoad),
        @"mbBBottomMetric": @(MBMetricMem),
        @"mbBTrackWidth": @28.0,
        // Style D defaults (outer/inner rings + customizable text mode)
        @"mbDOuterMetric": @(MBMetricCpuLoad),
        @"mbDInnerMetric": @(MBMetricMem),
        @"mbDTextMetric": @(MBMetricDualAuto),
        // Style Beaker defaults (arbitrary count + vector icons + optional text)
        @"mbBkCpu": @YES,
        @"mbBkMem": @YES,
        @"mbBkGpu": @NO,
        @"mbBkDisk": @NO,
        @"mbBkTemp": @NO,
        @"mbBkFan": @NO,
        @"mbBkShowIcons": @YES,
        @"mbBkShowText": @NO,
        // White -> Yellow -> Red threshold defaults
        @"mbColorEnabled": @YES,
        @"mbYellowThresh": @65,
        @"mbRedThresh": @85,
        // Classic pure-text defaults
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
    self.rootEffectView = root;
    self.mainVC.view = root;

    // Arrowless floating panel for menu bar popup mode (no top triangle)
    self.popupPanel = [[MenuBarPopupPanel alloc] initWithContentRect:frame
                                                           styleMask:NSWindowStyleMaskBorderless
                                                             backing:NSBackingStoreBuffered
                                                               defer:NO];
    self.popupPanel.opaque = NO;
    self.popupPanel.backgroundColor = [NSColor clearColor];
    self.popupPanel.hasShadow = YES;
    self.popupPanel.level = NSStatusWindowLevel;
    self.popupPanel.hidesOnDeactivate = NO;
    self.popupPanel.releasedWhenClosed = NO;
    self.popupPanel.movableByWindowBackground = NO;
    self.popupPanel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                         NSWindowCollectionBehaviorTransient |
                                         NSWindowCollectionBehaviorIgnoresCycle;
    self.popupPanel.delegate = self;
    __weak FanDriveController* weakSelf = self;
    self.popupPanel.onCancel = ^{
        [weakSelf closePopupPanel];
    };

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

    NSUserDefaults* ud = [NSUserDefaults standardUserDefaults];

    // 1. Menu Bar Style & Customization Card (Top: y 194..528, h 334)
    MonitorCardView* mbCard = [[MonitorCardView alloc] initWithFrame:NSMakeRect(18, 194, 504, 334)];
    [self.settingsView addSubview:mbCard];
    [mbCard addSubview:[self makeLabel:@"菜单栏样式与定制" frame:NSMakeRect(14, 304, 180, 18) size:13 weight:NSFontWeightSemibold color:nil]];
    NSTextField* liveHint = [self makeLabel:@"实时预览生效" frame:NSMakeRect(360, 305, 130, 16) size:11 weight:NSFontWeightMedium color:[NSColor secondaryLabelColor]];
    liveHint.alignment = NSTextAlignmentRight;
    [mbCard addSubview:liveHint];

    self.mbStyleControl = [NSSegmentedControl segmentedControlWithLabels:@[@"上下双轨 (B)", @"同心双环 (D)", @"竖向细烧杯", @"经典文字"]
                                                            trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                  target:self
                                                                  action:@selector(mbStyleChanged:)];
    self.mbStyleControl.frame = NSMakeRect(14, 268, 476, 26);
    NSInteger savedStyle = std::clamp<NSInteger>([ud integerForKey:@"mbStyle"], 0, 3);
    self.mbStyleControl.selectedSegment = savedStyle;
    [mbCard addSubview:self.mbStyleControl];

    NSBox* mbSepTop = [[NSBox alloc] initWithFrame:NSMakeRect(14, 258, 476, 1)];
    mbSepTop.boxType = NSBoxSeparator;
    [mbCard addSubview:mbSepTop];

    auto addPopupItem = [](NSPopUpButton* pop, NSString* title, NSInteger tag) {
        [pop.menu addItemWithTitle:title action:nil keyEquivalent:@""];
        pop.menu.itemArray.lastObject.tag = tag;
    };

    auto populateMetricPopup = [&](NSPopUpButton* pop, bool allowNone, bool allowDualAuto, bool includeRpm) {
        [pop removeAllItems];
        if (allowNone)     addPopupItem(pop, @"不显示", MBMetricNone);
        if (allowDualAuto) addPopupItem(pop, @"双环双数 (如 38·64)", MBMetricDualAuto);
        addPopupItem(pop, @"CPU 温度 (°C)", MBMetricCpuTemp);
        addPopupItem(pop, @"CPU 占用 (%)", MBMetricCpuLoad);
        addPopupItem(pop, @"内存占用 (%)", MBMetricMem);
        addPopupItem(pop, @"显卡占用 (智能 %)", MBMetricGpuLoad);
        addPopupItem(pop, @"核显占用 (%)", MBMetricIgpuLoad);
        addPopupItem(pop, @"独显占用 (%)", MBMetricDgpuLoad);
        addPopupItem(pop, @"独显温度 (°C)", MBMetricGpuTemp);
        addPopupItem(pop, @"磁盘占用 (%)", MBMetricDisk);
        addPopupItem(pop, @"风扇占空比 (%)", MBMetricFanPct);
        if (includeRpm) addPopupItem(pop, @"风扇转速 (RPM)", MBMetricFanRpm);
    };

    auto makeMetricPopup = [&](NSView* parent, NSRect frame, NSString* key, bool allowNone, bool allowDualAuto, bool includeRpm) -> NSPopUpButton* {
        NSPopUpButton* pop = [[NSPopUpButton alloc] initWithFrame:frame pullsDown:NO];
        pop.font = [NSFont systemFontOfSize:12];
        populateMetricPopup(pop, allowNone, allowDualAuto, includeRpm);
        NSInteger savedTag = [ud integerForKey:key];
        if (![pop selectItemWithTag:savedTag] && pop.numberOfItems > 0) {
            [pop selectItemAtIndex:0];
        }
        pop.target = self;
        pop.action = @selector(menuBarConfigChanged:);
        [parent addSubview:pop];
        return pop;
    };

    auto makePanelCheck = [&](NSView* parent, NSString* title, NSString* key, NSRect r) -> NSButton* {
        NSButton* cb = [NSButton checkboxWithTitle:title target:self action:@selector(menuBarConfigChanged:)];
        cb.frame = r;
        cb.font = [NSFont systemFontOfSize:12];
        cb.state = [ud boolForKey:key] ? NSControlStateValueOn : NSControlStateValueOff;
        [parent addSubview:cb];
        return cb;
    };

    // --- Subpanel 0: Style B (上下双轨，无前置圆点) ---
    self.mbPanelB = [[NSView alloc] initWithFrame:NSMakeRect(14, 78, 476, 174)];
    [mbCard addSubview:self.mbPanelB];
    [self.mbPanelB addSubview:[self makeLabel:@"左侧文字" frame:NSMakeRect(2, 138, 72, 18) size:12 weight:NSFontWeightMedium color:[NSColor secondaryLabelColor]]];
    self.mbBLeftPopup = makeMetricPopup(self.mbPanelB, NSMakeRect(76, 134, 156, 26), @"mbBLeftMetric", true, false, true);

    [self.mbPanelB addSubview:[self makeLabel:@"轨道长度" frame:NSMakeRect(250, 138, 64, 18) size:12 weight:NSFontWeightMedium color:[NSColor secondaryLabelColor]]];
    self.mbBWidthSlider = [[NSSlider alloc] initWithFrame:NSMakeRect(314, 136, 122, 22)];
    self.mbBWidthSlider.minValue = 18;
    self.mbBWidthSlider.maxValue = 48;
    self.mbBWidthSlider.doubleValue = std::clamp([ud doubleForKey:@"mbBTrackWidth"], 18.0, 48.0);
    self.mbBWidthSlider.continuous = YES;
    self.mbBWidthSlider.target = self;
    self.mbBWidthSlider.action = @selector(menuBarConfigChanged:);
    [self.mbPanelB addSubview:self.mbBWidthSlider];
    self.mbBWidthLabel = [self makeLabel:[NSString stringWithFormat:@"%.0fpt", self.mbBWidthSlider.doubleValue]
                                   frame:NSMakeRect(438, 138, 36, 18)
                                    size:11.5
                                  weight:NSFontWeightSemibold
                                   color:nil];
    self.mbBWidthLabel.alignment = NSTextAlignmentRight;
    [self.mbPanelB addSubview:self.mbBWidthLabel];

    [self.mbPanelB addSubview:[self makeLabel:@"上轨指标" frame:NSMakeRect(2, 92, 72, 18) size:12 weight:NSFontWeightMedium color:[NSColor secondaryLabelColor]]];
    self.mbBTopPopup = makeMetricPopup(self.mbPanelB, NSMakeRect(76, 88, 156, 26), @"mbBTopMetric", false, false, false);

    [self.mbPanelB addSubview:[self makeLabel:@"下轨指标" frame:NSMakeRect(250, 92, 64, 18) size:12 weight:NSFontWeightMedium color:[NSColor secondaryLabelColor]]];
    self.mbBBottomPopup = makeMetricPopup(self.mbPanelB, NSMakeRect(314, 88, 160, 26), @"mbBBottomMetric", false, false, false);

    [self.mbPanelB addSubview:[self makeLabel:@"极简无前导点平行双进度条；左侧文字可设为「不显示」仅留纯双轨图标。"
                                        frame:NSMakeRect(2, 14, 470, 16)
                                         size:11
                                       weight:NSFontWeightRegular
                                        color:[NSColor tertiaryLabelColor]]];

    // --- Subpanel 1: Style D (同心双环) ---
    self.mbPanelD = [[NSView alloc] initWithFrame:NSMakeRect(14, 78, 476, 174)];
    [mbCard addSubview:self.mbPanelD];
    [self.mbPanelD addSubview:[self makeLabel:@"外环指标" frame:NSMakeRect(2, 138, 72, 18) size:12 weight:NSFontWeightMedium color:[NSColor secondaryLabelColor]]];
    self.mbDOuterPopup = makeMetricPopup(self.mbPanelD, NSMakeRect(76, 134, 156, 26), @"mbDOuterMetric", false, false, false);

    [self.mbPanelD addSubview:[self makeLabel:@"内环指标" frame:NSMakeRect(250, 138, 64, 18) size:12 weight:NSFontWeightMedium color:[NSColor secondaryLabelColor]]];
    self.mbDInnerPopup = makeMetricPopup(self.mbPanelD, NSMakeRect(314, 134, 160, 26), @"mbDInnerMetric", false, false, false);

    [self.mbPanelD addSubview:[self makeLabel:@"右侧读数" frame:NSMakeRect(2, 92, 72, 18) size:12 weight:NSFontWeightMedium color:[NSColor secondaryLabelColor]]];
    self.mbDTextPopup = makeMetricPopup(self.mbPanelD, NSMakeRect(76, 88, 224, 26), @"mbDTextMetric", true, true, true);

    [self.mbPanelD addSubview:[self makeLabel:@"支持纯双环零文字、外内双数直读（如 38·64）或单独搭配温度/转速等任意参数。"
                                        frame:NSMakeRect(2, 14, 470, 16)
                                         size:11
                                       weight:NSFontWeightRegular
                                        color:[NSColor tertiaryLabelColor]]];

    // --- Subpanel 2: Style Beaker (竖向细烧杯 + 精美硬件矢量图) ---
    self.mbPanelBeaker = [[NSView alloc] initWithFrame:NSMakeRect(14, 78, 476, 174)];
    [mbCard addSubview:self.mbPanelBeaker];
    [self.mbPanelBeaker addSubview:[self makeLabel:@"启用烧杯组（可任意多选组合，自动并排）："
                                             frame:NSMakeRect(2, 148, 340, 16)
                                              size:11.5
                                            weight:NSFontWeightMedium
                                             color:[NSColor secondaryLabelColor]]];

    self.mbBkCpuCheck  = makePanelCheck(self.mbPanelBeaker, @"CPU (芯片矢量)",   @"mbBkCpu",  NSMakeRect(2,   118, 152, 22));
    self.mbBkMemCheck  = makePanelCheck(self.mbPanelBeaker, @"内存 (内存条矢量)", @"mbBkMem",  NSMakeRect(162, 118, 156, 22));
    self.mbBkGpuCheck  = makePanelCheck(self.mbPanelBeaker, @"显卡 (显卡矢量)",   @"mbBkGpu",  NSMakeRect(326, 118, 148, 22));
    self.mbBkDiskCheck = makePanelCheck(self.mbPanelBeaker, @"磁盘 (硬盘矢量)",   @"mbBkDisk", NSMakeRect(2,   90,  152, 22));
    self.mbBkTempCheck = makePanelCheck(self.mbPanelBeaker, @"CPU 温度",          @"mbBkTemp", NSMakeRect(162, 90,  156, 22));
    self.mbBkFanCheck  = makePanelCheck(self.mbPanelBeaker, @"风扇占空比",        @"mbBkFan",  NSMakeRect(326, 90,  148, 22));

    NSBox* bkInnerSep = [[NSBox alloc] initWithFrame:NSMakeRect(2, 78, 472, 1)];
    bkInnerSep.boxType = NSBoxSeparator;
    [self.mbPanelBeaker addSubview:bkInnerSep];

    self.mbBkIconCheck = makePanelCheck(self.mbPanelBeaker, @"显示硬件矢量图标", @"mbBkShowIcons", NSMakeRect(2,   46, 168, 22));
    self.mbBkTextCheck = makePanelCheck(self.mbPanelBeaker, @"显示数值文字",     @"mbBkShowText",  NSMakeRect(184, 46, 150, 22));

    [self.mbPanelBeaker addSubview:[self makeLabel:@"微缩刻度细烧杯液位随实时负载升降，搭配自绘芯片/内存条/显卡/硬盘矢量图标。"
                                             frame:NSMakeRect(2, 14, 472, 16)
                                              size:11
                                            weight:NSFontWeightRegular
                                             color:[NSColor tertiaryLabelColor]]];

    // --- Subpanel 3: Classic Pure Text ---
    self.mbPanelClassic = [[NSView alloc] initWithFrame:NSMakeRect(14, 78, 476, 174)];
    [mbCard addSubview:self.mbPanelClassic];
    auto makeClassicCheck = [&](NSString* title, NSString* key, NSRect r) -> NSButton* {
        NSButton* cb = [NSButton checkboxWithTitle:title target:self action:@selector(menuBarSettingChanged:)];
        cb.frame = r;
        cb.font = [NSFont systemFontOfSize:12];
        cb.state = [ud boolForKey:key] ? NSControlStateValueOn : NSControlStateValueOff;
        [self.mbPanelClassic addSubview:cb];
        return cb;
    };
    self.mbIconCheck     = makeClassicCheck(@"四方块图标",     @"mbShowIcon",     NSMakeRect(2,   136, 150, 22));
    self.mbCpuTempCheck  = makeClassicCheck(@"CPU 温度",       @"mbShowCpuTemp",  NSMakeRect(162, 136, 150, 22));
    self.mbCpuLoadCheck  = makeClassicCheck(@"CPU 占用率",     @"mbShowCpuLoad",  NSMakeRect(322, 136, 150, 22));
    self.mbIgpuLoadCheck = makeClassicCheck(@"核显占用率",     @"mbShowIgpuLoad", NSMakeRect(2,   96,  150, 22));
    self.mbGpuTempCheck  = makeClassicCheck(@"独显温度",       @"mbShowGpuTemp",  NSMakeRect(162, 96,  150, 22));
    self.mbGpuLoadCheck  = makeClassicCheck(@"独显占用率",     @"mbShowGpuLoad",  NSMakeRect(322, 96,  150, 22));
    self.mbFanRpmCheck   = makeClassicCheck(@"风扇转速 (RPM)", @"mbShowFanRpm",   NSMakeRect(2,   56,  156, 22));
    self.mbMemCheck      = makeClassicCheck(@"内存占用",       @"mbShowMem",      NSMakeRect(162, 56,  150, 22));
    self.mbDiskCheck     = makeClassicCheck(@"磁盘占用",       @"mbShowDisk",     NSMakeRect(322, 56,  150, 22));

    // --- Shared Threshold Color Bar (White -> Yellow -> Red) at bottom of mbCard (y: 8..72) ---
    NSBox* mbSepBot = [[NSBox alloc] initWithFrame:NSMakeRect(14, 72, 476, 1)];
    mbSepBot.boxType = NSBoxSeparator;
    [mbCard addSubview:mbSepBot];

    self.mbThresholdBar = [[NSView alloc] initWithFrame:NSMakeRect(14, 8, 476, 60)];
    [mbCard addSubview:self.mbThresholdBar];

    self.mbColorEnableCheck = makePanelCheck(self.mbThresholdBar, @"启用三段变色阈值（正常白 → 警戒黄 → 高载红）", @"mbColorEnabled", NSMakeRect(2, 36, 340, 20));

    int initYel = std::clamp<int>(static_cast<int>([ud integerForKey:@"mbYellowThresh"]), 35, 90);
    int initRed = std::clamp<int>(static_cast<int>([ud integerForKey:@"mbRedThresh"]), initYel + 5, 99);

    NSTextField* yelTag = [self makeLabel:@"● 变黄" frame:NSMakeRect(2, 9, 46, 18) size:11.5 weight:NSFontWeightSemibold color:[NSColor systemYellowColor]];
    [self.mbThresholdBar addSubview:yelTag];
    self.mbYellowSlider = [[NSSlider alloc] initWithFrame:NSMakeRect(50, 7, 136, 22)];
    self.mbYellowSlider.minValue = 35;
    self.mbYellowSlider.maxValue = 90;
    self.mbYellowSlider.integerValue = initYel;
    self.mbYellowSlider.continuous = YES;
    self.mbYellowSlider.target = self;
    self.mbYellowSlider.action = @selector(thresholdSliderChanged:);
    [self.mbThresholdBar addSubview:self.mbYellowSlider];
    self.mbYellowValLabel = [self makeLabel:[NSString stringWithFormat:@"≥%d", initYel]
                                      frame:NSMakeRect(188, 9, 36, 18)
                                       size:11.5
                                     weight:NSFontWeightBold
                                      color:nil];
    [self.mbThresholdBar addSubview:self.mbYellowValLabel];

    NSTextField* redTag = [self makeLabel:@"● 变红" frame:NSMakeRect(244, 9, 46, 18) size:11.5 weight:NSFontWeightSemibold color:[NSColor systemRedColor]];
    [self.mbThresholdBar addSubview:redTag];
    self.mbRedSlider = [[NSSlider alloc] initWithFrame:NSMakeRect(292, 7, 138, 22)];
    self.mbRedSlider.minValue = 45;
    self.mbRedSlider.maxValue = 99;
    self.mbRedSlider.integerValue = initRed;
    self.mbRedSlider.continuous = YES;
    self.mbRedSlider.target = self;
    self.mbRedSlider.action = @selector(thresholdSliderChanged:);
    [self.mbThresholdBar addSubview:self.mbRedSlider];
    self.mbRedValLabel = [self makeLabel:[NSString stringWithFormat:@"≥%d", initRed]
                                   frame:NSMakeRect(432, 9, 42, 18)
                                    size:11.5
                                  weight:NSFontWeightBold
                                   color:nil];
    self.mbRedValLabel.alignment = NSTextAlignmentRight;
    [self.mbThresholdBar addSubview:self.mbRedValLabel];

    [self syncMenuBarSettingsPanels];

    // 2. Refresh Rate Card (Middle: y 114..182, h 68)
    MonitorCardView* rateCard = [[MonitorCardView alloc] initWithFrame:NSMakeRect(18, 114, 504, 68)];
    [self.settingsView addSubview:rateCard];
    [rateCard addSubview:[self makeLabel:@"数据刷新频率" frame:NSMakeRect(14, 41, 200, 18) size:13 weight:NSFontWeightSemibold color:nil]];
    self.intervalControl = [NSSegmentedControl segmentedControlWithLabels:@[@"0.5s", @"1.0s", @"1.5s", @"2.0s", @"3.0s", @"5.0s"]
                                                             trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                   target:self
                                                                   action:@selector(intervalChanged:)];
    self.intervalControl.frame = NSMakeRect(14, 11, 476, 25);
    double curInt = [ud doubleForKey:@"refreshInterval"];
    NSArray* vals = @[@0.5, @1.0, @1.5, @2.0, @3.0, @5.0];
    NSInteger selIdx = 2;
    for (NSUInteger i = 0; i < vals.count; ++i) {
        if (std::abs([vals[i] doubleValue] - curInt) < 0.1) { selIdx = static_cast<NSInteger>(i); break; }
    }
    self.intervalControl.selectedSegment = selIdx;
    [rateCard addSubview:self.intervalControl];

    // 3. Startup & Window Mode Card (Bottom: y 14..102, h 88)
    MonitorCardView* sysCard = [[MonitorCardView alloc] initWithFrame:NSMakeRect(18, 14, 504, 88)];
    [self.settingsView addSubview:sysCard];
    [sysCard addSubview:[self makeLabel:@"界面形态" frame:NSMakeRect(16, 51, 68, 18) size:12 weight:NSFontWeightSemibold color:nil]];
    self.windowModeControl = [NSSegmentedControl segmentedControlWithLabels:@[@"普通窗口", @"菜单栏弹窗"]
                                                               trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                     target:self
                                                                     action:@selector(windowModeChanged:)];
    self.windowModeControl.frame = NSMakeRect(90, 47, 210, 25);
    self.windowModeControl.selectedSegment = [ud integerForKey:@"windowMode"] == 1 ? 1 : 0;
    [sysCard addSubview:self.windowModeControl];

    self.launchAtLoginCheck = [NSButton checkboxWithTitle:@"开机自动启动 Hardware Hub 菜单栏" target:self action:@selector(launchAtLoginToggled:)];
    self.launchAtLoginCheck.frame = NSMakeRect(16, 14, 260, 22);
    self.launchAtLoginCheck.font = [NSFont systemFontOfSize:12];
    self.launchAtLoginCheck.state = [self isLaunchAtLoginEnabled] ? NSControlStateValueOn : NSControlStateValueOff;
    [sysCard addSubview:self.launchAtLoginCheck];

    NSButton* quitBtn = [NSButton buttonWithTitle:@"完全退出" target:self action:@selector(quitApp:)];
    quitBtn.frame = NSMakeRect(382, 12, 108, 26);
    [sysCard addSubview:quitBtn];

    // Subtle glass rim border drawn on top in arrowless popup mode
    self.popupRimView = [[PopupRimOverlayView alloc] initWithFrame:frame];
    self.popupRimView.cornerRadius = 14.0;
    self.popupRimView.hidden = YES;
    [root addSubview:self.popupRimView];

    [self attachMainViewToCurrentMode];
}

- (void)removeGlobalClickMonitor {
    if (_globalClickMonitor) {
        [NSEvent removeMonitor:_globalClickMonitor];
        _globalClickMonitor = nil;
    }
}

- (void)installGlobalClickMonitor {
    [self removeGlobalClickMonitor];
    __weak FanDriveController* weakSelf = self;
    NSEventMask mask = NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskOtherMouseDown;
    _globalClickMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:mask handler:^(NSEvent*) {
        [weakSelf handleOutsideDismissTrigger];
    }];
}

- (BOOL)isMouseInStatusButton {
    if (!self.statusItem.button || !self.statusItem.button.window) return NO;
    NSRect btnRect = [self.statusItem.button convertRect:self.statusItem.button.bounds toView:nil];
    NSRect screenRect = [self.statusItem.button.window convertRectToScreen:btnRect];
    return NSPointInRect([NSEvent mouseLocation], NSInsetRect(screenRect, -4.0, -4.0));
}

- (void)closePopupPanel {
    [self removeGlobalClickMonitor];
    if (self.popupPanel.isVisible) {
        [self.popupPanel orderOut:nil];
    }
}

- (void)handleOutsideDismissTrigger {
    if (!self.popupPanel.isVisible) return;
    if ([self isMouseInStatusButton]) {
        _closedNearStatusBtn = true;
        _lastAutoCloseTime = [[NSDate date] timeIntervalSince1970];
    } else {
        _closedNearStatusBtn = false;
    }
    [self closePopupPanel];
}

- (void)windowDidResignKey:(NSNotification*)notification {
    if (notification.object == self.popupPanel) {
        [self handleOutsideDismissTrigger];
    }
}

- (void)applicationDidResignActive:(NSNotification*)notification {
    (void)notification;
    if ([[NSUserDefaults standardUserDefaults] integerForKey:@"windowMode"] == 1) {
        [self handleOutsideDismissTrigger];
    }
}

- (void)attachMainViewToCurrentMode {
    NSInteger mode = [[NSUserDefaults standardUserDefaults] integerForKey:@"windowMode"];
    if (mode == 1) {
        self.window.contentViewController = nil;
        self.rootEffectView.maskImage = makeRoundedMaskImage(14.0);
        self.rootEffectView.state = NSVisualEffectStateActive;
        self.popupRimView.hidden = NO;
        self.popupPanel.contentViewController = self.mainVC;
    } else {
        [self closePopupPanel];
        self.popupPanel.contentViewController = nil;
        self.rootEffectView.maskImage = nil;
        self.rootEffectView.state = NSVisualEffectStateFollowsWindowActiveState;
        self.popupRimView.hidden = YES;
        self.window.contentViewController = self.mainVC;
    }
}

- (BOOL)windowShouldClose:(NSWindow*)sender {
    [sender orderOut:nil];
    return NO; // Hide to menu bar instead of quitting
}

- (void)positionPopupPanelBelowStatusItem {
    NSSize sz = NSMakeSize(540, 596);
    if (self.statusItem.button && self.statusItem.button.window) {
        NSWindow* btnWin = self.statusItem.button.window;
        NSRect btnRect = [self.statusItem.button convertRect:self.statusItem.button.bounds toView:nil];
        NSRect screenRect = [btnWin convertRectToScreen:btnRect];

        if (NSMinY(screenRect) <= 100.0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self.popupPanel.isVisible) [self positionPopupPanelBelowStatusItem];
            });
        }

        CGFloat x = std::round(NSMidX(screenRect) - sz.width / 2.0);
        CGFloat y = std::round(NSMinY(screenRect) - sz.height - 6.0);

        NSScreen* scr = btnWin.screen ?: [NSScreen mainScreen];
        if (scr) {
            NSRect sf = scr.frame;
            x = std::clamp(x, NSMinX(sf) + 8.0, NSMaxX(sf) - sz.width - 8.0);
        }
        [self.popupPanel setFrame:NSMakeRect(x, y, sz.width, sz.height) display:YES];
    } else {
        [self.popupPanel setContentSize:sz];
        [self.popupPanel center];
    }
}

- (void)showCurrentContainer {
    NSInteger mode = [[NSUserDefaults standardUserDefaults] integerForKey:@"windowMode"];
    if (mode == 1) {
        [self.window orderOut:nil];
        [self attachMainViewToCurrentMode];
        [self positionPopupPanelBelowStatusItem];
        [NSApp activateIgnoringOtherApps:YES];
        [self.popupPanel makeKeyAndOrderFront:nil];
        [self.popupPanel invalidateShadow];
        [self installGlobalClickMonitor];
    } else {
        [self closePopupPanel];
        [self attachMainViewToCurrentMode];
        [self.window makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];
    }
}

- (void)toggleWindow:(id)sender {
    (void)sender;
    NSInteger mode = [[NSUserDefaults standardUserDefaults] integerForKey:@"windowMode"];
    if (mode == 1) {
        if (self.popupPanel.isVisible) {
            _closedNearStatusBtn = false;
            [self closePopupPanel];
        } else {
            NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
            if (_closedNearStatusBtn && (now - _lastAutoCloseTime) < 0.35) {
                _closedNearStatusBtn = false;
                return;
            }
            _closedNearStatusBtn = false;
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
    [self closePopupPanel];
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
    NSInteger style = std::clamp<NSInteger>([ud integerForKey:@"mbStyle"], 0, 3);

    // Style 3: Classic Pure Text
    if (style == 3) {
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
        if ([ud boolForKey:@"mbShowCpuTemp"])  [parts addObject:[NSString stringWithFormat:@"%d°C", st.cpuTemp]];
        if ([ud boolForKey:@"mbShowCpuLoad"])  [parts addObject:[NSString stringWithFormat:@"CPU %.0f%%", st.cpuUsagePct]];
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
        if ([ud boolForKey:@"mbShowFanRpm"]) [parts addObject:[NSString stringWithFormat:@"%d RPM", st.f1Rpm]];
        if ([ud boolForKey:@"mbShowMem"])    [parts addObject:[NSString stringWithFormat:@"Mem %d%%", st.memUsagePct]];
        if ([ud boolForKey:@"mbShowDisk"])   [parts addObject:[NSString stringWithFormat:@"Disk %d%%", st.diskUsagePct]];

        if (parts.count > 0) {
            NSString* prefix = [ud boolForKey:@"mbShowIcon"] ? @" " : @"";
            self.statusItem.button.title = [prefix stringByAppendingString:[parts componentsJoinedByString:@" · "]];
        } else {
            self.statusItem.button.title = [ud boolForKey:@"mbShowIcon"] ? @"" : @" Hardware Hub";
        }
        return;
    }

    // Graphical Vector Styles (0 = Dual Tracks B, 1 = Concentric Rings D, 2 = Slim Vertical Beakers)
    NSAppearance* appr = self.statusItem.button.effectiveAppearance ?: [NSApp effectiveAppearance];
    NSAppearanceName match = [appr bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]];
    bool isDarkBar = [match isEqualToString:NSAppearanceNameDarkAqua];

    bool colorEnabled = [ud boolForKey:@"mbColorEnabled"];
    int yellowTh = std::clamp<int>(static_cast<int>([ud integerForKey:@"mbYellowThresh"]), 35, 90);
    int redTh    = std::clamp<int>(static_cast<int>([ud integerForKey:@"mbRedThresh"]), yellowTh + 5, 99);
    NSColor* baseFg = menuBarThresholdColor(0, false, yellowTh, redTh, isDarkBar, 0.95);
    const CGFloat imgH = 18.0;

    NSImage* rendered = nil;

    if (style == 0) {
        // Style B: Parallel Dual Micro-Tracks (no leading dots!) + optional left metric text
        MBMetric leftM = static_cast<MBMetric>([ud integerForKey:@"mbBLeftMetric"]);
        MBMetric topM  = static_cast<MBMetric>([ud integerForKey:@"mbBTopMetric"]);
        MBMetric botM  = static_cast<MBMetric>([ud integerForKey:@"mbBBottomMetric"]);
        CGFloat trackW = std::clamp([ud doubleForKey:@"mbBTrackWidth"], 18.0, 48.0);

        EvaluatedMetric emLeft = evaluateMetric(leftM, st);
        EvaluatedMetric emTop  = evaluateMetric(topM, st);
        EvaluatedMetric emBot  = evaluateMetric(botM, st);

        bool hasLeft = (leftM != MBMetricNone && emLeft.shortText.length > 0);
        NSFont* txtFont = [NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightBold];
        NSColor* leftCol = menuBarThresholdColor(emLeft.levelForColor, colorEnabled, yellowTh, redTh, isDarkBar);
        NSDictionary* leftAttrs = @{ NSFontAttributeName: txtFont, NSForegroundColorAttributeName: leftCol };
        NSSize leftSz = hasLeft ? [emLeft.shortText sizeWithAttributes:leftAttrs] : NSZeroSize;

        CGFloat padX = 1.5;
        CGFloat gap = hasLeft ? 4.5 : 0.0;
        CGFloat totalW = std::ceil(padX * 2.0 + leftSz.width + gap + trackW);

        rendered = [NSImage imageWithSize:NSMakeSize(totalW, imgH) flipped:NO drawingHandler:^BOOL(NSRect) {
            if (hasLeft) {
                [emLeft.shortText drawAtPoint:NSMakePoint(padX, (imgH - leftSz.height) / 2.0) withAttributes:leftAttrs];
            }
            CGFloat tx = padX + leftSz.width + gap;
            const CGFloat barH = 3.8, rad = 1.9;
            const CGFloat topY = 10.4, botY = 3.8;

            // Top track
            [[baseFg colorWithAlphaComponent:0.21] setFill];
            [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(tx, topY, trackW, barH) xRadius:rad yRadius:rad] fill];
            if (emTop.fraction > 0.01) {
                CGFloat fw = std::max<CGFloat>(barH, trackW * emTop.fraction);
                [menuBarThresholdColor(emTop.levelForColor, colorEnabled, yellowTh, redTh, isDarkBar) setFill];
                [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(tx, topY, fw, barH) xRadius:rad yRadius:rad] fill];
            }

            // Bottom track
            [[baseFg colorWithAlphaComponent:0.21] setFill];
            [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(tx, botY, trackW, barH) xRadius:rad yRadius:rad] fill];
            if (emBot.fraction > 0.01) {
                CGFloat fw = std::max<CGFloat>(barH, trackW * emBot.fraction);
                [menuBarThresholdColor(emBot.levelForColor, colorEnabled, yellowTh, redTh, isDarkBar) setFill];
                [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(tx, botY, fw, barH) xRadius:rad yRadius:rad] fill];
            }
            return YES;
        }];
    } else if (style == 1) {
        // Style D: Concentric Dual Rings + customizable right readout (none / dual / single metric)
        MBMetric outerM = static_cast<MBMetric>([ud integerForKey:@"mbDOuterMetric"]);
        MBMetric innerM = static_cast<MBMetric>([ud integerForKey:@"mbDInnerMetric"]);
        MBMetric textM  = static_cast<MBMetric>([ud integerForKey:@"mbDTextMetric"]);

        EvaluatedMetric emOut = evaluateMetric(outerM, st);
        EvaluatedMetric emIn  = evaluateMetric(innerM, st);

        NSFont* txtFont = [NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightSemibold];
        NSAttributedString* rightAttrStr = nil;
        if (textM == MBMetricDualAuto) {
            NSMutableAttributedString* mas = [[NSMutableAttributedString alloc] init];
            NSColor* c1 = menuBarThresholdColor(emOut.levelForColor, colorEnabled, yellowTh, redTh, isDarkBar);
            NSColor* c2 = menuBarThresholdColor(emIn.levelForColor, colorEnabled, yellowTh, redTh, isDarkBar);
            [mas appendAttributedString:[[NSAttributedString alloc] initWithString:emOut.bareNumText
                                                                        attributes:@{NSFontAttributeName: txtFont, NSForegroundColorAttributeName: c1}]];
            [mas appendAttributedString:[[NSAttributedString alloc] initWithString:@"·"
                                                                        attributes:@{NSFontAttributeName: txtFont, NSForegroundColorAttributeName: [baseFg colorWithAlphaComponent:0.42]}]];
            [mas appendAttributedString:[[NSAttributedString alloc] initWithString:emIn.bareNumText
                                                                        attributes:@{NSFontAttributeName: txtFont, NSForegroundColorAttributeName: c2}]];
            rightAttrStr = mas;
        } else if (textM != MBMetricNone) {
            EvaluatedMetric emTxt = evaluateMetric(textM, st);
            NSColor* ct = menuBarThresholdColor(emTxt.levelForColor, colorEnabled, yellowTh, redTh, isDarkBar);
            rightAttrStr = [[NSAttributedString alloc] initWithString:emTxt.shortText
                                                           attributes:@{NSFontAttributeName: txtFont, NSForegroundColorAttributeName: ct}];
        }

        NSSize txtSz = rightAttrStr ? [rightAttrStr size] : NSZeroSize;
        const CGFloat ringBoxW = 17.5;
        CGFloat gap = rightAttrStr ? 3.8 : 0.0;
        CGFloat totalW = std::ceil(1.0 + ringBoxW + gap + txtSz.width + 1.0);

        rendered = [NSImage imageWithSize:NSMakeSize(totalW, imgH) flipped:NO drawingHandler:^BOOL(NSRect) {
            NSPoint center = NSMakePoint(1.0 + ringBoxW / 2.0, imgH / 2.0);
            auto drawRing = [&](CGFloat radius, CGFloat lw, double frac, NSColor* activeCol) {
                NSBezierPath* track = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(center.x - radius, center.y - radius, radius * 2.0, radius * 2.0)];
                track.lineWidth = lw;
                [[baseFg colorWithAlphaComponent:0.20] setStroke];
                [track stroke];

                double f = std::clamp(frac, 0.0, 1.0);
                if (f >= 0.99) {
                    NSBezierPath* full = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(center.x - radius, center.y - radius, radius * 2.0, radius * 2.0)];
                    full.lineWidth = lw;
                    [activeCol setStroke];
                    [full stroke];
                } else if (f > 0.015) {
                    double sweep = std::max(14.0, 360.0 * f);
                    NSBezierPath* arc = [NSBezierPath bezierPath];
                    [arc appendBezierPathWithArcWithCenter:center radius:radius startAngle:90.0 endAngle:(90.0 - sweep) clockwise:YES];
                    arc.lineWidth = lw;
                    arc.lineCapStyle = NSLineCapStyleRound;
                    [activeCol setStroke];
                    [arc stroke];
                }
            };

            NSColor* outCol = menuBarThresholdColor(emOut.levelForColor, colorEnabled, yellowTh, redTh, isDarkBar, 0.96);
            NSColor* inCol  = menuBarThresholdColor(emIn.levelForColor, colorEnabled, yellowTh, redTh, isDarkBar, 0.80);
            drawRing(7.1, 2.1, emOut.fraction, outCol);
            drawRing(4.0, 2.0, emIn.fraction, inCol);

            if (rightAttrStr) {
                [rightAttrStr drawAtPoint:NSMakePoint(1.0 + ringBoxW + gap, (imgH - txtSz.height) / 2.0)];
            }
            return YES;
        }];
    } else {
        // Style 2: Slim Vertical Beakers (arbitrary count + custom hardware vector icons + optional text + White/Yellow/Red thresholds)
        std::vector<MBMetric> modules;
        if ([ud boolForKey:@"mbBkCpu"])  modules.push_back(MBMetricCpuLoad);
        if ([ud boolForKey:@"mbBkMem"])  modules.push_back(MBMetricMem);
        if ([ud boolForKey:@"mbBkGpu"])  modules.push_back(MBMetricGpuLoad);
        if ([ud boolForKey:@"mbBkDisk"]) modules.push_back(MBMetricDisk);
        if ([ud boolForKey:@"mbBkTemp"]) modules.push_back(MBMetricCpuTemp);
        if ([ud boolForKey:@"mbBkFan"])  modules.push_back(MBMetricFanPct);
        if (modules.empty()) modules.push_back(MBMetricCpuLoad); // Guard against 0-width invisible status item

        bool showIcons = [ud boolForKey:@"mbBkShowIcons"];
        bool showText  = [ud boolForKey:@"mbBkShowText"];
        NSFont* valFont = [NSFont monospacedDigitSystemFontOfSize:11.0 weight:NSFontWeightSemibold];

        struct BeakerUnit {
            MBMetric metric;
            EvaluatedMetric eval;
            CGFloat iconW;
            NSSize textSz;
            NSColor* liqCol;
        };
        std::vector<BeakerUnit> units;
        units.reserve(modules.size());

        const CGFloat padX = 1.5;
        const CGFloat beakerW = 6.7;
        const CGFloat unitGap = showText ? 6.5 : (showIcons ? 5.2 : 3.4);
        CGFloat cursorX = padX;

        for (size_t i = 0; i < modules.size(); ++i) {
            MBMetric m = modules[i];
            EvaluatedMetric em = evaluateMetric(m, st);
            NSColor* lc = menuBarThresholdColor(em.levelForColor, colorEnabled, yellowTh, redTh, isDarkBar, 0.96);
            CGFloat iw = showIcons ? hardwareVectorWidth(m) : 0.0;
            NSSize tsz = showText ? [em.shortText sizeWithAttributes:@{NSFontAttributeName: valFont}] : NSZeroSize;
            units.push_back({m, em, iw, tsz, lc});

            cursorX += (showIcons ? (iw + 1.6) : 0.0) + beakerW + (showText ? (2.2 + tsz.width) : 0.0);
            if (i + 1 < modules.size()) cursorX += unitGap;
        }
        CGFloat totalW = std::ceil(cursorX + padX);

        rendered = [NSImage imageWithSize:NSMakeSize(totalW, imgH) flipped:NO drawingHandler:^BOOL(NSRect) {
            CGFloat x = padX;
            for (size_t i = 0; i < units.size(); ++i) {
                const auto& u = units[i];
                if (showIcons) {
                    NSColor* iconCol = (colorEnabled && u.eval.levelForColor >= redTh)
                        ? u.liqCol
                        : [baseFg colorWithAlphaComponent:0.90];
                    drawHardwareVector(u.metric, x, 3.0, iconCol);
                    x += u.iconW + 1.6;
                }
                drawSlimBeaker(x, u.eval.fraction, u.liqCol, baseFg);
                x += beakerW;
                if (showText) {
                    NSDictionary* attrs = @{ NSFontAttributeName: valFont, NSForegroundColorAttributeName: u.liqCol };
                    [u.eval.shortText drawAtPoint:NSMakePoint(x + 2.2, (imgH - u.textSz.height) / 2.0) withAttributes:attrs];
                    x += 2.2 + u.textSz.width;
                }
                if (i + 1 < units.size()) x += unitGap;
            }
            return YES;
        }];
    }

    if (rendered) {
        [rendered setTemplate:(!colorEnabled)];
        self.statusItem.button.title = @"";
        self.statusItem.button.imagePosition = NSImageOnly;
        self.statusItem.button.image = rendered;
    }
}

- (void)refreshUI {
    SystemTelemetry st = queryAllTelemetry();
    _lastTelemetry = st;
    _hasLastTelemetry = true;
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

- (void)syncMenuBarSettingsPanels {
    NSInteger style = self.mbStyleControl ? self.mbStyleControl.selectedSegment : 0;
    self.mbPanelB.hidden       = (style != 0);
    self.mbPanelD.hidden       = (style != 1);
    self.mbPanelBeaker.hidden  = (style != 2);
    self.mbPanelClassic.hidden = (style != 3);
    self.mbThresholdBar.hidden = (style == 3);

    bool colorOn = [[NSUserDefaults standardUserDefaults] boolForKey:@"mbColorEnabled"];
    self.mbYellowSlider.enabled = colorOn;
    self.mbRedSlider.enabled    = colorOn;
}

- (void)redrawMenuBarFast {
    if (_hasLastTelemetry) {
        [self updateMenuBarWithTelemetry:_lastTelemetry];
    } else {
        [self refreshUI];
    }
}

- (void)mbStyleChanged:(NSSegmentedControl*)sender {
    [[NSUserDefaults standardUserDefaults] setInteger:sender.selectedSegment forKey:@"mbStyle"];
    [self syncMenuBarSettingsPanels];
    [self redrawMenuBarFast];
}

- (void)menuBarConfigChanged:(id)sender {
    (void)sender;
    NSUserDefaults* ud = [NSUserDefaults standardUserDefaults];
    // Style B
    if (self.mbBLeftPopup.selectedItem)   [ud setInteger:self.mbBLeftPopup.selectedItem.tag forKey:@"mbBLeftMetric"];
    if (self.mbBTopPopup.selectedItem)    [ud setInteger:self.mbBTopPopup.selectedItem.tag forKey:@"mbBTopMetric"];
    if (self.mbBBottomPopup.selectedItem) [ud setInteger:self.mbBBottomPopup.selectedItem.tag forKey:@"mbBBottomMetric"];
    if (self.mbBWidthSlider) {
        double w = std::round(self.mbBWidthSlider.doubleValue);
        [ud setDouble:w forKey:@"mbBTrackWidth"];
        self.mbBWidthLabel.stringValue = [NSString stringWithFormat:@"%.0fpt", w];
    }
    // Style D
    if (self.mbDOuterPopup.selectedItem) [ud setInteger:self.mbDOuterPopup.selectedItem.tag forKey:@"mbDOuterMetric"];
    if (self.mbDInnerPopup.selectedItem) [ud setInteger:self.mbDInnerPopup.selectedItem.tag forKey:@"mbDInnerMetric"];
    if (self.mbDTextPopup.selectedItem)  [ud setInteger:self.mbDTextPopup.selectedItem.tag forKey:@"mbDTextMetric"];
    // Style Beaker
    [ud setBool:(self.mbBkCpuCheck.state  == NSControlStateValueOn) forKey:@"mbBkCpu"];
    [ud setBool:(self.mbBkMemCheck.state  == NSControlStateValueOn) forKey:@"mbBkMem"];
    [ud setBool:(self.mbBkGpuCheck.state  == NSControlStateValueOn) forKey:@"mbBkGpu"];
    [ud setBool:(self.mbBkDiskCheck.state == NSControlStateValueOn) forKey:@"mbBkDisk"];
    [ud setBool:(self.mbBkTempCheck.state == NSControlStateValueOn) forKey:@"mbBkTemp"];
    [ud setBool:(self.mbBkFanCheck.state  == NSControlStateValueOn) forKey:@"mbBkFan"];
    [ud setBool:(self.mbBkIconCheck.state == NSControlStateValueOn) forKey:@"mbBkShowIcons"];
    [ud setBool:(self.mbBkTextCheck.state == NSControlStateValueOn) forKey:@"mbBkShowText"];
    // Color enable
    [ud setBool:(self.mbColorEnableCheck.state == NSControlStateValueOn) forKey:@"mbColorEnabled"];

    [self syncMenuBarSettingsPanels];
    [self redrawMenuBarFast];
}

- (void)thresholdSliderChanged:(NSSlider*)sender {
    NSUserDefaults* ud = [NSUserDefaults standardUserDefaults];
    int yel = static_cast<int>(self.mbYellowSlider.integerValue);
    int red = static_cast<int>(self.mbRedSlider.integerValue);
    if (sender == self.mbYellowSlider && red < yel + 5) {
        red = std::min(99, yel + 5);
        self.mbRedSlider.integerValue = red;
    } else if (sender == self.mbRedSlider && yel > red - 5) {
        yel = std::max(35, red - 5);
        self.mbYellowSlider.integerValue = yel;
    }
    [ud setInteger:yel forKey:@"mbYellowThresh"];
    [ud setInteger:red forKey:@"mbRedThresh"];
    self.mbYellowValLabel.stringValue = [NSString stringWithFormat:@"≥%d", yel];
    self.mbRedValLabel.stringValue    = [NSString stringWithFormat:@"≥%d", red];
    [self redrawMenuBarFast];
}

- (void)menuBarSettingChanged:(NSButton*)sender {
    NSUserDefaults* ud = [NSUserDefaults standardUserDefaults];
    if (sender == self.mbIconCheck)     [ud setBool:(sender.state == NSControlStateValueOn) forKey:@"mbShowIcon"];
    if (sender == self.mbCpuTempCheck)  [ud setBool:(sender.state == NSControlStateValueOn) forKey:@"mbShowCpuTemp"];
    if (sender == self.mbCpuLoadCheck)  [ud setBool:(sender.state == NSControlStateValueOn) forKey:@"mbShowCpuLoad"];
    if (sender == self.mbIgpuLoadCheck) [ud setBool:(sender.state == NSControlStateValueOn) forKey:@"mbShowIgpuLoad"];
    if (sender == self.mbGpuTempCheck)  [ud setBool:(sender.state == NSControlStateValueOn) forKey:@"mbShowGpuTemp"];
    if (sender == self.mbGpuLoadCheck)  [ud setBool:(sender.state == NSControlStateValueOn) forKey:@"mbShowGpuLoad"];
    if (sender == self.mbFanRpmCheck)   [ud setBool:(sender.state == NSControlStateValueOn) forKey:@"mbShowFanRpm"];
    if (sender == self.mbMemCheck)      [ud setBool:(sender.state == NSControlStateValueOn) forKey:@"mbShowMem"];
    if (sender == self.mbDiskCheck)     [ud setBool:(sender.state == NSControlStateValueOn) forKey:@"mbShowDisk"];
    [self redrawMenuBarFast];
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

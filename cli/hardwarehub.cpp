#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>

#include <csignal>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <iostream>
#include <unistd.h>

static volatile sig_atomic_t gRunning = 1;

static void handleSignal(int) {
    gRunning = 0;
}

static io_service_t findClevoService() {
    CFMutableDictionaryRef matching = IOServiceMatching("ClevoFanProbe");
    if (!matching) {
        return IO_OBJECT_NULL;
    }
    return IOServiceGetMatchingService(kIOMainPortDefault, matching);
}

static uint32_t readUInt32Prop(io_service_t svc, CFStringRef key, uint32_t fallback = 0) {
    CFTypeRef ref = IORegistryEntryCreateCFProperty(svc, key, kCFAllocatorDefault, 0);
    if (!ref) {
        return fallback;
    }
    uint32_t val = fallback;
    if (CFGetTypeID(ref) == CFNumberGetTypeID()) {
        CFNumberGetValue(static_cast<CFNumberRef>(ref), kCFNumberSInt32Type, &val);
    }
    CFRelease(ref);
    return val;
}

static std::string readStringProp(io_service_t svc, CFStringRef key, const char* fallback = "EC-Auto") {
    CFTypeRef ref = IORegistryEntryCreateCFProperty(svc, key, kCFAllocatorDefault, 0);
    if (!ref) {
        return fallback;
    }
    std::string out = fallback;
    if (CFGetTypeID(ref) == CFStringGetTypeID()) {
        char buf[64];
        if (CFStringGetCString(static_cast<CFStringRef>(ref), buf, sizeof(buf), kCFStringEncodingUTF8)) {
            out = buf;
        }
    }
    CFRelease(ref);
    return out;
}

static int setNumberProp(io_service_t svc, CFStringRef key, uint32_t value) {
    CFNumberRef num = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &value);
    if (!num) {
        return -1;
    }
    CFMutableDictionaryRef dict = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(dict, key, num);
    kern_return_t kr = IORegistryEntrySetCFProperties(svc, dict);
    CFRelease(dict);
    CFRelease(num);
    if (kr != KERN_SUCCESS) {
        std::cerr << "IORegistryEntrySetCFProperties failed: 0x" << std::hex << kr
                  << std::dec << " (try running with sudo)\n";
        return 1;
    }
    return 0;
}

static uint32_t pctToDuty(int pct) {
    if (pct <= 0) return 0;
    if (pct >= 100) return 255;
    return static_cast<uint32_t>((pct * 255 + 50) / 100);
}

static int dutyToPct(uint32_t duty) {
    if (duty == 0) return 0;
    if (duty >= 255) return 100;
    return static_cast<int>((duty * 100 + 127) / 255);
}

static void printStatus(io_service_t svc) {
    uint32_t f1rpm = readUInt32Prop(svc, CFSTR("DEVT_Fan1RPM"));
    uint32_t f2rpm = readUInt32Prop(svc, CFSTR("DEVT_Fan2RPM"));
    uint32_t f1duty = readUInt32Prop(svc, CFSTR("DEVT_Fan1Duty"));
    uint32_t f2duty = readUInt32Prop(svc, CFSTR("DEVT_Fan2Duty"));
    uint32_t t1 = readUInt32Prop(svc, CFSTR("CPU_Temp1"));
    uint32_t t2 = readUInt32Prop(svc, CFSTR("DEVT_Fan2Temp"));
    std::string mode = readStringProp(svc, CFSTR("FanControlMode"));

    std::cout << "Mode      : " << mode << "\n"
              << "CPU Temp  : " << t1 << " C\n"
              << "GPU/Sys T : " << t2 << " C\n"
              << "Fan 1(CPU): " << f1rpm << " RPM (" << dutyToPct(f1duty) << "%, raw=" << f1duty << ")\n"
              << "Fan 2(GPU): " << f2rpm << " RPM (" << dutyToPct(f2duty) << "%, raw=" << f2duty << ")\n";
}

static int targetPctForTemp(uint32_t temp, int prevPct) {
    // Quiet curve with 3C hysteresis
    if (temp >= 85) return 100;
    if (temp >= 78) return (prevPct == 100 && temp >= 82) ? 100 : 80;
    if (temp >= 68) return (prevPct >= 80 && temp >= 75) ? 80 : 55;
    if (temp >= 58) return (prevPct >= 55 && temp >= 65) ? 55 : 35;
    if (temp >= 50) return (prevPct >= 35 && temp >= 55) ? 35 : 22;
    if (prevPct >= 22 && temp >= 47) return 22;
    return 0;
}

static void printUsage(const char* prog) {
    std::cerr << "Usage:\n"
              << "  " << prog << " status\n"
              << "  sudo " << prog << " set <fan1_pct> [fan2_pct]\n"
              << "  sudo " << prog << " auto\n"
              << "  sudo " << prog << " curve\n";
}

int main(int argc, char* argv[]) {
    if (argc < 2) {
        printUsage(argv[0]);
        return 1;
    }

    io_service_t svc = findClevoService();
    if (svc == IO_OBJECT_NULL) {
        std::cerr << "Error: ClevoFanProbe service not found in IORegistry.\n";
        return 1;
    }

    int rc = 0;
    const char* cmd = argv[1];

    if (std::strcmp(cmd, "status") == 0) {
        printStatus(svc);
    } else if (std::strcmp(cmd, "auto") == 0) {
        rc = setNumberProp(svc, CFSTR("SetAuto"), 0x0F);
        if (rc == 0) {
            std::cout << "Restored EC automatic fan control.\n";
        }
    } else if (std::strcmp(cmd, "set") == 0) {
        if (argc < 3) {
            printUsage(argv[0]);
            rc = 1;
        } else {
            int p1 = std::atoi(argv[2]);
            int p2 = (argc >= 4) ? std::atoi(argv[3]) : p1;
            uint32_t packed = pctToDuty(p1) | (pctToDuty(p2) << 8);
            rc = setNumberProp(svc, CFSTR("SetDuty"), packed);
            if (rc == 0) {
                std::cout << "Set Fan1=" << p1 << "%, Fan2=" << p2 << "% (packed=0x"
                          << std::hex << packed << std::dec << ")\n";
            }
        }
    } else if (std::strcmp(cmd, "curve") == 0) {
        std::signal(SIGINT, handleSignal);
        std::signal(SIGTERM, handleSignal);
        std::cout << "Running quiet fan curve (Ctrl+C to stop and restore EC Auto)...\n";
        int lastPct = -1;
        while (gRunning) {
            uint32_t t1 = readUInt32Prop(svc, CFSTR("CPU_Temp1"));
            uint32_t t2 = readUInt32Prop(svc, CFSTR("DEVT_Fan2Temp"));
            uint32_t maxT = (t1 > t2) ? t1 : t2;
            int pct = targetPctForTemp(maxT, lastPct);
            if (pct != lastPct) {
                uint32_t d = pctToDuty(pct);
                uint32_t packed = d | (d << 8);
                if (setNumberProp(svc, CFSTR("SetDuty"), packed) != 0) {
                    rc = 1;
                    break;
                }
                std::cout << "[Temp=" << maxT << "C] -> Fan1/2=" << pct << "%\n";
                lastPct = pct;
            }
            sleep(2);
        }
        setNumberProp(svc, CFSTR("SetAuto"), 0x0F);
        std::cout << "Restored EC automatic fan control.\n";
    } else {
        printUsage(argv[0]);
        rc = 1;
    }

    IOObjectRelease(svc);
    return rc;
}

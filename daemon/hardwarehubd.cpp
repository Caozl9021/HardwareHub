#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>

#include <algorithm>
#include <cerrno>
#include <csignal>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <iostream>
#include <sstream>
#include <string>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>
#include <vector>

static const char* kSockPath = "/var/run/hardwarehub.sock";
static const char* kConfigDir = "/Library/Application Support/HardwareHub";
static const char* kConfigPath = "/Library/Application Support/HardwareHub/config.conf";

static volatile sig_atomic_t gRunning = 1;

static void handleSignal(int) {
    gRunning = 0;
}

struct CurvePoint {
    int temp;
    int pct;
};

enum class Mode {
    Auto = 0,
    Manual = 1,
    Curve = 2
};

struct Config {
    Mode mode = Mode::Curve;
    int manualFan1 = 30;
    int manualFan2 = 30;
    std::vector<CurvePoint> curve = {
        {40, 12},
        {58, 18},
        {68, 28},
        {76, 50},
        {85, 90}
    };
};

static io_service_t findClevoService() {
    CFMutableDictionaryRef matching = IOServiceMatching("ClevoFanProbe");
    if (!matching) return IO_OBJECT_NULL;
    return IOServiceGetMatchingService(kIOMainPortDefault, matching);
}

static uint32_t readUInt32Prop(io_service_t svc, CFStringRef key, uint32_t fallback = 0) {
    CFTypeRef ref = IORegistryEntryCreateCFProperty(svc, key, kCFAllocatorDefault, 0);
    if (!ref) return fallback;
    uint32_t val = fallback;
    if (CFGetTypeID(ref) == CFNumberGetTypeID()) {
        CFNumberGetValue(static_cast<CFNumberRef>(ref), kCFNumberSInt32Type, &val);
    }
    CFRelease(ref);
    return val;
}

static bool setNumberProp(io_service_t svc, CFStringRef key, uint32_t value) {
    CFNumberRef num = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &value);
    if (!num) return false;
    CFMutableDictionaryRef dict = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(dict, key, num);
    kern_return_t kr = IORegistryEntrySetCFProperties(svc, dict);
    CFRelease(dict);
    CFRelease(num);
    return kr == KERN_SUCCESS;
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

static void saveConfig(const Config& cfg) {
    mkdir(kConfigDir, 0755);
    FILE* f = std::fopen(kConfigPath, "w");
    if (!f) return;
    const char* modeStr = (cfg.mode == Mode::Auto) ? "auto" : (cfg.mode == Mode::Manual ? "manual" : "curve");
    std::fprintf(f, "mode=%s\n", modeStr);
    std::fprintf(f, "manual_fan1=%d\n", cfg.manualFan1);
    std::fprintf(f, "manual_fan2=%d\n", cfg.manualFan2);
    std::fprintf(f, "curve=");
    for (size_t i = 0; i < cfg.curve.size(); ++i) {
        std::fprintf(f, "%s%d:%d", (i > 0 ? "," : ""), cfg.curve[i].temp, cfg.curve[i].pct);
    }
    std::fprintf(f, "\n");
    std::fclose(f);
}

static void loadConfig(Config& cfg) {
    FILE* f = std::fopen(kConfigPath, "r");
    if (!f) return;
    char line[512];
    while (std::fgets(line, sizeof(line), f)) {
        std::string s(line);
        while (!s.empty() && (s.back() == '\n' || s.back() == '\r')) s.pop_back();
        auto eq = s.find('=');
        if (eq == std::string::npos) continue;
        std::string k = s.substr(0, eq);
        std::string v = s.substr(eq + 1);
        if (k == "mode") {
            if (v == "auto") cfg.mode = Mode::Auto;
            else if (v == "manual") cfg.mode = Mode::Manual;
            else if (v == "curve") cfg.mode = Mode::Curve;
        } else if (k == "manual_fan1") {
            cfg.manualFan1 = std::clamp(std::atoi(v.c_str()), 0, 100);
        } else if (k == "manual_fan2") {
            cfg.manualFan2 = std::clamp(std::atoi(v.c_str()), 0, 100);
        } else if (k == "curve") {
            std::vector<CurvePoint> pts;
            std::stringstream ss(v);
            std::string item;
            while (std::getline(ss, item, ',')) {
                auto col = item.find(':');
                if (col != std::string::npos) {
                    int t = std::clamp(std::atoi(item.substr(0, col).c_str()), 20, 105);
                    int p = std::clamp(std::atoi(item.substr(col + 1).c_str()), 0, 100);
                    pts.push_back({t, p});
                }
            }
            if (pts.size() >= 2) {
                std::sort(pts.begin(), pts.end(), [](const CurvePoint& a, const CurvePoint& b) {
                    return a.temp < b.temp;
                });
                cfg.curve = pts;
            }
        }
    }
    std::fclose(f);
}

static int evalCurveStepless(const std::vector<CurvePoint>& pts, int temp) {
    if (pts.empty()) return 50;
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

static std::string formatStatusLine(io_service_t svc, const Config& cfg) {
    uint32_t f1rpm = readUInt32Prop(svc, CFSTR("DEVT_Fan1RPM"));
    uint32_t f2rpm = readUInt32Prop(svc, CFSTR("DEVT_Fan2RPM"));
    uint32_t f1duty = readUInt32Prop(svc, CFSTR("DEVT_Fan1Duty"));
    uint32_t f2duty = readUInt32Prop(svc, CFSTR("DEVT_Fan2Duty"));
    uint32_t t1 = readUInt32Prop(svc, CFSTR("CPU_Temp1"));
    uint32_t t2 = readUInt32Prop(svc, CFSTR("DEVT_Fan2Temp"));
    uint32_t g1 = readUInt32Prop(svc, CFSTR("GPU_Temp1"));
    uint32_t cpuT = std::max(t1, t2);

    const char* modeStr = (cfg.mode == Mode::Auto) ? "auto" : (cfg.mode == Mode::Manual ? "manual" : "curve");
    std::ostringstream oss;
    oss << "OK mode=" << modeStr
        << " cpu_t=" << cpuT
        << " gpu_t=" << g1
        << " f1_rpm=" << f1rpm
        << " f2_rpm=" << f2rpm
        << " f1_pct=" << dutyToPct(f1duty)
        << " f2_pct=" << dutyToPct(f2duty)
        << " man1=" << cfg.manualFan1
        << " man2=" << cfg.manualFan2
        << " curve=";
    for (size_t i = 0; i < cfg.curve.size(); ++i) {
        if (i > 0) oss << ",";
        oss << cfg.curve[i].temp << ":" << cfg.curve[i].pct;
    }
    oss << "\n";
    return oss.str();
}

struct CurveFilter {
    static constexpr size_t kWindowSize = 3; // ~4.5s sliding average at 1.5s poll interval
    static constexpr int kEmergencyTemp = 92;

    int samples[kWindowSize] = {};
    size_t count = 0;
    size_t nextIdx = 0;
    int peakTemp = 0;

    void reset() {
        count = 0;
        nextIdx = 0;
        peakTemp = 0;
    }

    int update(int curTemp, bool recordSample) {
        if (recordSample || count == 0) {
            samples[nextIdx] = curTemp;
            nextIdx = (nextIdx + 1) % kWindowSize;
            if (count < kWindowSize) ++count;
        }

        int sum = 0;
        for (size_t i = 0; i < count; ++i) {
            sum += samples[i];
        }
        int smoothed = (sum + static_cast<int>(count) / 2) / static_cast<int>(count);
        int effective = (curTemp >= kEmergencyTemp) ? std::max(curTemp, smoothed) : smoothed;

        if (effective > peakTemp) {
            peakTemp = effective;
        } else if (effective < peakTemp - 2) {
            peakTemp = effective + 2;
        }
        return peakTemp;
    }
};

static void applyMode(io_service_t svc, const Config& cfg, int& lastAppliedPct1, int& lastAppliedPct2,
                      CurveFilter& filter, bool recordSample) {
    if (cfg.mode == Mode::Auto) {
        if (lastAppliedPct1 != -2) {
            setNumberProp(svc, CFSTR("SetAuto"), 0x0F);
            lastAppliedPct1 = -2;
            lastAppliedPct2 = -2;
        }
        return;
    }

    if (cfg.mode == Mode::Manual) {
        if (lastAppliedPct1 != cfg.manualFan1 || lastAppliedPct2 != cfg.manualFan2) {
            uint32_t packed = pctToDuty(cfg.manualFan1) | (pctToDuty(cfg.manualFan2) << 8);
            setNumberProp(svc, CFSTR("SetDuty"), packed);
            lastAppliedPct1 = cfg.manualFan1;
            lastAppliedPct2 = cfg.manualFan2;
        }
        return;
    }

    // Curve mode: sliding-window spike filter + 2C downward hysteresis + stepless interpolation
    int t1 = static_cast<int>(readUInt32Prop(svc, CFSTR("CPU_Temp1")));
    int t2 = static_cast<int>(readUInt32Prop(svc, CFSTR("DEVT_Fan2Temp")));
    int curTemp = std::max(t1, t2);
    int evalTemp = filter.update(curTemp, recordSample);

    int targetPct = evalCurveStepless(cfg.curve, evalTemp);
    if (std::abs(targetPct - lastAppliedPct1) >= 1) {
        uint32_t d = pctToDuty(targetPct);
        uint32_t packed = d | (d << 8);
        setNumberProp(svc, CFSTR("SetDuty"), packed);
        lastAppliedPct1 = targetPct;
        lastAppliedPct2 = targetPct;
    }
}

int main() {
    std::signal(SIGINT, handleSignal);
    std::signal(SIGTERM, handleSignal);
    std::signal(SIGPIPE, SIG_IGN);

    io_service_t svc = findClevoService();
    if (svc == IO_OBJECT_NULL) {
        std::cerr << "fandrived: ClevoFanProbe service not found.\n";
        return 1;
    }

    Config cfg;
    loadConfig(cfg);

    unlink(kSockPath);
    int srv = socket(AF_UNIX, SOCK_STREAM, 0);
    if (srv < 0) {
        std::perror("socket");
        IOObjectRelease(svc);
        return 1;
    }

    sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    std::strncpy(addr.sun_path, kSockPath, sizeof(addr.sun_path) - 1);
    if (bind(srv, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) < 0) {
        std::perror("bind");
        close(srv);
        IOObjectRelease(svc);
        return 1;
    }
    chmod(kSockPath, 0666);
    listen(srv, 8);
    fcntl(srv, F_SETFL, O_NONBLOCK);

    int lastPct1 = -1;
    int lastPct2 = -1;
    CurveFilter filter;

    while (gRunning) {
        applyMode(svc, cfg, lastPct1, lastPct2, filter, true);

        // Poll socket for up to 1.5s
        for (int i = 0; i < 15 && gRunning; ++i) {
            fd_set rfds;
            FD_ZERO(&rfds);
            FD_SET(srv, &rfds);
            timeval tv{0, 100000}; // 100ms
            if (select(srv + 1, &rfds, nullptr, nullptr, &tv) > 0) {
                int cli = accept(srv, nullptr, nullptr);
                if (cli >= 0) {
                    int flags = fcntl(cli, F_GETFL, 0);
                    if (flags >= 0) {
                        fcntl(cli, F_SETFL, flags & ~O_NONBLOCK);
                    }
                    timeval cliTv{0, 200000}; // 200ms read timeout
                    setsockopt(cli, SOL_SOCKET, SO_RCVTIMEO, &cliTv, sizeof(cliTv));
                    char buf[512];
                    ssize_t n = read(cli, buf, sizeof(buf) - 1);
                    if (n > 0) {
                        buf[n] = '\0';
                        std::string cmd(buf);
                        while (!cmd.empty() && (cmd.back() == '\n' || cmd.back() == '\r')) cmd.pop_back();

                        std::istringstream iss(cmd);
                        std::string op;
                        iss >> op;

                        if (op == "STATUS") {
                            std::string resp = formatStatusLine(svc, cfg);
                            write(cli, resp.data(), resp.size());
                        } else if (op == "AUTO") {
                            cfg.mode = Mode::Auto;
                            lastPct1 = -1;
                            filter.reset();
                            applyMode(svc, cfg, lastPct1, lastPct2, filter, false);
                            saveConfig(cfg);
                            std::string resp = formatStatusLine(svc, cfg);
                            write(cli, resp.data(), resp.size());
                        } else if (op == "CURVE") {
                            cfg.mode = Mode::Curve;
                            lastPct1 = -1;
                            filter.reset();
                            applyMode(svc, cfg, lastPct1, lastPct2, filter, true);
                            saveConfig(cfg);
                            std::string resp = formatStatusLine(svc, cfg);
                            write(cli, resp.data(), resp.size());
                        } else if (op == "SET") {
                            int p1 = 0, p2 = 0;
                            if (iss >> p1) {
                                if (!(iss >> p2)) p2 = p1;
                                cfg.mode = Mode::Manual;
                                cfg.manualFan1 = std::clamp(p1, 0, 100);
                                cfg.manualFan2 = std::clamp(p2, 0, 100);
                                lastPct1 = -1;
                                filter.reset();
                                applyMode(svc, cfg, lastPct1, lastPct2, filter, false);
                                saveConfig(cfg);
                                std::string resp = formatStatusLine(svc, cfg);
                                write(cli, resp.data(), resp.size());
                            } else {
                                const char* err = "ERR invalid SET args\n";
                                write(cli, err, std::strlen(err));
                            }
                        } else if (op == "SETCURVE") {
                            std::string spec;
                            if (iss >> spec) {
                                std::vector<CurvePoint> pts;
                                std::stringstream ss(spec);
                                std::string item;
                                while (std::getline(ss, item, ',')) {
                                    auto col = item.find(':');
                                    if (col != std::string::npos) {
                                        int t = std::clamp(std::atoi(item.substr(0, col).c_str()), 20, 105);
                                        int p = std::clamp(std::atoi(item.substr(col + 1).c_str()), 0, 100);
                                        pts.push_back({t, p});
                                    }
                                }
                                if (pts.size() >= 2) {
                                    std::sort(pts.begin(), pts.end(), [](const CurvePoint& a, const CurvePoint& b) {
                                        return a.temp < b.temp;
                                    });
                                    cfg.curve = pts;
                                    cfg.mode = Mode::Curve;
                                    lastPct1 = -1;
                                    filter.peakTemp = 0;
                                    applyMode(svc, cfg, lastPct1, lastPct2, filter, false);
                                    saveConfig(cfg);
                                    std::string resp = formatStatusLine(svc, cfg);
                                    write(cli, resp.data(), resp.size());
                                } else {
                                    const char* err = "ERR need >= 2 points\n";
                                    write(cli, err, std::strlen(err));
                                }
                            }
                        } else {
                            const char* err = "ERR unknown command\n";
                            write(cli, err, std::strlen(err));
                        }
                    }
                    close(cli);
                }
            }
        }
    }

    setNumberProp(svc, CFSTR("SetAuto"), 0x0F);
    close(srv);
    unlink(kSockPath);
    IOObjectRelease(svc);
    return 0;
}

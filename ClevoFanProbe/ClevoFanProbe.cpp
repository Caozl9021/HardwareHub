#include <IOKit/IOCommandGate.h>
#include <IOKit/IOService.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOTimerEventSource.h>
#include <IOKit/IOWorkLoop.h>
#include <IOKit/acpi/IOACPIPlatformDevice.h>
#include <kern/clock.h>
#include <libkern/c++/OSData.h>
#include <libkern/c++/OSDictionary.h>
#include <libkern/c++/OSNumber.h>
#include <libkern/c++/OSString.h>
#include <mach/kmod.h>

extern "C" {
extern kern_return_t _start(kmod_info_t* ki, void* data);
extern kern_return_t _stop(kmod_info_t* ki, void* data);
__attribute__((visibility("hidden"))) kern_return_t (*_realmain)(kmod_info_t* ki, void* data) = nullptr;
__attribute__((visibility("hidden"))) kern_return_t (*_antimain)(kmod_info_t* ki, void* data) = nullptr;
KMOD_EXPLICIT_DECL(com.fandrive.ClevoFanProbe, "0.1.0", _start, _stop)
}

static constexpr UInt32 kPollBit0C = 1U << 0; // DEVT 256-byte buffer
static constexpr UInt32 kPollBit64 = 1U << 1; // Fan 1 (CPU) telemetry
static constexpr UInt32 kPollBit6E = 1U << 2; // Fan 2 (GPU) telemetry
static constexpr UInt32 kPollBit63 = 1U << 3; // Fan 3 / extra telemetry
static constexpr UInt32 kPollMaskAll = kPollBit0C | kPollBit64 | kPollBit6E | kPollBit63;
static constexpr UInt32 kMinPollIntervalMS = 1000;
static constexpr UInt32 kMaxPollIntervalMS = 60000;

class ClevoFanProbe : public IOService {
    OSDeclareDefaultStructors(ClevoFanProbe)

public:
    IOService* probe(IOService* provider, SInt32* score) override;
    bool start(IOService* provider) override;
    void stop(IOService* provider) override;
    IOReturn setProperties(OSObject* properties) override;

private:
    enum class GateOp : UInt32 {
        ProbeOnce = 1,
        PollNow = 2,
        SetPollMask = 3,
        SetPollInterval = 4,
        SetAuto = 5,
        SetDuty = 6,
    };

    struct GateRequest {
        GateOp op;
        UInt32 arg;
    };

    IOACPIPlatformDevice* fAcpiDev = nullptr;
    IOWorkLoop* fWorkLoop = nullptr;
    IOTimerEventSource* fTimer = nullptr;
    IOCommandGate* fGate = nullptr;

    // Default: poll DEVT (0x0C) + Fan1/CPU (0x64) every 3000ms; skip unused 0x6E/0x63.
    UInt32 fPollMask = kPollBit0C | kPollBit64;
    UInt32 fPollIntervalMS = 3000;
    bool fEverSetDuty = false;

    static UInt64 nowUS();
    void recordOp(const char* name, IOReturn ret, UInt64 elapsedUS);
    IOReturn callWMBB(UInt32 methodId, UInt32 arg, OSObject** outObj);
    IOReturn callWMBBInt(UInt32 methodId, UInt32 arg, UInt32* outVal);

    IOReturn poll0C();
    IOReturn poll64();
    IOReturn poll6E();
    IOReturn poll63();
    IOReturn pollByOpcode(UInt32 opcode);
    void pollSensors();
    void updateTimerState();

    IOReturn handleGateRequest(GateRequest* req);
    static IOReturn gateAction(OSObject* owner, void* arg0, void* arg1, void* arg2, void* arg3);
    static void timerFired(OSObject* owner, IOTimerEventSource* sender);
    static UInt32 rawTachToRpm(UInt16 raw);
};

OSDefineMetaClassAndStructors(ClevoFanProbe, IOService)

UInt64 ClevoFanProbe::nowUS() {
    uint64_t abs = 0;
    uint64_t ns = 0;
    clock_get_uptime(&abs);
    absolutetime_to_nanoseconds(abs, &ns);
    return ns / 1000ULL;
}

void ClevoFanProbe::recordOp(const char* name, IOReturn ret, UInt64 elapsedUS) {
    setProperty("LastOp", name);
    setProperty("LastOpRet", (UInt64)(UInt32)ret, 32);
    setProperty("LastOpUS", elapsedUS, 64);
}

IOService* ClevoFanProbe::probe(IOService* provider, SInt32* score) {
    if (!IOService::probe(provider, score)) {
        return nullptr;
    }

    auto* acpi = OSDynamicCast(IOACPIPlatformDevice, provider);
    if (!acpi) {
        return nullptr;
    }

    if (acpi->validateObject("WMBB") != kIOReturnSuccess) {
        return nullptr;
    }

    // Match the primary WMI node (_UID = "0") or any PNP0C14 that exposes WMBB.
    if (score) {
        *score += 1000;
    }
    return this;
}

bool ClevoFanProbe::start(IOService* provider) {
    if (!IOService::start(provider)) {
        return false;
    }

    fAcpiDev = OSDynamicCast(IOACPIPlatformDevice, provider);
    if (!fAcpiDev) {
        return false;
    }
    fAcpiDev->retain();

    fWorkLoop = getWorkLoop();
    if (!fWorkLoop) {
        fAcpiDev->release();
        fAcpiDev = nullptr;
        return false;
    }
    fWorkLoop->retain();

    fGate = IOCommandGate::commandGate(this, &ClevoFanProbe::gateAction);
    if (!fGate || fWorkLoop->addEventSource(fGate) != kIOReturnSuccess) {
        if (fGate) {
            fGate->release();
            fGate = nullptr;
        }
        fWorkLoop->release();
        fWorkLoop = nullptr;
        fAcpiDev->release();
        fAcpiDev = nullptr;
        return false;
    }

    fTimer = IOTimerEventSource::timerEventSource(this, &ClevoFanProbe::timerFired);
    if (fTimer) {
        if (fWorkLoop->addEventSource(fTimer) != kIOReturnSuccess) {
            fTimer->release();
            fTimer = nullptr;
        }
    }

    setProperty("PollMask", (UInt64)fPollMask, 32);
    setProperty("PollIntervalMS", (UInt64)fPollIntervalMS, 32);
    setProperty("FanControlMode", "Auto");
    recordOp("none", kIOReturnSuccess, 0);

    // Populate initial telemetry before registering so clients don't read 0C at boot.
    pollSensors();
    updateTimerState();

    IOLog("ClevoFanProbe: started on %s (PollMask=0x%x, PollIntervalMS=%u)\n",
          fAcpiDev->getName(), (unsigned)fPollMask, (unsigned)fPollIntervalMS);

    registerService();
    return true;
}

void ClevoFanProbe::stop(IOService* provider) {
    if (fTimer) {
        fTimer->cancelTimeout();
        if (fWorkLoop) {
            fWorkLoop->removeEventSource(fTimer);
        }
        fTimer->release();
        fTimer = nullptr;
    }
    if (fGate) {
        if (fWorkLoop) {
            fWorkLoop->removeEventSource(fGate);
        }
        fGate->release();
        fGate = nullptr;
    }
    if (fAcpiDev) {
        // Fail-safe: restore EC auto fan control only if we actually set manual duty.
        if (fEverSetDuty) {
            UInt32 dummy = 0;
            callWMBBInt(0x69, 0x0F, &dummy);
            fEverSetDuty = false;
        }
        fAcpiDev->release();
        fAcpiDev = nullptr;
    }
    if (fWorkLoop) {
        fWorkLoop->release();
        fWorkLoop = nullptr;
    }

    IOLog("ClevoFanProbe: stopped\n");
    IOService::stop(provider);
}

IOReturn ClevoFanProbe::callWMBB(UInt32 methodId, UInt32 arg, OSObject** outObj) {
    if (!fAcpiDev) {
        return kIOReturnNotReady;
    }

    OSNumber* n0 = OSNumber::withNumber((UInt64)0, 32);
    OSNumber* n1 = OSNumber::withNumber((UInt64)methodId, 32);
    OSNumber* n2 = OSNumber::withNumber((UInt64)arg, 32);
    if (!n0 || !n1 || !n2) {
        if (n0) n0->release();
        if (n1) n1->release();
        if (n2) n2->release();
        return kIOReturnNoMemory;
    }

    OSObject* params[3] = { n0, n1, n2 };
    IOReturn ret = fAcpiDev->evaluateObject("WMBB", outObj, params, 3);

    n0->release();
    n1->release();
    n2->release();
    return ret;
}

IOReturn ClevoFanProbe::callWMBBInt(UInt32 methodId, UInt32 arg, UInt32* outVal) {
    OSObject* obj = nullptr;
    IOReturn ret = callWMBB(methodId, arg, &obj);
    if (ret != kIOReturnSuccess) {
        return ret;
    }
    if (!obj) {
        return kIOReturnError;
    }

    OSNumber* num = OSDynamicCast(OSNumber, obj);
    if (!num) {
        obj->release();
        return kIOReturnUnsupported;
    }

    if (outVal) {
        *outVal = num->unsigned32BitValue();
    }
    obj->release();
    return kIOReturnSuccess;
}

UInt32 ClevoFanProbe::rawTachToRpm(UInt16 raw) {
    if (raw == 0 || raw == 0xFFFF) {
        return 0;
    }
    return 2156220U / (UInt32)raw;
}

IOReturn ClevoFanProbe::poll0C() {
    OSObject* devtObj = nullptr;
    IOReturn ret = callWMBB(0x0C, 0, &devtObj);
    if (ret == kIOReturnSuccess && devtObj) {
        OSData* data = OSDynamicCast(OSData, devtObj);
        if (data && data->getLength() >= 0x1A) {
            const UInt8* b = reinterpret_cast<const UInt8*>(data->getBytesNoCopy());
            UInt16 rawFan1 = static_cast<UInt16>((b[0x02] << 8) | b[0x03]);
            UInt16 rawFan2 = static_cast<UInt16>((b[0x04] << 8) | b[0x05]);
            UInt16 rawFan3 = static_cast<UInt16>((b[0x06] << 8) | b[0x07]);

            setProperty("DEVT_Fan1Raw", (UInt64)rawFan1, 32);
            setProperty("DEVT_Fan2Raw", (UInt64)rawFan2, 32);
            setProperty("DEVT_Fan3Raw", (UInt64)rawFan3, 32);
            setProperty("DEVT_Fan1RPM", (UInt64)rawTachToRpm(rawFan1), 32);
            setProperty("DEVT_Fan2RPM", (UInt64)rawTachToRpm(rawFan2), 32);
            setProperty("DEVT_Fan3RPM", (UInt64)rawTachToRpm(rawFan3), 32);
            setProperty("DEVT_Fan1Duty", (UInt64)b[0x13], 32);
            setProperty("DEVT_Fan2Duty", (UInt64)b[0x10], 32);
            setProperty("DEVT_Fan1Temp", (UInt64)b[0x15], 32);
            setProperty("DEVT_Fan2Temp", (UInt64)b[0x12], 32);
            setProperty("DEVT_RawHeader", data);
        }
        devtObj->release();
    } else if (devtObj) {
        devtObj->release();
    }
    return ret;
}

IOReturn ClevoFanProbe::poll64() {
    UInt32 v64 = 0;
    IOReturn ret = callWMBBInt(0x64, 0, &v64);
    if (ret == kIOReturnSuccess) {
        setProperty("WMBB_0x64_Raw", (UInt64)v64, 32);
        setProperty("CPU_DutyRaw", (UInt64)(v64 & 0xFF), 32);
        setProperty("CPU_Temp2", (UInt64)((v64 >> 8) & 0xFF), 32);
        setProperty("CPU_Temp1", (UInt64)((v64 >> 16) & 0xFF), 32);
    }
    return ret;
}

IOReturn ClevoFanProbe::poll6E() {
    UInt32 v6E = 0;
    IOReturn ret = callWMBBInt(0x6E, 0, &v6E);
    if (ret == kIOReturnSuccess) {
        setProperty("WMBB_0x6E_Raw", (UInt64)v6E, 32);
        setProperty("GPU_DutyRaw", (UInt64)(v6E & 0xFF), 32);
        setProperty("GPU_Temp2", (UInt64)((v6E >> 8) & 0xFF), 32);
        setProperty("GPU_Temp1", (UInt64)((v6E >> 16) & 0xFF), 32);
    }
    return ret;
}

IOReturn ClevoFanProbe::poll63() {
    UInt32 v63 = 0;
    IOReturn ret = callWMBBInt(0x63, 0, &v63);
    if (ret == kIOReturnSuccess) {
        setProperty("WMBB_0x63_Raw", (UInt64)v63, 32);
    }
    return ret;
}

IOReturn ClevoFanProbe::pollByOpcode(UInt32 opcode) {
    UInt64 t0 = nowUS();
    IOReturn ret = kIOReturnUnsupported;
    const char* name = "unknown";

    switch (opcode) {
        case 0x0C: name = "probe_0x0C"; ret = poll0C(); break;
        case 0x64: name = "probe_0x64"; ret = poll64(); break;
        case 0x6E: name = "probe_0x6E"; ret = poll6E(); break;
        case 0x63: name = "probe_0x63"; ret = poll63(); break;
        default: break;
    }

    recordOp(name, ret, nowUS() - t0);
    return ret;
}

void ClevoFanProbe::pollSensors() {
    if (fPollMask == 0) {
        return;
    }
    UInt64 t0 = nowUS();
    IOReturn lastRet = kIOReturnSuccess;
    if (fPollMask & kPollBit0C) {
        IOReturn r = poll0C();
        if (r != kIOReturnSuccess) lastRet = r;
    }
    if (fPollMask & kPollBit64) {
        IOReturn r = poll64();
        if (r != kIOReturnSuccess) lastRet = r;
    }
    if (fPollMask & kPollBit6E) {
        IOReturn r = poll6E();
        if (r != kIOReturnSuccess) lastRet = r;
    }
    if (fPollMask & kPollBit63) {
        IOReturn r = poll63();
        if (r != kIOReturnSuccess) lastRet = r;
    }
    recordOp("poll", lastRet, nowUS() - t0);
}

void ClevoFanProbe::updateTimerState() {
    if (!fTimer) {
        return;
    }
    fTimer->cancelTimeout();
    if (fPollIntervalMS > 0 && fPollMask != 0) {
        fTimer->setTimeoutMS(fPollIntervalMS);
    }
}

IOReturn ClevoFanProbe::handleGateRequest(GateRequest* req) {
    if (!req) {
        return kIOReturnBadArgument;
    }

    switch (req->op) {
        case GateOp::ProbeOnce:
            return pollByOpcode(req->arg);

        case GateOp::PollNow:
            pollSensors();
            return kIOReturnSuccess;

        case GateOp::SetPollMask:
            fPollMask = req->arg & kPollMaskAll;
            setProperty("PollMask", (UInt64)fPollMask, 32);
            updateTimerState();
            return kIOReturnSuccess;

        case GateOp::SetPollInterval: {
            UInt32 ms = req->arg;
            if (ms > 0) {
                if (ms < kMinPollIntervalMS) ms = kMinPollIntervalMS;
                if (ms > kMaxPollIntervalMS) ms = kMaxPollIntervalMS;
            }
            fPollIntervalMS = ms;
            setProperty("PollIntervalMS", (UInt64)fPollIntervalMS, 32);
            updateTimerState();
            return kIOReturnSuccess;
        }

        case GateOp::SetAuto: {
            UInt32 mask = req->arg & 0x0F;
            if (mask == 0) {
                mask = 0x0F;
            }
            UInt32 out = 0;
            UInt64 t0 = nowUS();
            IOReturn ret = callWMBBInt(0x69, mask, &out);
            recordOp("set_auto_0x69", ret, nowUS() - t0);
            if (ret == kIOReturnSuccess) {
                fEverSetDuty = false;
                setProperty("FanControlMode", "Auto");
            }
            return ret;
        }

        case GateOp::SetDuty: {
            UInt32 packed = req->arg;
            UInt32 out = 0;
            UInt64 t0 = nowUS();
            IOReturn ret = callWMBBInt(0x68, packed, &out);
            recordOp("set_duty_0x68", ret, nowUS() - t0);
            if (ret == kIOReturnSuccess) {
                fEverSetDuty = true;
                setProperty("FanControlMode", "Manual");
                setProperty("LastSetDuty", (UInt64)packed, 32);
            }
            return ret;
        }
    }

    return kIOReturnUnsupported;
}

IOReturn ClevoFanProbe::gateAction(OSObject* owner, void* arg0, void* arg1, void* arg2, void* arg3) {
    (void)arg1;
    (void)arg2;
    (void)arg3;
    auto* self = OSDynamicCast(ClevoFanProbe, owner);
    if (!self) {
        return kIOReturnInternalError;
    }
    return self->handleGateRequest(reinterpret_cast<GateRequest*>(arg0));
}

void ClevoFanProbe::timerFired(OSObject* owner, IOTimerEventSource* sender) {
    (void)sender;
    auto* self = OSDynamicCast(ClevoFanProbe, owner);
    if (!self) {
        return;
    }
    if (self->fPollIntervalMS > 0 && self->fPollMask != 0) {
        self->pollSensors();
        if (self->fTimer && self->fPollIntervalMS > 0 && self->fPollMask != 0) {
            self->fTimer->setTimeoutMS(self->fPollIntervalMS);
        }
    }
}

IOReturn ClevoFanProbe::setProperties(OSObject* properties) {
    auto* dict = OSDynamicCast(OSDictionary, properties);
    if (!dict || !fGate) {
        return kIOReturnBadArgument;
    }

    IOReturn ret = kIOReturnUnsupported;
    bool handled = false;

    auto dispatch = [&](GateOp op, UInt32 arg) {
        GateRequest req{ op, arg };
        ret = fGate->runAction(&ClevoFanProbe::gateAction, &req);
        handled = true;
    };

    if (auto* num = OSDynamicCast(OSNumber, dict->getObject("PollMask"))) {
        dispatch(GateOp::SetPollMask, num->unsigned32BitValue());
    }
    if (auto* num = OSDynamicCast(OSNumber, dict->getObject("PollIntervalMS"))) {
        dispatch(GateOp::SetPollInterval, num->unsigned32BitValue());
    }
    if (auto* num = OSDynamicCast(OSNumber, dict->getObject("ProbeOnce"))) {
        dispatch(GateOp::ProbeOnce, num->unsigned32BitValue());
    }
    if (auto* num = OSDynamicCast(OSNumber, dict->getObject("PollNow"))) {
        if (num->unsigned32BitValue() != 0) {
            dispatch(GateOp::PollNow, 1);
        }
    }
    if (auto* num = OSDynamicCast(OSNumber, dict->getObject("SetAuto"))) {
        dispatch(GateOp::SetAuto, num->unsigned32BitValue());
    }
    if (auto* num = OSDynamicCast(OSNumber, dict->getObject("SetDuty"))) {
        dispatch(GateOp::SetDuty, num->unsigned32BitValue());
    }

    return handled ? ret : kIOReturnUnsupported;
}

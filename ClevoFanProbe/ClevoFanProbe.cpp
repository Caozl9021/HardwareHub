#include <IOKit/IOService.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOTimerEventSource.h>
#include <IOKit/IOWorkLoop.h>
#include <IOKit/acpi/IOACPIPlatformDevice.h>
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

class ClevoFanProbe : public IOService {
    OSDeclareDefaultStructors(ClevoFanProbe)

public:
    IOService* probe(IOService* provider, SInt32* score) override;
    bool start(IOService* provider) override;
    void stop(IOService* provider) override;
    IOReturn setProperties(OSObject* properties) override;

private:
    IOACPIPlatformDevice* fAcpiDev = nullptr;
    IOWorkLoop* fWorkLoop = nullptr;
    IOTimerEventSource* fTimer = nullptr;

    IOReturn callWMBB(UInt32 methodId, UInt32 arg, OSObject** outObj);
    IOReturn callWMBBInt(UInt32 methodId, UInt32 arg, UInt32* outVal);
    void pollSensors();
    static void timerFired(OSObject* owner, IOTimerEventSource* sender);
    static UInt32 rawTachToRpm(UInt16 raw);
};

OSDefineMetaClassAndStructors(ClevoFanProbe, IOService)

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

    IOLog("ClevoFanProbe: started on %s\n", fAcpiDev->getName());

    pollSensors();

    fWorkLoop = getWorkLoop();
    if (fWorkLoop) {
        fWorkLoop->retain();
        fTimer = IOTimerEventSource::timerEventSource(this, &ClevoFanProbe::timerFired);
        if (fTimer) {
            if (fWorkLoop->addEventSource(fTimer) == kIOReturnSuccess) {
                fTimer->setTimeoutMS(2000);
            } else {
                fTimer->release();
                fTimer = nullptr;
            }
        }
    }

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
    if (fAcpiDev) {
        // Fail-safe: restore EC auto fan control on unload/shutdown.
        UInt32 dummy = 0;
        callWMBBInt(0x69, 0x0F, &dummy);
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

void ClevoFanProbe::pollSensors() {
    // 1. Read WMBB(0, 0x0C, 0) -> DEVT 256-byte buffer
    OSObject* devtObj = nullptr;
    if (callWMBB(0x0C, 0, &devtObj) == kIOReturnSuccess && devtObj) {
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
    }

    // 2. Read WMBB(0, 0x64, 0) -> Fan 1 (CPU) telemetry
    UInt32 v64 = 0;
    if (callWMBBInt(0x64, 0, &v64) == kIOReturnSuccess) {
        setProperty("WMBB_0x64_Raw", (UInt64)v64, 32);
        setProperty("CPU_DutyRaw", (UInt64)(v64 & 0xFF), 32);
        setProperty("CPU_Temp2", (UInt64)((v64 >> 8) & 0xFF), 32);
        setProperty("CPU_Temp1", (UInt64)((v64 >> 16) & 0xFF), 32);
    }

    // 3. Read WMBB(0, 0x6E, 0) -> Fan 2 (GPU) telemetry
    UInt32 v6E = 0;
    if (callWMBBInt(0x6E, 0, &v6E) == kIOReturnSuccess) {
        setProperty("WMBB_0x6E_Raw", (UInt64)v6E, 32);
        setProperty("GPU_DutyRaw", (UInt64)(v6E & 0xFF), 32);
        setProperty("GPU_Temp2", (UInt64)((v6E >> 8) & 0xFF), 32);
        setProperty("GPU_Temp1", (UInt64)((v6E >> 16) & 0xFF), 32);
    }

    // 4. Read WMBB(0, 0x63, 0) -> Fan 3 telemetry
    UInt32 v63 = 0;
    if (callWMBBInt(0x63, 0, &v63) == kIOReturnSuccess) {
        setProperty("WMBB_0x63_Raw", (UInt64)v63, 32);
    }
}

void ClevoFanProbe::timerFired(OSObject* owner, IOTimerEventSource* sender) {
    (void)sender;
    auto* self = OSDynamicCast(ClevoFanProbe, owner);
    if (!self) {
        return;
    }
    self->pollSensors();
    if (self->fTimer) {
        self->fTimer->setTimeoutMS(2000);
    }
}

IOReturn ClevoFanProbe::setProperties(OSObject* properties) {
    auto* dict = OSDynamicCast(OSDictionary, properties);
    if (!dict) {
        return kIOReturnBadArgument;
    }

    if (auto* autoNum = OSDynamicCast(OSNumber, dict->getObject("SetAuto"))) {
        UInt32 mask = autoNum->unsigned32BitValue() & 0x0F;
        if (mask == 0) {
            mask = 0x0F;
        }
        UInt32 out = 0;
        IOReturn ret = callWMBBInt(0x69, mask, &out);
        if (ret == kIOReturnSuccess) {
            setProperty("FanControlMode", "Auto");
            pollSensors();
        }
        return ret;
    }

    if (auto* dutyNum = OSDynamicCast(OSNumber, dict->getObject("SetDuty"))) {
        UInt32 packed = dutyNum->unsigned32BitValue();
        UInt32 out = 0;
        IOReturn ret = callWMBBInt(0x68, packed, &out);
        if (ret == kIOReturnSuccess) {
            setProperty("FanControlMode", "Manual");
            setProperty("LastSetDuty", (UInt64)packed, 32);
            pollSensors();
        }
        return ret;
    }

    return kIOReturnUnsupported;
}

#include "include/mfp_usb.h"

#include <stdlib.h>
#include <string.h>
#include <sys/time.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/usb/IOUSBLib.h>
#include <CoreFoundation/CoreFoundation.h>

#define SAMSUNG_VENDOR_ID 0x04E8

#define USB_CLASS_IMAGING         0x06
#define USB_CLASS_PRINTER         0x07
#define USB_CLASS_VENDOR_SPECIFIC 0xFF

typedef struct {
    uint16_t vid;
    uint16_t pid;
} mfp_usb_id;

// Supported Samsung MFP USB IDs using the xerox_mfp protocol (from SANE xerox_mfp.conf).
static const mfp_usb_id kSupportedIDs[] = {
    { SAMSUNG_VENDOR_ID, 0x3461 }, // Samsung M267x / M287x Series
    { SAMSUNG_VENDOR_ID, 0x3460 }, // Samsung M337x / M387x / M407x Series
    { SAMSUNG_VENDOR_ID, 0x3468 }, // Samsung C460 Series
    { SAMSUNG_VENDOR_ID, 0x3469 }, // Samsung M2070 Series
    { SAMSUNG_VENDOR_ID, 0x347E }, // Samsung C480W Series
};

struct mfp_usb_handle {
    IOUSBDeviceInterface942    **device;
    IOUSBInterfaceInterface942 **interface;
    io_service_t                 service;
    uint8_t                      out_pipe;
    uint8_t                      in_pipe;
    int                          device_opened;
    int32_t                      last_error;
};

static double mfp_now_ms(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return tv.tv_sec * 1000.0 + tv.tv_usec / 1000.0;
}

static void mfp_cf_string(CFTypeRef ref, char *out, size_t size) {
    out[0] = 0;
    if (ref && CFGetTypeID(ref) == CFStringGetTypeID()) {
        CFStringGetCString((CFStringRef)ref, out, (CFIndex)size, kCFStringEncodingUTF8);
    }
}

static uint32_t mfp_cf_number(CFTypeRef ref) {
    uint32_t v = 0;
    if (ref && CFGetTypeID(ref) == CFNumberGetTypeID()) {
        CFNumberGetValue((CFNumberRef)ref, kCFNumberSInt32Type, &v);
    }
    return v;
}

static int is_supported_usb_id(uint16_t vid, uint16_t pid) {
    size_t n = sizeof(kSupportedIDs) / sizeof(kSupportedIDs[0]);
    for (size_t i = 0; i < n; i++) {
        if (kSupportedIDs[i].vid == vid && kSupportedIDs[i].pid == pid) {
            return 1;
        }
    }
    return 0;
}

static io_iterator_t mfp_usb_device_iterator(void) {
    CFMutableDictionaryRef match = IOServiceMatching(kIOUSBDeviceClassName);
    if (!match) return 0;
    io_iterator_t iter = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, match, &iter) != KERN_SUCCESS) return 0;
    return iter;
}

static void read_vid_pid(io_service_t service, uint16_t *vid, uint16_t *pid) {
    CFTypeRef vref = IORegistryEntryCreateCFProperty(service, CFSTR(kUSBVendorID), NULL, 0);
    CFTypeRef pref = IORegistryEntryCreateCFProperty(service, CFSTR(kUSBProductID), NULL, 0);
    *vid = (uint16_t)mfp_cf_number(vref);
    *pid = (uint16_t)mfp_cf_number(pref);
    if (vref) CFRelease(vref);
    if (pref) CFRelease(pref);
}

static IOUSBDeviceInterface942 **mfp_device_interface(io_service_t service) {
    IOCFPlugInInterface **plugin = NULL;
    SInt32 score = 0;
    if (IOCreatePlugInInterfaceForService(service, kIOUSBDeviceUserClientTypeID,
                                          kIOCFPlugInInterfaceID, &plugin, &score) != KERN_SUCCESS
        || !plugin) {
        return NULL;
    }
    IOUSBDeviceInterface942 **dev = NULL;
    (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID942), (LPVOID *)&dev);
    (*plugin)->Release(plugin);
    return dev;
}

static IOUSBInterfaceInterface942 **mfp_interface_interface(io_service_t service) {
    IOCFPlugInInterface **plugin = NULL;
    SInt32 score = 0;
    if (IOCreatePlugInInterfaceForService(service, kIOUSBInterfaceUserClientTypeID,
                                          kIOCFPlugInInterfaceID, &plugin, &score) != KERN_SUCCESS
        || !plugin) {
        return NULL;
    }
    IOUSBInterfaceInterface942 **itf = NULL;
    (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIOUSBInterfaceInterfaceID942), (LPVOID *)&itf);
    (*plugin)->Release(plugin);
    return itf;
}

static int is_scanner_interface_class(uint8_t cls) {
    if (cls == USB_CLASS_PRINTER) return 0;
    return cls == USB_CLASS_VENDOR_SPECIFIC || cls == USB_CLASS_IMAGING;
}

int mfp_usb_enumerate(mfp_usb_device_info *out, int max) {
    if (!out || max <= 0) return -1;
    io_iterator_t iter = mfp_usb_device_iterator();
    if (!iter) return 0;

    int count = 0;
    io_service_t service;
    while ((service = IOIteratorNext(iter)) && count < max) {
        uint16_t vid = 0, pid = 0;
        read_vid_pid(service, &vid, &pid);
        if (!is_supported_usb_id(vid, pid)) {
            IOObjectRelease(service);
            continue;
        }

        mfp_usb_device_info info;
        memset(&info, 0, sizeof(info));
        info.vendor_id = vid;
        info.product_id = pid;

        CFTypeRef ref = IORegistryEntryCreateCFProperty(service, CFSTR("locationID"), NULL, 0);
        info.location_id = mfp_cf_number(ref);
        if (ref) CFRelease(ref);

        ref = IORegistryEntryCreateCFProperty(service, CFSTR("USB Product Name"), NULL, 0);
        mfp_cf_string(ref, info.product, sizeof(info.product));
        if (ref) CFRelease(ref);

        ref = IORegistryEntryCreateCFProperty(service, CFSTR("USB Serial Number"), NULL, 0);
        mfp_cf_string(ref, info.serial, sizeof(info.serial));
        if (ref) CFRelease(ref);

        io_iterator_t child_iter = 0;
        if (IORegistryEntryGetChildIterator(service, kIOServicePlane, &child_iter) == KERN_SUCCESS) {
            io_service_t child;
            while ((child = IOIteratorNext(child_iter))) {
                CFTypeRef c = IORegistryEntryCreateCFProperty(child, CFSTR("bInterfaceClass"), NULL, 0);
                CFTypeRef n = IORegistryEntryCreateCFProperty(child, CFSTR("bInterfaceNumber"), NULL, 0);
                uint8_t cls = (uint8_t)mfp_cf_number(c);
                if (!info.has_scanner_interface && is_scanner_interface_class(cls)) {
                    info.has_scanner_interface = 1;
                    info.interface_number = (uint8_t)mfp_cf_number(n);
                }
                if (c) CFRelease(c);
                if (n) CFRelease(n);
                IOObjectRelease(child);
            }
            IOObjectRelease(child_iter);
        }

        // If the device is vendor-specific at device level and macOS left it unconfigured,
        // still expose it so open() can configure and claim its bulk interface.
        if (!info.has_scanner_interface) {
            CFTypeRef dcls = IORegistryEntryCreateCFProperty(service, CFSTR("bDeviceClass"), NULL, 0);
            if (is_scanner_interface_class((uint8_t)mfp_cf_number(dcls))) {
                info.has_scanner_interface = 1;
                info.interface_number = 0;
            }
            if (dcls) CFRelease(dcls);
        }

        if (info.has_scanner_interface) {
            out[count++] = info;
        }
        IOObjectRelease(service);
    }
    IOObjectRelease(iter);
    return count;
}

mfp_usb_handle *mfp_usb_open(uint32_t location_id, int32_t *err) {
    if (err) *err = 0;
    io_iterator_t iter = mfp_usb_device_iterator();
    if (!iter) return NULL;

    io_service_t service, found = 0;
    while ((service = IOIteratorNext(iter))) {
        uint16_t vid = 0, pid = 0;
        read_vid_pid(service, &vid, &pid);
        if (!is_supported_usb_id(vid, pid)) {
            IOObjectRelease(service);
            continue;
        }
        CFTypeRef ref = IORegistryEntryCreateCFProperty(service, CFSTR("locationID"), NULL, 0);
        uint32_t loc = mfp_cf_number(ref);
        if (ref) CFRelease(ref);
        if (loc == location_id) { found = service; break; }
        IOObjectRelease(service);
    }
    IOObjectRelease(iter);
    if (!found) return NULL;

    IOUSBDeviceInterface942 **dev = mfp_device_interface(found);
    if (!dev) { IOObjectRelease(found); return NULL; }

    int device_opened = ((*dev)->USBDeviceOpen(dev) == kIOReturnSuccess);
    if (!device_opened) {
        device_opened = ((*dev)->USBDeviceOpenSeize(dev) == kIOReturnSuccess);
    }

    if (device_opened) {
        UInt8 cfg = 0;
        if ((*dev)->GetConfiguration(dev, &cfg) == kIOReturnSuccess && cfg == 0) {
            (*dev)->SetConfiguration(dev, 1);
        }
    }

    IOUSBFindInterfaceRequest req = {
        kIOUSBFindInterfaceDontCare, kIOUSBFindInterfaceDontCare,
        kIOUSBFindInterfaceDontCare, kIOUSBFindInterfaceDontCare
    };
    io_iterator_t itf_iter = 0;
    if ((*dev)->CreateInterfaceIterator(dev, &req, &itf_iter) != kIOReturnSuccess) {
        if (device_opened) (*dev)->USBDeviceClose(dev);
        (*dev)->Release(dev);
        IOObjectRelease(found);
        return NULL;
    }

    IOUSBInterfaceInterface942 **chosen = NULL;
    uint8_t out_pipe = 0, in_pipe = 0;
    io_service_t itf_service;
    while ((itf_service = IOIteratorNext(itf_iter))) {
        IOUSBInterfaceInterface942 **itf = mfp_interface_interface(itf_service);
        IOObjectRelease(itf_service);
        if (!itf) continue;

        UInt8 cls = 0;
        (*itf)->GetInterfaceClass(itf, &cls);
        if (!is_scanner_interface_class(cls)) {
            (*itf)->Release(itf);
            continue;
        }

        IOReturn open_result = (*itf)->USBInterfaceOpen(itf);
        if (open_result == kIOReturnExclusiveAccess) {
            // Reclaim from stale handles or legacy Samsung ICA processes on Tahoe.
            open_result = (*itf)->USBInterfaceOpenSeize(itf);
        }
        if (open_result != kIOReturnSuccess) {
            if (err) *err = open_result;
            (*itf)->Release(itf);
            continue;
        }

        UInt8 endpoints = 0;
        (*itf)->GetNumEndpoints(itf, &endpoints);
        uint8_t o = 0, i = 0;
        for (UInt8 pipe = 1; pipe <= endpoints; pipe++) {
            UInt8 dir = 0, num = 0, type = 0, interval = 0;
            UInt16 max_packet = 0;
            if ((*itf)->GetPipeProperties(itf, pipe, &dir, &num, &type, &max_packet, &interval)
                != kIOReturnSuccess) continue;
            if ((type & 0x03) != kUSBBulk) continue;
            if (dir == kUSBOut && !o) o = pipe;
            if (dir == kUSBIn && !i) i = pipe;
        }
        if (o && i) {
            chosen = itf; out_pipe = o; in_pipe = i;
            break;
        }
        (*itf)->USBInterfaceClose(itf);
        (*itf)->Release(itf);
    }
    IOObjectRelease(itf_iter);

    if (!chosen) {
        if (device_opened) (*dev)->USBDeviceClose(dev);
        (*dev)->Release(dev);
        IOObjectRelease(found);
        return NULL;
    }
    if (err) *err = 0;

    (*chosen)->ResetPipe(chosen, out_pipe);
    (*chosen)->ResetPipe(chosen, in_pipe);

    mfp_usb_handle *h = calloc(1, sizeof(mfp_usb_handle));
    h->device_opened = device_opened;
    h->device = dev;
    h->interface = chosen;
    h->service = found;
    h->out_pipe = out_pipe;
    h->in_pipe = in_pipe;
    return h;
}

void mfp_usb_close(mfp_usb_handle *h) {
    if (!h) return;
    if (h->interface) {
        (*h->interface)->USBInterfaceClose(h->interface);
        (*h->interface)->Release(h->interface);
    }
    if (h->device) {
        if (h->device_opened) (*h->device)->USBDeviceClose(h->device);
        (*h->device)->Release(h->device);
    }
    if (h->service) IOObjectRelease(h->service);
    free(h);
}

int mfp_usb_write(mfp_usb_handle *h, const void *buf, uint32_t len, uint32_t timeout_ms) {
    if (!h || !h->interface) return -1;
    IOReturn r = (*h->interface)->WritePipeTO(h->interface, h->out_pipe, (void *)buf, len,
                                              timeout_ms, timeout_ms * 2);
    h->last_error = r;
    return r == kIOReturnSuccess ? (int)len : -1;
}

int mfp_usb_read(mfp_usb_handle *h, void *buf, uint32_t len, uint32_t timeout_ms) {
    if (!h || !h->interface) return -1;
    UInt32 n = len;
    IOReturn r = (*h->interface)->ReadPipeTO(h->interface, h->in_pipe, buf, &n,
                                             timeout_ms, timeout_ms * 2);
    h->last_error = r;
    if (r == kIOReturnSuccess) return (int)n;
    if (r == kIOReturnTimeout || r == kIOUSBTransactionTimeout) return 0;
    return -1;
}

long mfp_usb_drain(mfp_usb_handle *h, uint32_t ms) {
    if (!h || !h->interface) return 0;
    enum { CHUNK = 65536, QUIET_READS = 3 };
    char *buf = malloc(CHUNK);
    if (!buf) return 0;
    double deadline = mfp_now_ms() + ms;
    long total = 0;
    int quiet = 0;

    while (mfp_now_ms() < deadline) {
        UInt32 n = CHUNK;
        IOReturn r = (*h->interface)->ReadPipeTO(h->interface, h->in_pipe, buf, &n, 100, 200);
        if (r != kIOReturnSuccess) break;
        if (n == 0) {
            if (++quiet >= QUIET_READS) break;
            continue;
        }
        quiet = 0;
        total += n;
    }
    free(buf);
    (*h->interface)->ClearPipeStallBothEnds(h->interface, h->in_pipe);
    (*h->interface)->ClearPipeStallBothEnds(h->interface, h->out_pipe);
    return total;
}

int mfp_usb_reset_pipes(mfp_usb_handle *h) {
    if (!h || !h->interface) return -1;
    IOReturn a = (*h->interface)->ResetPipe(h->interface, h->out_pipe);
    IOReturn b = (*h->interface)->ResetPipe(h->interface, h->in_pipe);
    return (a == kIOReturnSuccess && b == kIOReturnSuccess) ? 0 : -1;
}

int32_t mfp_usb_last_error(mfp_usb_handle *h) {
    return h ? h->last_error : 0;
}

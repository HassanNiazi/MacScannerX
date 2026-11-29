// Raw USB bulk transport for Samsung / Xerox MFP scanners (xerox_mfp protocol).
//
// Older Samsung MFPs such as the M267x / M287x series (VID 0x04E8, PID 0x3461)
// expose a vendor-specific USB interface (class 0xFF) with bulk IN/OUT pipes
// speaking the xerox_mfp command/data protocol. On macOS 14–26 (Tahoe) and
// Apple Silicon, legacy Samsung ICA drivers are absent or broken; this layer
// drives the scanner interface directly via IOKit IOUSBLib.

#ifndef MFP_USB_H
#define MFP_USB_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MFP_USB_MAX_DEVICES 16

typedef struct {
    uint16_t vendor_id;
    uint16_t product_id;
    uint32_t location_id;      // stable per physical port; used as the open key
    char     product[128];
    char     serial[64];
    uint8_t  interface_number;
    uint8_t  has_scanner_interface;
} mfp_usb_device_info;

typedef struct mfp_usb_handle mfp_usb_handle;

/// Fills `out` with attached Samsung/Xerox MFP devices exposing a scanner
/// bulk interface. Returns the count written, or -1 on invalid arguments.
int mfp_usb_enumerate(mfp_usb_device_info *out, int max);

/// Opens the device at `location_id` and claims its scanner bulk interface.
/// Returns NULL on failure; `err` receives the IOReturn when non-NULL.
mfp_usb_handle *mfp_usb_open(uint32_t location_id, int32_t *err);

void mfp_usb_close(mfp_usb_handle *h);

/// Writes `len` bytes to the bulk OUT pipe. Returns bytes written, or -1.
int mfp_usb_write(mfp_usb_handle *h, const void *buf, uint32_t len, uint32_t timeout_ms);

/// Reads up to `len` bytes from the bulk IN pipe.
/// Returns bytes read (> 0), 0 on timeout/ZLP, or -1 on transfer error.
int mfp_usb_read(mfp_usb_handle *h, void *buf, uint32_t len, uint32_t timeout_ms);

/// Drains any stale bytes left on the bulk IN pipe and clears pipe stalls.
long mfp_usb_drain(mfp_usb_handle *h, uint32_t ms);

/// Resets endpoint data toggles on both bulk pipes. Returns 0 on success.
int mfp_usb_reset_pipes(mfp_usb_handle *h);

/// Last IOReturn observed on this handle.
int32_t mfp_usb_last_error(mfp_usb_handle *h);

#ifdef __cplusplus
}
#endif

#endif /* MFP_USB_H */

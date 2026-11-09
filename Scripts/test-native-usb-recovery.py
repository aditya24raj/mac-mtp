#!/usr/bin/env python3
"""Exercise the patched upstream C functions with deterministic USB failures.

Uses the checksum-pinned cached release tarballs; no phone or installed app is
needed. Unlike a source-text assertion, this runs the actual recovery/close and
control-transfer functions with mock transport calls that record side effects.
"""
from pathlib import Path
import subprocess
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parent.parent
CACHE = ROOT / '.build/native-deps/tarballs'


def function(source, signature):
    start = source.index(signature)
    brace = source.index('{', start)
    depth = 1
    end = brace + 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end]


def run(code, directory, name):
    path = directory / (name + '.c')
    path.write_text(code)
    binary = directory / name
    subprocess.run(['xcrun', 'clang', '-Wall', '-Werror', '-Wno-unused-variable',
                    '-Wno-unused-function', '-fsanitize=address,undefined',
                    str(path), '-o', str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
    print('PASS:', name)


with tempfile.TemporaryDirectory(prefix='macmtp-usb-regression-') as temp:
    directory = Path(temp)
    for name, archive, patches in [
        ('libmtp-1.1.23', 'libmtp-1.1.23.tar.gz', 'patches'),
        ('libusb-1.0.30', 'libusb-1.0.30.tar.bz2', 'libusb-patches'),
    ]:
        with tarfile.open(CACHE / archive) as tar:
            tar.extractall(directory, filter='data')
        for patch in sorted((ROOT / 'Vendor' / patches).glob('*.patch')):
            subprocess.run(['patch', '-s', '-p1', '--forward', '-d', str(directory / name)],
                           stdin=patch.open(), check=True)

    source = (directory / 'libmtp-1.1.23/src/libusb1-glue.c').read_text()
    close = function(source, 'static void close_usb(PTP_USB* ptp_usb)\n{')
    configure = function(source, 'LIBMTP_error_number_t configure_usb_device(')
    run(r'''
#include <assert.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#define LIBUSB_SUCCESS 0
#define LIBMTP_ERROR_NONE 0
#define LIBMTP_ERROR_CONNECTING 1
#define LIBMTP_ERROR_NO_DEVICE_ATTACHED 2
#define LIBMTP_ERROR_MEMORY_ALLOCATION 3
#define PTP_ERROR_IO 0xffff
#define PTP_RC_OK 0x2001
#define PTP_RC_SessionAlreadyOpened 0x201e
#define PTP_RC_InvalidTransactionID 0x2004
#define USB_START_TIMEOUT 5000
#define LIBMTP_ERROR(...) ((void)0)
#define FLAG_NO_RELEASE_INTERFACE(p) 0
#define FLAG_FORCE_RESET_ON_CLOSE(p) 1
#define FLAG_ALWAYS_PROBE_DESCRIPTOR(p) 0
static int resets, closes, releases, stalls, opens, logs, frees;
static uint16_t response;
#define os_log_create(a,b) 0
typedef int os_log_t;
#define os_release(l) ((void)(l))
#define os_log_info(...) (++logs)
#define os_log_error(...) (++logs)
typedef int LIBMTP_error_number_t;
typedef struct { struct { uint16_t vendor_id, product_id; } device_entry;
                 uint32_t bus_location; uint8_t devnum; } LIBMTP_raw_device_t;
typedef struct { int transaction_id; } PTPParams;
typedef struct { LIBMTP_raw_device_t rawdevice; void *handle;
                 uint8_t config, interface, altsetting, inep, outep, intep;
                 uint16_t inep_maxpacket, outep_maxpacket, bcdusb; } PTP_USB;
typedef int libusb_device;
struct libusb_device_descriptor { uint16_t idVendor, idProduct, bcdUSB; };
static libusb_device fake_device;
static libusb_device *device_list[] = { &fake_device };
static void *libmtp_libusb_context;
static int init_usb(void) { return 0; }
static ssize_t libusb_get_device_list(void *c, libusb_device ***d) { *d=device_list; return 1; }
static int libusb_get_bus_number(libusb_device *d) { return 3; }
static int libusb_get_device_address(libusb_device *d) { return 1; }
static int libusb_get_device_descriptor(libusb_device *d, struct libusb_device_descriptor *v) {
  v->idVendor=0x2717; v->idProduct=0xff40; return 0;
}
static void libusb_free_device_list(libusb_device **d, int unref) { ++frees; }
static int probe_device_descriptor(libusb_device *d, void *unused) { return 0; }
static int find_interface_and_endpoints(libusb_device *d, uint8_t *c, uint8_t *i,
 uint8_t *a, uint8_t *in, uint16_t *im, uint8_t *out, uint16_t *om, uint8_t *interrupt) { return 0; }
static int init_ptp_usb(PTPParams *p, PTP_USB *u, libusb_device *d) { u->handle=d; return 0; }
static void set_usb_device_timeout(PTP_USB *p, int t) {}
static int get_timeout(PTP_USB *p) { return 1000; }
static uint16_t ptp_opensession(PTPParams *p, int id) { ++opens; return response; }
static void clear_stall(PTP_USB *p) { ++stalls; }
static int libusb_release_interface(void *h, int i) { ++releases; return 0; }
static void libusb_close(void *h) { ++closes; }
static int libusb_reset_device(void *h) { ++resets; return 0; }
''' + close + '\n' + configure + r'''
int main(void) {
  LIBMTP_raw_device_t raw = { .device_entry={0x2717,0xff40}, .bus_location=3, .devnum=1 };
  PTPParams params = {0}; void *usb = NULL;
  response = PTP_ERROR_IO;
  assert(configure_usb_device(&raw, &params, &usb) == LIBMTP_ERROR_CONNECTING);
  assert(usb == NULL && resets == 0 && opens == 1);
  assert(releases == 1 && closes == 1 && frees == 1 && stalls == 0 && logs == 1);
  response = 0x2002; /* Generic response failure must also close its handle. */
  assert(configure_usb_device(&raw, &params, &usb) == LIBMTP_ERROR_CONNECTING);
  assert(resets == 0 && closes == 2 && releases == 2);
  response = PTP_RC_OK;
  assert(configure_usb_device(&raw, &params, &usb) == LIBMTP_ERROR_NONE);
  assert(usb != NULL && closes == 2);
  close_usb(usb); free(usb);
  assert(resets == 0 && closes == 3 && releases == 3 && stalls == 1 && logs == 2);
  return 0;
}
''', directory, 'session-recovery')

    source = (directory / 'libusb-1.0.30/libusb/os/darwin_usb.c').read_text()
    control = function(source, 'static int submit_control_transfer(')
    run(r'''
#include <assert.h>
#include <stdint.h>
#include <string.h>
#define LIBUSB_ERROR_NO_DEVICE -4
#define LIBUSB_ERROR_NOT_FOUND -5
#define LIBUSB_CONTROL_SETUP_SIZE 8
#define USBI_TRANSFER_OS_HANDLES_TIMEOUT 1
#define kIOReturnSuccess 0
#define OSSwapLittleToHostInt16(x) (x)
#define TRANSFER_CTX(x) 0
#define usbi_err(...) ((void)0)
typedef int IOReturn;
struct request { uint8_t bmRequestType, bRequest; uint16_t wValue,wIndex,wLength;
                 void *pData; unsigned completionTimeout,noDataTimeout; };
struct vtable { int (*DeviceRequestAsyncTO)(void *, struct request *, void *, void *); };
struct darwin_cached_device { struct vtable **device; };
struct device_handle { struct darwin_cached_device *dev; };
struct libusb_transfer { struct device_handle *dev_handle; unsigned char *buffer;
                        unsigned timeout; unsigned char endpoint; };
struct darwin_transfer_priv { struct request req; };
struct usbi_transfer { struct libusb_transfer transfer; struct darwin_transfer_priv priv;
                       unsigned timeout_flags; };
struct libusb_control_setup { uint8_t bmRequestType,bRequest; uint16_t wValue,wIndex,wLength; };
#define USBI_TRANSFER_TO_LIBUSB_TRANSFER(t) (&(t)->transfer)
#define DARWIN_CACHED_DEVICE(d) (d)
#define usbi_get_transfer_priv(t) (&(t)->priv)
struct interface_vtable { int (*ControlRequestAsyncTO)(void *, uint8_t, struct request *, void *, void *); };
struct darwin_interface { struct interface_vtable **interface; };
#define IOINTERFACE(i) ((i)->interface)
static int ep_to_pipeRef(struct device_handle *h, int e, uint8_t *p, void *v, struct darwin_interface **i) { return -1; }
static void darwin_async_io_callback(void) {}
static int darwin_to_libusb(int r) { return r; }
static int submitted;
static int submit(void *d, struct request *r, void *cb, void *t) { ++submitted; return 0; }
''' + control + r'''
int main(void) {
  struct darwin_cached_device device = {0};
  struct device_handle handle = { &device };
  unsigned char buffer[8] = {0};
  struct usbi_transfer transfer = { .transfer={ &handle, buffer, 1000, 0 } };
  assert(submit_control_transfer(&transfer) == LIBUSB_ERROR_NO_DEVICE);
  assert(submitted == 0);
  struct vtable table = { submit }; struct vtable *pointer = &table;
  device.device = &pointer;
  assert(submit_control_transfer(&transfer) == 0 && submitted == 1);
  device.device = NULL;
  assert(submit_control_transfer(&transfer) == LIBUSB_ERROR_NO_DEVICE && submitted == 1);
  return 0;
}
''', directory, 'disconnected-control-transfer')

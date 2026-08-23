// Measures what an MTP responder says about changes it makes itself.
//
// Unlike shim_harness.c beside it, this one needs a real phone: what it exists
// to answer is which PTP events a responder actually sends, and no stub can
// stand in for that. Nothing here is asserted, because none of it is a fact
// about this codebase — it is a fact about the device in front of you, and the
// point is to print it.
//
// The extension holds the MTP session whenever a domain is mounted, and a
// device allows one session, so quit Mac MTP before running this.
//
// Build and run (see the events section of the README for what to expect):
//
//   clang -g -O1 -Wall \
//     -I/opt/homebrew/opt/libmtp/include \
//     -I/opt/homebrew/opt/libusb/include/libusb-1.0 \
//     Native/CLibMTP/Tests/event_harness.c \
//     /opt/homebrew/opt/libmtp/lib/libmtp.a \
//     /opt/homebrew/opt/libusb/lib/libusb-1.0.a \
//     -liconv -framework IOKit -framework Security -framework CoreFoundation \
//     -o /tmp/event_harness
//   /tmp/event_harness --folder DCIM/Camera --seconds 120
//
// Options:
//   --folder PATH    Folder to watch, slash separated, relative to the first
//                    storage. Its child count is probed so that "no event" can
//                    be told apart from "nothing changed". Default: none, in
//                    which case only the storage root is listed — which is also
//                    how to reproduce a session that has *not* listed the
//                    folder being changed.
//   --seconds N      How long to listen. Default 120.
//   --probe N        Seconds between child-count probes. Default 10.
//   --selftest       Create and delete a folder in the storage root part-way
//                    through, to see whether the responder reports the
//                    initiator's own work back to it.
//
// Every announced addition is probed: the harness asks the device to describe
// the new object and walks up its parent chain, printing each step. Run without
// --folder to find out whether that works for an object in a folder this
// session has never listed, which is what a File Provider extension faces every
// time macOS restarts it while a folder stays open in Finder.

#include <libmtp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/time.h>

static double start_ms;

static double now_ms(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return tv.tv_sec * 1000.0 + tv.tv_usec / 1000.0;
}

static double elapsed(void) { return now_ms() - start_ms; }

static int event_in_flight = 0;
static int event_count = 0;

static const char *event_name(LIBMTP_event_t event) {
    switch (event) {
        case LIBMTP_EVENT_NONE: return "NONE";
        case LIBMTP_EVENT_STORE_ADDED: return "STORE_ADDED";
        case LIBMTP_EVENT_STORE_REMOVED: return "STORE_REMOVED";
        case LIBMTP_EVENT_OBJECT_ADDED: return "OBJECT_ADDED";
        case LIBMTP_EVENT_OBJECT_REMOVED: return "OBJECT_REMOVED";
        case LIBMTP_EVENT_DEVICE_PROPERTY_CHANGED: return "DEVICE_PROPERTY_CHANGED";
        default: return "UNKNOWN";
    }
}

// Handles announced as added, queued for the main loop to ask about. Resolving
// them here would mean calling libmtp from inside its own event loop.
#define PENDING_LIMIT 64
static uint32_t pending_added[PENDING_LIMIT];
static int pending_added_count = 0;

// Runs on whichever thread is inside libusb's event loop, which here is always
// the pump below.
static void event_arrived(int result, LIBMTP_event_t event, uint32_t parameter,
                          void *user_data) {
    (void)user_data;
    event_in_flight = 0;
    event_count++;
    printf("[%9.1f ms] EVENT  result=%d  %s  param=0x%08x (%u)\n",
           elapsed(), result, event_name(event), parameter, parameter);
    fflush(stdout);
    if (event == LIBMTP_EVENT_OBJECT_ADDED && pending_added_count < PENDING_LIMIT) {
        pending_added[pending_added_count++] = parameter;
    }
}

// Asks the device to describe an announced object, then walks up its parents.
//
// This is the question the provider needs answered when it is told about an
// object in a folder it has not listed: can the device name the object's
// parent chain unprompted, or does the "a folder must be listed before its
// objects are addressable" rule apply to events too? Without this the provider
// has an event it cannot attribute to any folder.
static void probe_added(LIBMTP_mtpdevice_t *device, uint32_t handle) {
    printf("[%9.1f ms]   probing added handle %u\n", elapsed(), handle);
    uint32_t current = handle;
    for (int depth = 0; depth < 8; depth++) {
        double began = elapsed();
        LIBMTP_file_t *file = LIBMTP_Get_Filemetadata(device, current);
        if (!file) {
            printf("[%9.1f ms]     depth %d: handle %u NOT DESCRIBABLE "
                   "(%.0f ms)\n", elapsed(), depth, current, elapsed() - began);
            LIBMTP_Clear_Errorstack(device);
            return;
        }
        printf("[%9.1f ms]     depth %d: handle %u name=%s parent=%u "
               "storage=0x%08x (%.0f ms)\n",
               elapsed(), depth, current,
               file->filename ? file->filename : "(null)",
               file->parent_id, file->storage_id, elapsed() - began);
        uint32_t parent = file->parent_id;
        LIBMTP_destroy_file_t(file);
        if (parent == 0 || parent == LIBMTP_FILES_AND_FOLDERS_ROOT) {
            printf("[%9.1f ms]     reached a storage root\n", elapsed());
            return;
        }
        current = parent;
    }
}

// Finds a child by name under `parent`, returning its handle or 0.
static uint32_t child_named(LIBMTP_mtpdevice_t *device, uint32_t storage,
                            uint32_t parent, const char *name) {
    LIBMTP_file_t *files = LIBMTP_Get_Files_And_Folders(device, storage, parent);
    uint32_t found = 0;
    while (files) {
        LIBMTP_file_t *next = files->next;
        if (!found && files->filename && strcmp(files->filename, name) == 0) {
            found = files->item_id;
        }
        LIBMTP_destroy_file_t(files);
        files = next;
    }
    return found;
}

// Walks a slash-separated path down from the storage root.
static uint32_t resolve_folder(LIBMTP_mtpdevice_t *device, uint32_t storage,
                               const char *path) {
    char *copy = strdup(path);
    if (!copy) return 0;
    uint32_t handle = LIBMTP_FILES_AND_FOLDERS_ROOT;
    for (char *component = strtok(copy, "/"); component;
         component = strtok(NULL, "/")) {
        handle = child_named(device, storage, handle, component);
        if (handle == 0) break;
    }
    free(copy);
    return handle;
}

static void dump_errors(LIBMTP_mtpdevice_t *device) {
    LIBMTP_Dump_Errorstack(device);
    LIBMTP_Clear_Errorstack(device);
}

int main(int argc, char **argv) {
    const char *folder_path = NULL;
    int duration = 120;
    int probe_interval = 10;
    int selftest = 0;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--folder") == 0 && i + 1 < argc) {
            folder_path = argv[++i];
        } else if (strcmp(argv[i], "--seconds") == 0 && i + 1 < argc) {
            duration = atoi(argv[++i]);
        } else if (strcmp(argv[i], "--probe") == 0 && i + 1 < argc) {
            probe_interval = atoi(argv[++i]);
        } else if (strcmp(argv[i], "--selftest") == 0) {
            selftest = 1;
        } else {
            fprintf(stderr, "unrecognised option: %s\n", argv[i]);
            return 2;
        }
    }

    start_ms = now_ms();
    LIBMTP_Init();

    LIBMTP_raw_device_t *raw = NULL;
    int raw_count = 0;
    LIBMTP_error_number_t detected = LIBMTP_Detect_Raw_Devices(&raw, &raw_count);
    if (detected != LIBMTP_ERROR_NONE || raw_count < 1) {
        fprintf(stderr, "No MTP device (error %d, %d found). Is the phone "
                        "unlocked and in File Transfer mode?\n",
                detected, raw_count);
        return 1;
    }

    // Uncached, matching LibMTPBackend: a cached open walks the whole tree.
    LIBMTP_mtpdevice_t *device = LIBMTP_Open_Raw_Device_Uncached(&raw[0]);
    if (!device) {
        fprintf(stderr, "Could not open the device. Mac MTP holds the session "
                        "whenever a domain is mounted; quit it first.\n");
        return 1;
    }

    char *model = LIBMTP_Get_Modelname(device);
    printf("[%9.1f ms] opened %s\n", elapsed(), model ? model : "(unknown)");
    free(model);

    if (LIBMTP_Get_Storage(device, LIBMTP_STORAGE_SORTBY_NOTSORTED) != 0
        || device->storage == NULL) {
        fprintf(stderr, "Could not read storage.\n");
        dump_errors(device);
        return 1;
    }
    uint32_t storage = device->storage->id;
    printf("[%9.1f ms] storage 0x%08x\n", elapsed(), storage);

    uint32_t watched = LIBMTP_FILES_AND_FOLDERS_ROOT;
    if (folder_path) {
        watched = resolve_folder(device, storage, folder_path);
        if (watched == 0) {
            fprintf(stderr, "No such folder: %s\n", folder_path);
            return 1;
        }
        printf("[%9.1f ms] watching %s (handle %u)\n",
               elapsed(), folder_path, watched);
    } else {
        printf("[%9.1f ms] watching the storage root only; no other folder "
               "will be listed in this session\n", elapsed());
    }

    // This is NOT a cold read, and the distinction has burned this project
    // before. Resolving --folder walked the tree to find it, which is what
    // makes the responder produce a folder; the expensive first
    // GetObjectHandles has therefore already happened by the time we get here.
    // Measured on a Pixel 6a: 16 ms here against roughly 4 s for a genuinely
    // first listing of the same 1900-item folder. A cold number can only come
    // from a session that has not walked to the folder — read it off the
    // extension's own log instead.
    double baseline_start = elapsed();
    uint32_t *handles = NULL;
    int baseline = LIBMTP_Get_Children(device, storage, watched, &handles);
    free(handles);
    printf("[%9.1f ms] baseline: %d children, warm read %.0f ms "
           "(not cold: resolving the path already listed this folder)\n",
           elapsed(), baseline, elapsed() - baseline_start);
    if (baseline < 0) {
        dump_errors(device);
    }

    printf("[%9.1f ms] --- listening %d s, probing every %d s ---\n",
           elapsed(), duration, probe_interval);
    printf("            Change something on the phone now: take a photo,\n");
    printf("            delete one, or save a file with a file manager.\n\n");
    fflush(stdout);

    double deadline = elapsed() + duration * 1000.0;
    double next_probe = elapsed() + probe_interval * 1000.0;
    double create_at = selftest ? elapsed() + 3000.0 : -1;
    double delete_at = selftest ? elapsed() + 13000.0 : -1;
    uint32_t probe_folder = 0;
    int last_count = baseline;
    int arm_failures = 0;

    while (elapsed() < deadline) {
        if (!event_in_flight) {
            int armed = LIBMTP_Read_Event_Async(device, event_arrived, NULL);
            if (armed == 0) {
                event_in_flight = 1;
            } else if (arm_failures++ < 3) {
                printf("[%9.1f ms] Read_Event_Async failed (%d)\n",
                       elapsed(), armed);
                fflush(stdout);
            }
        }

        struct timeval timeout = { 0, 250000 };
        int completed = 0;
        LIBMTP_Handle_Events_Timeout_Completed(&timeout, &completed);

        if (create_at > 0 && elapsed() >= create_at) {
            create_at = -1;
            char name[] = ".mac-mtp-event-probe";
            double began = elapsed();
            probe_folder = LIBMTP_Create_Folder(
                device, name, LIBMTP_FILES_AND_FOLDERS_ROOT, storage);
            printf("[%9.1f ms] SELFTEST created handle=%u in %.0f ms\n",
                   elapsed(), probe_folder, elapsed() - began);
            fflush(stdout);
            if (probe_folder == 0) dump_errors(device);
        }

        if (delete_at > 0 && elapsed() >= delete_at && probe_folder != 0) {
            delete_at = -1;
            double began = elapsed();
            int deleted = LIBMTP_Delete_Object(device, probe_folder);
            printf("[%9.1f ms] SELFTEST deleted handle=%u result=%d in %.0f ms\n",
                   elapsed(), probe_folder, deleted, elapsed() - began);
            fflush(stdout);
            if (deleted != 0) dump_errors(device);
        }

        if (pending_added_count > 0) {
            int count = pending_added_count;
            pending_added_count = 0;
            for (int i = 0; i < count; i++) {
                probe_added(device, pending_added[i]);
            }
            fflush(stdout);
        }

        if (elapsed() >= next_probe) {
            next_probe = elapsed() + probe_interval * 1000.0;
            double began = elapsed();
            uint32_t *probe_handles = NULL;
            int count = LIBMTP_Get_Children(device, storage, watched,
                                            &probe_handles);
            free(probe_handles);
            // Whether a read is in flight is printed because that is the
            // measurement: an armed interrupt transfer must not slow a command
            // down. It does not.
            printf("[%9.1f ms] probe: %d children (%+d) in %.0f ms%s%s\n",
                   elapsed(), count, count - last_count, elapsed() - began,
                   event_in_flight ? "  [event read in flight]" : "",
                   count != last_count ? "  <-- CHANGED" : "");
            fflush(stdout);
            last_count = count;
        }
    }

    printf("\n[%9.1f ms] --- %d event(s); children %d -> %d ---\n",
           elapsed(), event_count, baseline, last_count);
    LIBMTP_Release_Device(device);
    return 0;
}

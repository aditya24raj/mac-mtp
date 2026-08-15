#ifndef MAC_MTP_CLIBMTP_SHIM_H
#define MAC_MTP_CLIBMTP_SHIM_H

#include <libmtp.h>
#include <libusb.h>
#include <stdlib.h>
#include <string.h>

/*
 * libmtp 1.1.23 exports its lower-level GetObjectPropList function but does
 * not install ptp.h. Reproduce only the ABI types required for a depth-1
 * property query. This shim is intentionally version-pinned and should move
 * into the vendored libmtp build before distribution.
 */
typedef struct _PTPParams macmtp_ptp_params_t;

typedef union macmtp_ptp_prop_value {
    char *str;
    uint8_t u8;
    int8_t i8;
    uint16_t u16;
    int16_t i16;
    uint32_t u32;
    int32_t i32;
    uint64_t u64;
    int64_t i64;
    struct {
        uint32_t count;
        union macmtp_ptp_prop_value *values;
    } array;
} macmtp_ptp_prop_value_t;

typedef struct macmtp_mtp_object_prop {
    uint16_t property_code;
    uint16_t data_type;
    uint32_t object_handle;
    macmtp_ptp_prop_value_t value;
} macmtp_mtp_object_prop_t;

extern uint16_t ptp_mtp_getobjectproplist_generic(
    macmtp_ptp_params_t *params,
    uint32_t handle,
    uint32_t formats,
    uint32_t properties,
    uint32_t property_groups,
    uint32_t level,
    macmtp_mtp_object_prop_t **props,
    int *property_count
);

enum {
    MACMTP_PTP_RESPONSE_OK = 0x2001,
    MACMTP_PROPERTY_OBJECT_FORMAT = 0xDC02,
    MACMTP_PROPERTY_OBJECT_SIZE = 0xDC04,
    MACMTP_PROPERTY_OBJECT_FILE_NAME = 0xDC07,
    MACMTP_PROPERTY_PARENT_OBJECT = 0xDC0B,
    MACMTP_FORMAT_ASSOCIATION = 0x3001,
    MACMTP_DTC_UINT16 = 0x0004,
    MACMTP_DTC_UINT32 = 0x0006,
    MACMTP_DTC_UINT64 = 0x0008,
    MACMTP_DTC_STR = 0xFFFF,
};

/*
 * The layout above is copied from one libmtp release. A different release may
 * reorder those structs while keeping the same symbol, which would silently
 * yield wrong names and sizes rather than failing. Refuse to run against any
 * other version and let the caller fall back to per-object metadata.
 */
#define MACMTP_VERIFIED_LIBMTP_VERSION "1.1.23"

static inline int macmtp_bulk_metadata_supported(void) {
    return strcmp(LIBMTP_VERSION_STRING, MACMTP_VERIFIED_LIBMTP_VERSION) == 0;
}

typedef struct macmtp_child_metadata {
    uint32_t object_id;
    uint16_t object_format;
    uint64_t object_size;
    char *filename;
} macmtp_child_metadata_t;

static inline macmtp_child_metadata_t *macmtp_find_child(
    macmtp_child_metadata_t *children,
    size_t count,
    uint32_t object_id
) {
    for (size_t index = 0; index < count; index++) {
        if (children[index].object_id == object_id) {
            return &children[index];
        }
    }
    return NULL;
}

static inline int macmtp_query_property(
    LIBMTP_mtpdevice_t *device,
    uint32_t parent_id,
    uint32_t property,
    macmtp_mtp_object_prop_t **props,
    int *property_count
) {
    return ptp_mtp_getobjectproplist_generic(
        (macmtp_ptp_params_t *)device->params,
        parent_id,
        0,
        property,
        0,
        1,
        props,
        property_count
    ) == MACMTP_PTP_RESPONSE_OK ? 0 : -1;
}

/*
 * Returns direct-child metadata using four folder-scoped USB transactions
 * instead of one transaction per child. Returns 0 on success and -1 when the
 * device does not support this query shape; callers must retain a fallback.
 */
static inline int macmtp_get_folder_children_metadata(
    LIBMTP_mtpdevice_t *device,
    uint32_t parent_id,
    macmtp_child_metadata_t **output,
    size_t *output_count
) {
    macmtp_mtp_object_prop_t *props = NULL;
    int property_count = 0;
    macmtp_child_metadata_t *children = NULL;
    size_t child_count = 0;

    *output = NULL;
    *output_count = 0;

    if (!macmtp_bulk_metadata_supported()) {
        return -1;
    }

    if (macmtp_query_property(
            device,
            parent_id,
            MACMTP_PROPERTY_PARENT_OBJECT,
            &props,
            &property_count
        ) != 0) {
        return -1;
    }

    for (int index = 0; index < property_count; index++) {
        // A property arriving with an unexpected type means this build is
        // reading a layout it does not understand; trust nothing from it.
        if (props[index].data_type != MACMTP_DTC_UINT32) {
            free(props);
            free(children);
            return -1;
        }
        if (props[index].value.u32 != parent_id) {
            continue;
        }
        macmtp_child_metadata_t *resized = realloc(
            children,
            sizeof(macmtp_child_metadata_t) * (child_count + 1)
        );
        if (resized == NULL) {
            free(props);
            free(children);
            return -1;
        }
        children = resized;
        memset(&children[child_count], 0, sizeof(macmtp_child_metadata_t));
        children[child_count].object_id = props[index].object_handle;
        child_count++;
    }
    free(props);
    props = NULL;

    const uint32_t numeric_properties[] = {
        MACMTP_PROPERTY_OBJECT_FORMAT,
        MACMTP_PROPERTY_OBJECT_SIZE,
    };
    for (size_t property_index = 0;
         property_index < sizeof(numeric_properties) / sizeof(numeric_properties[0]);
         property_index++) {
        property_count = 0;
        if (macmtp_query_property(
                device,
                parent_id,
                numeric_properties[property_index],
                &props,
                &property_count
            ) != 0) {
            free(children);
            return -1;
        }
        for (int index = 0; index < property_count; index++) {
            const uint16_t data_type = props[index].data_type;
            if (data_type == MACMTP_DTC_STR) {
                // Never leak a string this build did not expect here.
                free(props[index].value.str);
                continue;
            }
            macmtp_child_metadata_t *child = macmtp_find_child(
                children,
                child_count,
                props[index].object_handle
            );
            if (child == NULL) {
                continue;
            }
            if (numeric_properties[property_index] == MACMTP_PROPERTY_OBJECT_FORMAT) {
                if (data_type == MACMTP_DTC_UINT16) {
                    child->object_format = props[index].value.u16;
                }
            } else if (data_type == MACMTP_DTC_UINT64) {
                child->object_size = props[index].value.u64;
            } else if (data_type == MACMTP_DTC_UINT32) {
                child->object_size = props[index].value.u32;
            }
        }
        free(props);
        props = NULL;
    }

    property_count = 0;
    if (macmtp_query_property(
            device,
            parent_id,
            MACMTP_PROPERTY_OBJECT_FILE_NAME,
            &props,
            &property_count
        ) != 0) {
        free(children);
        return -1;
    }
    for (int index = 0; index < property_count; index++) {
        if (props[index].data_type != MACMTP_DTC_STR) {
            continue;
        }
        macmtp_child_metadata_t *child = macmtp_find_child(
            children,
            child_count,
            props[index].object_handle
        );
        if (child != NULL && props[index].value.str != NULL) {
            child->filename = strdup(props[index].value.str);
        }
        free(props[index].value.str);
    }
    free(props);

    *output = children;
    *output_count = child_count;
    return 0;
}

static inline void macmtp_free_folder_children_metadata(
    macmtp_child_metadata_t *children,
    size_t count
) {
    if (children == NULL) {
        return;
    }
    for (size_t index = 0; index < count; index++) {
        free(children[index].filename);
    }
    free(children);
}

#endif

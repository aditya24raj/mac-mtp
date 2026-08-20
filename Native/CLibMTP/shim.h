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

static inline int macmtp_compare_children(const void *lhs, const void *rhs) {
    const uint32_t left = ((const macmtp_child_metadata_t *)lhs)->object_id;
    const uint32_t right = ((const macmtp_child_metadata_t *)rhs)->object_id;
    if (left < right) {
        return -1;
    }
    return left > right ? 1 : 0;
}

/*
 * Finds a child by object handle. Requires `children` sorted by `object_id`,
 * which is what the caller below does before it reads any property.
 *
 * A response carries one entry per property per child, so a linear scan here
 * cost a folder its own size squared — measurable CPU on a folder of a few
 * thousand, all of it inside the one serialized USB queue.
 */
static inline macmtp_child_metadata_t *macmtp_find_child(
    macmtp_child_metadata_t *children,
    size_t count,
    uint32_t object_id
) {
    size_t low = 0;
    size_t high = count;
    while (low < high) {
        const size_t middle = low + (high - low) / 2;
        if (children[middle].object_id < object_id) {
            low = middle + 1;
        } else if (children[middle].object_id > object_id) {
            high = middle;
        } else {
            return &children[middle];
        }
    }
    return NULL;
}

/*
 * Every string in a property list is owned by this shim. They are released in
 * one sweep once the list has been read rather than as each one is consumed,
 * so bailing out partway through a response cannot leak the strings it never
 * reached.
 */
static inline void macmtp_free_prop_strings(
    macmtp_mtp_object_prop_t *props,
    int property_count
) {
    for (int index = 0; index < property_count; index++) {
        if (props[index].data_type == MACMTP_DTC_STR) {
            free(props[index].value.str);
            props[index].value.str = NULL;
        }
    }
}

static inline int macmtp_query_property(
    LIBMTP_mtpdevice_t *device,
    uint32_t parent_id,
    uint32_t property,
    macmtp_mtp_object_prop_t **props,
    int *property_count,
    int *transactions
) {
    *props = NULL;
    *property_count = 0;
    if (transactions != NULL) {
        (*transactions)++;
    }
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
 * Returns metadata for the given children of one folder using a folder-scoped
 * transaction per property instead of a transaction per child. Returns 0 on
 * success and -1 when the device will not answer this query shape or answers
 * it in a layout this build cannot read; callers must retain a per-object
 * fallback either way.
 *
 * `known_handles` is the child list the caller already holds from
 * `LIBMTP_Get_Children`. Passing it in is what removes a fourth transaction:
 * a depth-one property list describes the folder itself alongside its
 * children, and this shim used to spend a whole ParentObject query working out
 * which entries were which when the caller already knew. Measured on a Pixel
 * 6a's 1924-item camera folder, that query alone was 63 to 108 ms.
 *
 * `transactions`, when not NULL, reports how many USB transactions the folder
 * cost. On this device the cost is dominated by the bytes each property moves
 * rather than by the number of transactions — ObjectSize alone measured 505 to
 * 722 ms of a 1229 ms read — so this is a guardrail against adding queries,
 * not a number to drive to one.
 */
static inline int macmtp_get_folder_children_metadata(
    LIBMTP_mtpdevice_t *device,
    uint32_t parent_id,
    const uint32_t *known_handles,
    size_t known_count,
    macmtp_child_metadata_t **output,
    size_t *output_count,
    int *transactions
) {
    static const uint32_t numeric_properties[] = {
        MACMTP_PROPERTY_OBJECT_FORMAT,
        MACMTP_PROPERTY_OBJECT_SIZE,
    };

    macmtp_mtp_object_prop_t *props = NULL;
    int property_count = 0;
    macmtp_child_metadata_t *children = NULL;
    int named = 0;

    *output = NULL;
    *output_count = 0;
    if (transactions != NULL) {
        *transactions = 0;
    }

    if (!macmtp_bulk_metadata_supported()) {
        return -1;
    }
    if (known_count == 0) {
        return 0;
    }

    children = calloc(known_count, sizeof(macmtp_child_metadata_t));
    if (children == NULL) {
        return -1;
    }
    for (size_t index = 0; index < known_count; index++) {
        children[index].object_id = known_handles[index];
    }
    qsort(children, known_count, sizeof(macmtp_child_metadata_t), macmtp_compare_children);

    for (size_t property_index = 0;
         property_index < sizeof(numeric_properties) / sizeof(numeric_properties[0]);
         property_index++) {
        if (macmtp_query_property(
                device,
                parent_id,
                numeric_properties[property_index],
                &props,
                &property_count,
                transactions
            ) != 0) {
            free(children);
            return -1;
        }
        for (int index = 0; index < property_count; index++) {
            const uint16_t data_type = props[index].data_type;
            macmtp_child_metadata_t *child = macmtp_find_child(
                children,
                known_count,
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
        /* Never leak a string this build did not expect here. */
        macmtp_free_prop_strings(props, property_count);
        free(props);
    }

    if (macmtp_query_property(
            device,
            parent_id,
            MACMTP_PROPERTY_OBJECT_FILE_NAME,
            &props,
            &property_count,
            transactions
        ) != 0) {
        free(children);
        return -1;
    }
    for (int index = 0; index < property_count; index++) {
        macmtp_child_metadata_t *child;
        if (props[index].data_type != MACMTP_DTC_STR || props[index].value.str == NULL) {
            continue;
        }
        child = macmtp_find_child(children, known_count, props[index].object_handle);
        if (child != NULL && child->filename == NULL) {
            child->filename = strdup(props[index].value.str);
            named++;
        }
    }
    macmtp_free_prop_strings(props, property_count);
    free(props);

    /* A response that carried entries but produced no name for any child means
       this build is not reading the layout it thinks it is. Dropping the whole
       folder is the only safe reading of that, since the alternative is a
       listing of nameless objects. */
    if (property_count > 0 && named == 0) {
        free(children);
        return -1;
    }

    *output = children;
    *output_count = known_count;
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

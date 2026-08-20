// Exercises the pure logic of Native/CLibMTP/shim.h against a stubbed libmtp
// property query. Compiled with ASan/LSan to catch the malloc/free paths.
#include <assert.h>
#include <stdio.h>

#include "shim.h"

typedef struct {
    uint16_t property_code;
    uint16_t data_type;
    uint32_t object_handle;
    uint64_t numeric;
    const char *string;
} stub_prop_t;

static const stub_prop_t *stub_props = NULL;
static int stub_prop_count = 0;
static uint16_t stub_response = MACMTP_PTP_RESPONSE_OK;
/// What the shim reported spending on the last folder. Three is the whole
/// point: a property per transaction, and the child list supplied rather than
/// asked for.
static int reported_transactions = -1;

uint16_t ptp_mtp_getobjectproplist_generic(
    macmtp_ptp_params_t *params,
    uint32_t handle,
    uint32_t formats,
    uint32_t properties,
    uint32_t property_groups,
    uint32_t level,
    macmtp_mtp_object_prop_t **props,
    int *property_count
) {
    (void)params; (void)handle; (void)formats; (void)property_groups;
    assert(level == 1);

    if (stub_response != MACMTP_PTP_RESPONSE_OK) {
        return stub_response;
    }

    int matching = 0;
    for (int i = 0; i < stub_prop_count; i++) {
        if (stub_props[i].property_code == (uint16_t)properties) matching++;
    }

    macmtp_mtp_object_prop_t *result =
        calloc((size_t)(matching > 0 ? matching : 1), sizeof(macmtp_mtp_object_prop_t));
    int written = 0;
    for (int i = 0; i < stub_prop_count; i++) {
        if (stub_props[i].property_code != (uint16_t)properties) continue;
        result[written].property_code = stub_props[i].property_code;
        result[written].data_type = stub_props[i].data_type;
        result[written].object_handle = stub_props[i].object_handle;
        if (stub_props[i].data_type == MACMTP_DTC_STR) {
            result[written].value.str = strdup(stub_props[i].string);
        } else if (stub_props[i].data_type == MACMTP_DTC_UINT64) {
            result[written].value.u64 = stub_props[i].numeric;
        } else if (stub_props[i].data_type == MACMTP_DTC_UINT16) {
            result[written].value.u16 = (uint16_t)stub_props[i].numeric;
        } else {
            result[written].value.u32 = (uint32_t)stub_props[i].numeric;
        }
        written++;
    }

    *props = result;
    *property_count = written;
    return MACMTP_PTP_RESPONSE_OK;
}

static void run(const stub_prop_t *props, int count, uint16_t response) {
    stub_props = props;
    stub_prop_count = count;
    stub_response = response;
    reported_transactions = -1;
}

static LIBMTP_mtpdevice_t make_device(void) {
    LIBMTP_mtpdevice_t device;
    memset(&device, 0, sizeof(device));
    return device;
}

int main(void) {
    LIBMTP_mtpdevice_t device = make_device();
    macmtp_child_metadata_t *children = NULL;
    size_t count = 0;

    // A folder's own children, as LIBMTP_Get_Children reports them. The
    // responder also describes the folder itself and, on some devices, objects
    // this build did not ask about; nothing outside this list may appear.
    const uint32_t known[] = { 10, 11 };
    const size_t known_count = sizeof(known) / sizeof(known[0]);

    // 1. A folder with two children. Handle 12 belongs to another parent and 7
    //    is the folder itself; both are in the response and neither is a child.
    const stub_prop_t healthy[] = {
        { MACMTP_PROPERTY_OBJECT_FORMAT, MACMTP_DTC_UINT16, 7, MACMTP_FORMAT_ASSOCIATION, NULL },
        { MACMTP_PROPERTY_OBJECT_FORMAT, MACMTP_DTC_UINT16, 10, MACMTP_FORMAT_ASSOCIATION, NULL },
        { MACMTP_PROPERTY_OBJECT_FORMAT, MACMTP_DTC_UINT16, 11, 0x3801, NULL },
        { MACMTP_PROPERTY_OBJECT_SIZE, MACMTP_DTC_UINT32, 10, 0, NULL },
        { MACMTP_PROPERTY_OBJECT_SIZE, MACMTP_DTC_UINT64, 11, 5368709120ULL, NULL },
        { MACMTP_PROPERTY_OBJECT_FILE_NAME, MACMTP_DTC_STR, 7, 0, "Camera" },
        { MACMTP_PROPERTY_OBJECT_FILE_NAME, MACMTP_DTC_STR, 10, 0, "DCIM" },
        { MACMTP_PROPERTY_OBJECT_FILE_NAME, MACMTP_DTC_STR, 11, 0, "movie.mp4" },
        { MACMTP_PROPERTY_OBJECT_FILE_NAME, MACMTP_DTC_STR, 12, 0, "other-parent.txt" },
    };
    run(healthy, (int)(sizeof(healthy) / sizeof(healthy[0])), MACMTP_PTP_RESPONSE_OK);
    assert(macmtp_get_folder_children_metadata(
        &device, 7, known, known_count, &children, &count, &reported_transactions) == 0);
    assert(count == 2);
    assert(children[0].object_id == 10);
    assert(strcmp(children[0].filename, "DCIM") == 0);
    assert(children[0].object_format == MACMTP_FORMAT_ASSOCIATION);
    assert(children[1].object_id == 11);
    assert(strcmp(children[1].filename, "movie.mp4") == 0);
    // A >4 GiB file must survive as UINT64 rather than truncating.
    assert(children[1].object_size == 5368709120ULL);
    // One transaction per property and not one more. The child list came from
    // the caller, so asking the device which objects are children — measured at
    // 63 to 108 ms on a real camera folder — buys nothing.
    assert(reported_transactions == 3);
    macmtp_free_folder_children_metadata(children, count);
    printf("ok: healthy folder in three transactions\n");

    // 2. The folder itself and other parents' objects are in every response at
    //    depth one. Nothing outside the caller's child list may be returned.
    children = NULL;
    count = 0;
    run(healthy, (int)(sizeof(healthy) / sizeof(healthy[0])), MACMTP_PTP_RESPONSE_OK);
    assert(macmtp_get_folder_children_metadata(
        &device, 7, known, known_count, &children, &count, &reported_transactions) == 0);
    for (size_t i = 0; i < count; i++) {
        assert(children[i].object_id == 10 || children[i].object_id == 11);
    }
    macmtp_free_folder_children_metadata(children, count);
    printf("ok: ignores the folder itself and other parents\n");

    // 3. A string where a size is expected must be freed, not leaked, and must
    //    never be reinterpreted as a byte count.
    children = NULL;
    count = 0;
    const uint32_t one_known[] = { 10 };
    const stub_prop_t string_size[] = {
        { MACMTP_PROPERTY_OBJECT_FORMAT, MACMTP_DTC_UINT16, 10, 0x3801, NULL },
        { MACMTP_PROPERTY_OBJECT_SIZE, MACMTP_DTC_STR, 10, 0, "1024" },
        { MACMTP_PROPERTY_OBJECT_FILE_NAME, MACMTP_DTC_STR, 10, 0, "note.txt" },
    };
    run(string_size, 3, MACMTP_PTP_RESPONSE_OK);
    assert(macmtp_get_folder_children_metadata(
        &device, 7, one_known, 1, &children, &count, &reported_transactions) == 0);
    assert(count == 1);
    assert(children[0].object_size == 0);
    assert(strcmp(children[0].filename, "note.txt") == 0);
    macmtp_free_folder_children_metadata(children, count);
    printf("ok: ignores and frees a mistyped size\n");

    // 4. Names arriving in a type this build does not expect means the layout
    //    is not the one being read. A folder of nameless objects is not a
    //    listing, so refuse rather than return one.
    children = NULL;
    count = 0;
    const stub_prop_t wrong_name_type[] = {
        { MACMTP_PROPERTY_OBJECT_FORMAT, MACMTP_DTC_UINT16, 10, 0x3801, NULL },
        { MACMTP_PROPERTY_OBJECT_FILE_NAME, MACMTP_DTC_UINT32, 10, 99, NULL },
    };
    run(wrong_name_type, 2, MACMTP_PTP_RESPONSE_OK);
    assert(macmtp_get_folder_children_metadata(
        &device, 7, one_known, 1, &children, &count, &reported_transactions) == -1);
    printf("ok: rejects a response that names nothing\n");

    // 5. A device that rejects the query leaves nothing allocated.
    children = NULL;
    count = 0;
    run(healthy, 1, 0x2005);
    assert(macmtp_get_folder_children_metadata(
        &device, 7, known, known_count, &children, &count, &reported_transactions) == -1);
    assert(children == NULL && count == 0);
    printf("ok: device rejection\n");

    // 6. An empty folder is a success with no children, and costs nothing:
    //    there is nothing to ask about.
    children = NULL;
    count = 0;
    run(healthy, (int)(sizeof(healthy) / sizeof(healthy[0])), MACMTP_PTP_RESPONSE_OK);
    assert(macmtp_get_folder_children_metadata(
        &device, 7, known, 0, &children, &count, &reported_transactions) == 0);
    assert(count == 0);
    assert(reported_transactions == 0);
    macmtp_free_folder_children_metadata(children, count);
    printf("ok: empty folder costs no transactions\n");

    // 7. Handles do not arrive in order, and every property is attached by
    //    looking one up. Sorting is what makes that a binary search, so a
    //    shuffled folder has to come out intact.
    children = NULL;
    count = 0;
    const uint32_t shuffled_known[] = { 900, 3, 51 };
    const stub_prop_t shuffled[] = {
        { MACMTP_PROPERTY_OBJECT_FILE_NAME, MACMTP_DTC_STR, 51, 0, "middle.txt" },
        { MACMTP_PROPERTY_OBJECT_FILE_NAME, MACMTP_DTC_STR, 900, 0, "last.txt" },
        { MACMTP_PROPERTY_OBJECT_FILE_NAME, MACMTP_DTC_STR, 3, 0, "first.txt" },
        { MACMTP_PROPERTY_OBJECT_SIZE, MACMTP_DTC_UINT32, 900, 4242, NULL },
    };
    run(shuffled, 4, MACMTP_PTP_RESPONSE_OK);
    assert(macmtp_get_folder_children_metadata(
        &device, 7, shuffled_known, 3, &children, &count, &reported_transactions) == 0);
    assert(count == 3);
    assert(strcmp(macmtp_find_child(children, count, 3)->filename, "first.txt") == 0);
    assert(strcmp(macmtp_find_child(children, count, 51)->filename, "middle.txt") == 0);
    assert(strcmp(macmtp_find_child(children, count, 900)->filename, "last.txt") == 0);
    assert(macmtp_find_child(children, count, 900)->object_size == 4242);
    assert(macmtp_find_child(children, count, 7) == NULL);
    macmtp_free_folder_children_metadata(children, count);
    printf("ok: unordered handles\n");

    assert(macmtp_bulk_metadata_supported() == 1);
    printf("ok: version gate matches %s\n", LIBMTP_VERSION_STRING);
    return 0;
}

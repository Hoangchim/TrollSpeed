#import "xpf.h"
#import "libgrabkernel2.h"

#import <stdlib.h>

XPF gXPF;

int xpf_start_with_kernel_path(const char *path) {
    (void)path;
    return -1;
}

void xpf_stop(void) {}

void xpf_item_register(const char *name, void *finder, void *ctx) {
    (void)name;
    (void)finder;
    (void)ctx;
}

const char *xpf_get_error(void) {
    return "kernel patchfinder is not linked";
}

void xpf_set_error(const char *error, ...) {
    (void)error;
}

void xpf_print_all_items(void) {}

uint64_t xpfsec_decode_pointer(PFSection *section, uint64_t vmaddr, uint64_t value) {
    (void)section;
    (void)vmaddr;
    (void)value;
    return 0;
}

bool xpf_set_is_supported(const char *name) {
    (void)name;
    return false;
}

int xpf_offset_dictionary_add_set(xpc_object_t xdict, XPFSet *set) {
    (void)xdict;
    (void)set;
    return -1;
}

uint64_t xpf_item_resolve(const char *name) {
    (void)name;
    return 0;
}

xpc_object_t xpf_construct_offset_dictionary(const char *sets[]) {
    (void)sets;
    return NULL;
}

PFStringMetric *pfmetric_string_init(const char *string) {
    (void)string;
    return NULL;
}

PFXrefMetric *pfmetric_xref_init(uint64_t address, PFXrefTypeMask types) {
    (void)address;
    (void)types;
    return NULL;
}

void pfmetric_free(void *metric) {
    free(metric);
}

void pfmetric_run(PFSection *section, void *metric, void (^matchBlock)(uint64_t vmaddr, bool *stop)) {
    (void)section;
    (void)metric;
    (void)matchBlock;
}

bool pfsec_contains_vmaddr(PFSection *section, uint64_t addr) {
    (void)section;
    (void)addr;
    return false;
}

uint64_t pfsec_arm64_resolve_adrp_ldr_str_add_reference_auto(PFSection *section, uint64_t ldrStrAddAddr) {
    (void)section;
    (void)ldrStrAddAddr;
    return 0;
}

bool grab_kernelcache(NSString *outPath) {
    (void)outPath;
    return false;
}

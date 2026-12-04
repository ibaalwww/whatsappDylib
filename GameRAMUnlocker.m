#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <malloc/malloc.h>
#import <sys/sysctl.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach-o/nlist.h>
#import <dlfcn.h>
#import <string.h>

#ifdef __LP64__
typedef struct mach_header_64 mach_header_t;
typedef struct segment_command_64 segment_command_t;
typedef struct section_64 section_t;
typedef struct nlist_64 nlist_t;
#define LC_SEGMENT_ARCH_DEPENDENT LC_SEGMENT_64
#else
typedef struct mach_header mach_header_t;
typedef struct segment_command segment_command_t;
typedef struct section section_t;
typedef struct nlist nlist_t;
#define LC_SEGMENT_ARCH_DEPENDENT LC_SEGMENT
#endif

// Target spoof kapasitas memori: 3.85 GB (4,037,017,600 bytes)
static const uint64_t SPOOFED_TOTAL_RAM = 3850ULL * 1024ULL * 1024ULL;
static const size_t   SPOOFED_AVAIL_RAM = 3200ULL * 1024ULL * 1024ULL;

static unsigned long long (*orig_physicalMemory)(id, SEL);
static int (*orig_sysctlbyname)(const char *, void *, size_t *, void *, size_t);
static int (*orig_sysctl)(int *, u_int, void *, size_t *, void *, size_t);
static size_t (*orig_os_proc_available_memory)(void);

// 1. Hook NSProcessInfo physicalMemory
static unsigned long long hook_physicalMemory(id self, SEL _cmd) {
    return SPOOFED_TOTAL_RAM;
}

// 2. Hook sysctlbyname (hw.memsize, hw.physmem, hw.usermem, hw.memsize_usable)
static int hook_sysctlbyname(const char *name, void *oldp, size_t *oldlenp, void *newp, size_t newlen) {
    if (name && (strcmp(name, "hw.memsize") == 0 ||
                 strcmp(name, "hw.physmem") == 0 ||
                 strcmp(name, "hw.usermem") == 0 ||
                 strcmp(name, "hw.memsize_usable") == 0)) {
        if (oldlenp) {
            if (!oldp) {
                *oldlenp = sizeof(uint64_t);
                return 0;
            }
            if (*oldlenp >= sizeof(uint64_t)) {
                *(uint64_t *)oldp = SPOOFED_TOTAL_RAM;
                *oldlenp = sizeof(uint64_t);
                return 0;
            } else if (*oldlenp >= sizeof(uint32_t)) {
                *(uint32_t *)oldp = (uint32_t)(SPOOFED_TOTAL_RAM > UINT32_MAX ? UINT32_MAX : SPOOFED_TOTAL_RAM);
                *oldlenp = sizeof(uint32_t);
                return 0;
            }
        }
    }
    return orig_sysctlbyname ? orig_sysctlbyname(name, oldp, oldlenp, newp, newlen) : -1;
}

// 3. Hook sysctl (CTL_HW -> HW_MEMSIZE / HW_PHYSMEM / HW_USERMEM)
static int hook_sysctl(int *name, u_int namelen, void *oldp, size_t *oldlenp, void *newp, size_t newlen) {
    if (name && namelen == 2 && name[0] == CTL_HW &&
        (name[1] == HW_MEMSIZE || name[1] == HW_PHYSMEM || name[1] == HW_USERMEM)) {
        if (oldlenp) {
            if (!oldp) {
                *oldlenp = sizeof(uint64_t);
                return 0;
            }
            if (*oldlenp >= sizeof(uint64_t)) {
                *(uint64_t *)oldp = SPOOFED_TOTAL_RAM;
                *oldlenp = sizeof(uint64_t);
                return 0;
            } else if (*oldlenp >= sizeof(uint32_t)) {
                *(uint32_t *)oldp = (uint32_t)(SPOOFED_TOTAL_RAM > UINT32_MAX ? UINT32_MAX : SPOOFED_TOTAL_RAM);
                *oldlenp = sizeof(uint32_t);
                return 0;
            }
        }
    }
    return orig_sysctl ? orig_sysctl(name, namelen, oldp, oldlenp, newp, newlen) : -1;
}

// 4. Hook os_proc_available_memory() (sering dibaca engine modern untuk batas Jetsam / Video Memory)
static size_t hook_os_proc_available_memory(void) {
    return SPOOFED_AVAIL_RAM;
}

// --- Inline Mach-O Symbol Rebinder (fishhook-compatible) ---
struct rebinding_entry {
    const char *name;
    void *replacement;
    void **replaced;
};

static void perform_rebinding_with_section(struct rebinding_entry *rebindings,
                                           size_t rebindings_nel,
                                           section_t *section,
                                           intptr_t slide,
                                           nlist_t *symtab,
                                           char *strtab,
                                           uint32_t *indirect_symtab) {
    uint32_t *indirect_symbol_indices = indirect_symtab + section->reserved1;
    void **indirect_symbol_bindings = (void **)((uintptr_t)slide + section->addr);

    for (uint i = 0; i < section->size / sizeof(void *); i++) {
        uint32_t symtab_index = indirect_symbol_indices[i];
        if (symtab_index == INDIRECT_SYMBOL_ABS || symtab_index == INDIRECT_SYMBOL_LOCAL ||
            symtab_index == (INDIRECT_SYMBOL_LOCAL | INDIRECT_SYMBOL_ABS)) {
            continue;
        }
        uint32_t strtab_offset = symtab[symtab_index].n_un.n_strx;
        char *symbol_name = strtab + strtab_offset;
        if (strnlen(symbol_name, 2) < 2) continue;

        for (size_t j = 0; j < rebindings_nel; j++) {
            if (strcmp(&symbol_name[1], rebindings[j].name) == 0) {
                if (rebindings[j].replaced != NULL && indirect_symbol_bindings[i] != rebindings[j].replacement) {
                    *(rebindings[j].replaced) = indirect_symbol_bindings[i];
                }
                indirect_symbol_bindings[i] = rebindings[j].replacement;
                break;
            }
        }
    }
}

static void rebind_symbols_for_image(struct rebinding_entry *rebindings,
                                     size_t rebindings_nel,
                                     const struct mach_header *header,
                                     intptr_t slide) {
    Dl_info info;
    if (dladdr(header, &info) == 0) return;

    segment_command_t *cur_seg_cmd;
    segment_command_t *linkedit_segment = NULL;
    struct symtab_command *symtab_cmd = NULL;
    struct dysymtab_command *dysymtab_cmd = NULL;

    uintptr_t cur = (uintptr_t)header + sizeof(mach_header_t);
    for (uint i = 0; i < header->ncmds; i++, cur += cur_seg_cmd->cmdsize) {
        cur_seg_cmd = (segment_command_t *)cur;
        if (cur_seg_cmd->cmd == LC_SEGMENT_ARCH_DEPENDENT) {
            if (strcmp(cur_seg_cmd->segname, SEG_LINKEDIT) == 0) {
                linkedit_segment = cur_seg_cmd;
            }
        } else if (cur_seg_cmd->cmd == LC_SYMTAB) {
            symtab_cmd = (struct symtab_command *)cur_seg_cmd;
        } else if (cur_seg_cmd->cmd == LC_DYSYMTAB) {
            dysymtab_cmd = (struct dysymtab_command *)cur_seg_cmd;
        }
    }

    if (!symtab_cmd || !dysymtab_cmd || !linkedit_segment || !dysymtab_cmd->nindirectsyms) return;

    uintptr_t linkedit_base = (uintptr_t)slide + linkedit_segment->vmaddr - linkedit_segment->fileoff;
    nlist_t *symtab = (nlist_t *)(linkedit_base + symtab_cmd->symoff);
    char *strtab = (char *)(linkedit_base + symtab_cmd->stroff);
    uint32_t *indirect_symtab = (uint32_t *)(linkedit_base + dysymtab_cmd->indirectsymoff);

    cur = (uintptr_t)header + sizeof(mach_header_t);
    for (uint i = 0; i < header->ncmds; i++, cur += cur_seg_cmd->cmdsize) {
        cur_seg_cmd = (segment_command_t *)cur;
        if (cur_seg_cmd->cmd == LC_SEGMENT_ARCH_DEPENDENT) {
            if (strcmp(cur_seg_cmd->segname, SEG_DATA) != 0 &&
                strcmp(cur_seg_cmd->segname, "__DATA_CONST") != 0) {
                continue;
            }
            for (uint j = 0; j < cur_seg_cmd->nsects; j++) {
                section_t *sect = (section_t *)(cur + sizeof(segment_command_t)) + j;
                uint8_t type = sect->flags & SECTION_TYPE;
                if (type == S_LAZY_SYMBOL_POINTERS || type == S_NON_LAZY_SYMBOL_POINTERS) {
                    perform_rebinding_with_section(rebindings, rebindings_nel, sect, slide, symtab, strtab, indirect_symtab);
                }
            }
        }
    }
}

static struct rebinding_entry g_rebindings[3];

static void on_dyld_image_added(const struct mach_header *mh, intptr_t vmaddr_slide) {
    rebind_symbols_for_image(g_rebindings, 3, mh, vmaddr_slide);
}

__attribute__((constructor))
static void initGameRAMUnlocker(void) {
    // Siapkan referensi fungsi asli lewat dlsym
    orig_sysctlbyname = (int (*)(const char *, void *, size_t *, void *, size_t))dlsym(RTLD_DEFAULT, "sysctlbyname");
    orig_sysctl = (int (*)(int *, u_int, void *, size_t *, void *, size_t))dlsym(RTLD_DEFAULT, "sysctl");
    orig_os_proc_available_memory = (size_t (*)(void))dlsym(RTLD_DEFAULT, "os_proc_available_memory");

    g_rebindings[0] = (struct rebinding_entry){ "sysctlbyname", (void *)hook_sysctlbyname, (void **)&orig_sysctlbyname };
    g_rebindings[1] = (struct rebinding_entry){ "sysctl", (void *)hook_sysctl, (void **)&orig_sysctl };
    g_rebindings[2] = (struct rebinding_entry){ "os_proc_available_memory", (void *)hook_os_proc_available_memory, (void **)&orig_os_proc_available_memory };

    // Pasang hook simbol C ke semua image Mach-O yang sudah dan akan dimuat
    _dyld_register_func_for_add_image(on_dyld_image_added);

    // Hook Objective-C NSProcessInfo physicalMemory
    Method mPhys = class_getInstanceMethod([NSProcessInfo class], @selector(physicalMemory));
    if (mPhys) {
        orig_physicalMemory = (unsigned long long (*)(id, SEL))method_getImplementation(mPhys);
        method_setImplementation(mPhys, (IMP)hook_physicalMemory);
    }

    // Bebaskan cache jaringan & heap menganggur saat mendapat peringatan memori
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification * _Nonnull note) {
        [[NSURLCache sharedURLCache] removeAllCachedResponses];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            malloc_zone_pressure_relief(NULL, 0);
        });
    }];
}

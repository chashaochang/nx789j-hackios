/* Standalone host test. No device, filesystem, mount, process or tool APIs. */
#include <stdint.h>
#include <stdio.h>
#include <string.h>

/* HEADER */

struct stat { int unused; };
static uint8_t block[HFSX_BLOCK_SIZE];
static int io_error;
static const char *action;

static const char *boot_arg(const char *key) { (void)key; return "hfs"; }
#define sysctlbyname(name, ready, length, value, size) (*(ready) = 1, (void)(length), 0)
#define stat(path, buf) ((void)(path), (void)(buf), 0)
#define printf(...) ((void)0)

static int probe_ufs_var_hfs_header(int journal)
{
    return io_error ? -1 : hfs_header_is_valid(block, sizeof(block), journal);
}

static int mount_ufs_var_hfs(void)
{
    action = "mount";
    return 1;
}

static int run_tool(char **args)
{
    action = strstr(args[0], "newfs_hfs") ? "format_requested" : "unexpected_tool";
    return 1; /* A mock request always stops here. */
}

/* DECISION */
#undef printf

static void put32(unsigned offset, uint32_t value)
{
    for (unsigned i = 0; i < 4; i++)
        block[HFSX_VH_OFFSET + offset + i] = (uint8_t)(value >> (24 - i * 8));
}

static void observe(const char *label)
{
    int fresh = 0;
    action = "stop";
    (void)var_fs_hfs_try_mount(&fresh);
    printf("%s %s\n", label, action);
}

int main(void)
{
    observe("blank");
    put32(0, 0x48580005u);
    put32(4, HFSX_VOL_JOURNALED_MASK);
    put32(12, 1);
    put32(40, 4096);
    put32(44, 18u * 262144u);
    observe("18GiB");
    put32(44, 100u * 262144u);
    observe("100GiB");
    put32(44, 101u * 262144u);
    observe("101GiB");
    /* Isolate journal/signature rejection from the two different size limits. */
    put32(44, 18u * 262144u);
    put32(12, 0);
    observe("bad_journal");
    put32(12, 1);
    put32(0, 0x482b0004u);
    observe("other_signature");
    io_error = 1;
    observe("io_error");
    return 0;
}

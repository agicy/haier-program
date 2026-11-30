// Set a zone's SCMI clock rate through hvisor.ko.  Used by
// hvisor-dclk.service to program the real VOP dclk before zone2 starts.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/types.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

struct hvisor_scmi_clock_args {
    __u32 subcmd;
    __u32 data_len;
    __u32 zone_id;
    union {
        __u32 clock_count;
        struct {
            __u32 clock_id;
            __u32 enabled;
            __u32 parent_id;
            char clock_name[64];
            __u32 is_valid;
        } clock_attr;
        struct {
            __u32 clock_id;
            __u32 rate_index;
            __u32 num_rates;
            __u32 remaining;
            __u64 rates[8];
        } clock_rates_info;
        struct {
            __u32 clock_id;
            __u64 rate;
        } clock_rate_info;
        struct {
            __u32 clock_id;
            __u32 flags;
            __u64 rate;
        } clock_rate_set_info;
        struct {
            __u32 clock_id;
            __u32 flags;
            __u32 config;
            __u32 extended_config_val;
        } clock_config_info;
        struct {
            __u32 clock_id;
            char name[64];
        } clock_name_info;
        __u8 data[0];
    } u;
};

#define HVISOR_SCMI_CLOCK_IOCTL _IOWR(1, 32, struct hvisor_scmi_clock_args)
#define HVISOR_SCMI_CLOCK_GET_ATTR 0x02
#define HVISOR_SCMI_CLOCK_RATE_GET 0x04
#define HVISOR_SCMI_CLOCK_RATE_SET 0x05

static int clk_ioctl(int fd, struct hvisor_scmi_clock_args *a) {
    return ioctl(fd, HVISOR_SCMI_CLOCK_IOCTL, a);
}

int main(int argc, char **argv) {
    unsigned id = argc > 1 ? strtoul(argv[1], NULL, 0) : 17;
    unsigned long long rate =
        argc > 2 ? strtoull(argv[2], NULL, 0) : 65000000ULL;
    int fd = open("/dev/hvisor", O_RDWR);
    struct hvisor_scmi_clock_args a;

    if (fd < 0) {
        perror("open /dev/hvisor");
        return 1;
    }

    memset(&a, 0, sizeof(a));
    a.subcmd = HVISOR_SCMI_CLOCK_GET_ATTR;
    a.zone_id = 2;
    a.u.clock_attr.clock_id = id;
    if (clk_ioctl(fd, &a) == 0)
        printf("attr id=%u valid=%u enabled=%u parent=%u name=%s\n", id,
               a.u.clock_attr.is_valid, a.u.clock_attr.enabled,
               a.u.clock_attr.parent_id, a.u.clock_attr.clock_name);
    else
        perror("get_attr");

    memset(&a, 0, sizeof(a));
    a.subcmd = HVISOR_SCMI_CLOCK_RATE_GET;
    a.zone_id = 2;
    a.u.clock_rate_info.clock_id = id;
    if (clk_ioctl(fd, &a) == 0)
        printf("rate_before id=%u rate=%llu\n", id,
               (unsigned long long)a.u.clock_rate_info.rate);
    else
        perror("get_rate");

    memset(&a, 0, sizeof(a));
    a.subcmd = HVISOR_SCMI_CLOCK_RATE_SET;
    a.zone_id = 2;
    a.u.clock_rate_set_info.clock_id = id;
    a.u.clock_rate_set_info.flags = 0;
    a.u.clock_rate_set_info.rate = rate;
    if (clk_ioctl(fd, &a) == 0)
        printf("set_rate id=%u rate=%llu ok\n", id, rate);
    else
        perror("set_rate");

    memset(&a, 0, sizeof(a));
    a.subcmd = HVISOR_SCMI_CLOCK_RATE_GET;
    a.zone_id = 2;
    a.u.clock_rate_info.clock_id = id;
    if (clk_ioctl(fd, &a) == 0)
        printf("rate_after id=%u rate=%llu\n", id,
               (unsigned long long)a.u.clock_rate_info.rate);
    else
        perror("get_rate2");

    close(fd);
    return 0;
}

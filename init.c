#include <unistd.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/socket.h>
#include <sys/ioctl.h>
#include <net/if.h>
#include <net/route.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <fcntl.h>
#include <string.h>
#include <errno.h>
#include <stdlib.h>
#include <stdio.h>

#define MAX_KEYS 16
#define MAX_LINE 256

typedef struct {
    char section[32];
    char key[32];
    char value[128];
} kv_pair;

static char config_path[64] = "/etc/dockeros/config.ini";

static void fail(const char *msg) {
    const char prefix[] = "init fatal: ";
    write(2, prefix, strlen(prefix));
    write(2, msg, strlen(msg));
    write(2, "\n", 1);
    _exit(1);
}

/* Trim leading/trailing whitespace in-place, return pointer to trimmed string */
static char *trim(char *s) {
    while (*s == ' ' || *s == '\t') s++;
    if (*s == 0) return s;
    char *end = s + strlen(s) - 1;
    while (end > s && (*end == ' ' || *end == '\t' || *end == '\n' || *end == '\r'))
        *end-- = 0;
    return s;
}

/* Parse simple INI file into key-value pairs. Returns count of pairs. */
static int parse_ini(const char *path, kv_pair *pairs, int max_pairs) {
    FILE *f = fopen(path, "r");
    if (!f) return 0;

    char line[MAX_LINE];
    int count = 0;
    char current_section[32] = "";

    while (fgets(line, sizeof(line), f) && count < max_pairs) {
        char *s = trim(line);

        /* skip empty lines and comments */
        if (*s == 0 || *s == '#' || *s == ';') continue;

        /* section header */
        if (*s == '[') {
            char *end = strchr(s, ']');
            if (end) {
                *end = 0;
                strncpy(current_section, s + 1, sizeof(current_section) - 1);
            }
            continue;
        }

        /* key=value */
        char *eq = strchr(s, '=');
        if (!eq) continue;
        *eq = 0;

        if (count < max_pairs) {
            strncpy(pairs[count].section, current_section, sizeof(pairs[count].section) - 1);
            strncpy(pairs[count].key, trim(s), sizeof(pairs[count].key) - 1);
            strncpy(pairs[count].value, trim(eq + 1), sizeof(pairs[count].value) - 1);
            count++;
        }
    }

    fclose(f);
    return count;
}

/* Look up a key in the current section. Returns value or empty string. */
static const char *get_kv(const kv_pair *pairs, int count, const char *section, const char *key) {
    for (int i = 0; i < count; i++) {
        if (strcmp(pairs[i].section, section) == 0 && strcmp(pairs[i].key, key) == 0)
            return pairs[i].value;
    }
    return "";
}

int main() {
    if (setenv("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", 1) < 0)
        fail("setenv PATH");

    /* base mounts */
    if (mount("proc", "/proc", "proc", 0, "") < 0) fail("mount proc");
    if (mount("sysfs", "/sys", "sysfs", 0, "") < 0) fail("mount sysfs");
    if (mount("devtmpfs", "/dev", "devtmpfs", 0, "") < 0 && errno != EBUSY) fail("mount devtmpfs");

    /* make root writable */
    if (mount("/", "/", NULL, MS_REMOUNT, NULL) < 0) fail("remount / rw");

    /* tmpfs userspace */
    if (mount("tmpfs", "/run", "tmpfs", 0, "size=64M") < 0) fail("mount /run");
    if (mount("tmpfs", "/tmp", "tmpfs", 0, "size=64M") < 0) fail("mount /tmp");

    /* enable ip forwarding */
    {
        /* 1. Immediate activation: apply to the running kernel via /proc */
        int fd = open("/proc/sys/net/ipv4/ip_forward", O_WRONLY);
        if (fd >= 0) {
            write(fd, "1", 1);
            close(fd);
        }

        /* 2. Persistence: mimic 'echo ... >> /etc/sysctl.d/enable-ip-forward.conf' */
        /* Ensure the directory exists first */
        mkdir("/etc/sysctl.d", 0755);

        /* O_APPEND mimics '>>', O_CREAT ensures the file is created if missing */
        int conf_fd = open("/etc/sysctl.d/enable-ip-forward.conf", O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (conf_fd >= 0) {
            write(conf_fd, "net.ipv4.ip_forward=1\n", 22);
            close(conf_fd);
        }
    }

    /* load br_netfilter */
    {
        int fd = open("/lib/modules/br_netfilter.ko", O_RDONLY);
        if (fd >= 0) {
            syscall(SYS_finit_module, fd, "", 0);
            close(fd);
        } else {
            int sfd = open("/proc/sys/net/bridge/bridge-nf-call-iptables", O_WRONLY);
            if (sfd < 0)
                mount("br_netfilter", "br_netfilter", "br_netfilter", 0, "");
            else
                close(sfd);
        }
    }

    /* bring up loopback */
    {
        int fd = socket(AF_INET, SOCK_DGRAM, 0);
        if (fd >= 0) {
            struct ifreq ifr;
            memset(&ifr, 0, sizeof(ifr));
            strncpy(ifr.ifr_name, "lo", IFNAMSIZ);
            ifr.ifr_flags = IFF_UP | IFF_LOOPBACK | IFF_RUNNING;
            ioctl(fd, SIOCSIFFLAGS, &ifr);
            close(fd);
        }
    }

    /* load config */
    kv_pair kv[MAX_KEYS];
    int kv_count = parse_ini(config_path, kv, MAX_KEYS);

    const char *iface   = get_kv(kv, kv_count, "network", "interface");
    const char *ip_addr = get_kv(kv, kv_count, "network", "ip");
    const char *nm      = get_kv(kv, kv_count, "network", "netmask");
    const char *gw      = get_kv(kv, kv_count, "network", "gateway");
    const char *dev     = get_kv(kv, kv_count, "docker", "device");

    if (*iface == 0) strcpy(iface, "eth0");
    if (*ip_addr == 0) strcpy((char *)ip_addr, "10.0.2.15");
    if (*nm == 0) strcpy((char *)nm, "255.255.255.0");
    if (*gw == 0) strcpy((char *)gw, "10.0.2.2");
    if (*dev == 0) strcpy((char *)dev, "/dev/sda3");

    /* bring up network interface from config */
    {
        int fd = socket(AF_INET, SOCK_DGRAM, 0);
        if (fd < 0) fail("socket");

        /* ip link set <iface> up */
        {
            struct ifreq ifr;
            memset(&ifr, 0, sizeof(ifr));
            strncpy(ifr.ifr_name, iface, IFNAMSIZ - 1);
            ifr.ifr_flags = IFF_UP | IFF_RUNNING;
            ioctl(fd, SIOCSIFFLAGS, &ifr);
        }

        /* ip addr add <ip> dev <iface> */
        {
            struct ifreq ifr;
            memset(&ifr, 0, sizeof(ifr));
            strncpy(ifr.ifr_name, iface, IFNAMSIZ - 1);
            struct sockaddr_in *addr = (struct sockaddr_in *)&ifr.ifr_addr;
            addr->sin_family = AF_INET;
            inet_pton(AF_INET, ip_addr, &addr->sin_addr);
            ioctl(fd, SIOCSIFADDR, &ifr);
        }

        /* netmask */
        {
            struct ifreq ifr;
            memset(&ifr, 0, sizeof(ifr));
            strncpy(ifr.ifr_name, iface, IFNAMSIZ - 1);
            struct sockaddr_in *addr = (struct sockaddr_in *)&ifr.ifr_netmask;
            addr->sin_family = AF_INET;
            inet_pton(AF_INET, nm, &addr->sin_addr);
            ioctl(fd, SIOCSIFNETMASK, &ifr);
        }

        close(fd);

        /* default route via gateway */
        int rfd = socket(AF_INET, SOCK_DGRAM, 0);
        if (rfd >= 0) {
            struct rtentry route;
            memset(&route, 0, sizeof(route));
            struct sockaddr_in *gw_addr = (struct sockaddr_in *)&route.rt_gateway;
            gw_addr->sin_family = AF_INET;
            inet_pton(AF_INET, gw, &gw_addr->sin_addr);
            route.rt_flags = RTF_UP | RTF_GATEWAY;
            ioctl(rfd, SIOCADDRT, &route);
            close(rfd);
        }
    }

    /* cgroups v1 */
    if (mount("cgroup_root", "/sys/fs/cgroup", "tmpfs", 0, "mode=755") < 0) fail("mount cgroup tmpfs");
    const char *controllers[] = {
        "cpuset", "cpu", "cpuacct", "blkio", "memory",
        "devices", "freezer", "pids", "net_cls", NULL
    };
    for (int i = 0; controllers[i]; i++) {
        char path[64];
        snprintf(path, sizeof(path), "/sys/fs/cgroup/%s", controllers[i]);
        mkdir(path, 0755);
        if (mount(controllers[i], path, "cgroup", 0, controllers[i]) < 0) {
            const char *warn = "warn: failed to mount cgroup controller: ";
            write(2, warn, strlen(warn));
            write(2, controllers[i], strlen(controllers[i]));
            write(2, "\n", 1);
        }
    }

    /* docker storage: retry mount */
    for (int i = 0; i < 10; i++) {
        if (mount(dev, "/var/lib/docker", "ext4", 0, "") == 0)
            goto start_services;
        sleep(1);
    }
    fail(dev);

start_services:
    /* start containerd */
    pid_t containerd_pid = fork();
    if (containerd_pid < 0) fail("fork containerd");
    if (containerd_pid == 0) {
        char *argv[] = { "/usr/bin/containerd", NULL };
        execv(argv[0], argv);
        fail("execv /usr/bin/containerd");
    }

    sleep(2);

    /* exec into dockerd */
    char *dockerd_argv[] = {
        "/sbin/dockerd",
        "--config-file=/etc/docker/daemon.json",
        NULL
    };
    execv(dockerd_argv[0], dockerd_argv);
    fail("execv /sbin/dockerd");
}

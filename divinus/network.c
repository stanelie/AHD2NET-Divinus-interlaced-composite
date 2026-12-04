#include "exmachina.h"
#include "network.h"

char configured = 0;
struct mdnsd *mdns = {0};
NetInfo netinfo;

void network_init(void) {
    if (configured) return;

    struct utsname uts;
    if (uname(&uts) == -1) {
        HAL_DANGER("network", "Failed to get system information!\n");
        return;
    }
    strcpy(netinfo.host, uts.nodename);

    struct ifaddrs *ifa, *ifaddr;
    if (getifaddrs(&ifaddr) == -1) {
        HAL_DANGER("network", "Failed to get network interfaces!\n");
        return;
    }

    for (ifa = ifaddr; ifa; ifa = ifa->ifa_next) {
        if (netinfo.count >= 3) break;
        if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
        if (ifa->ifa_flags & IFF_LOOPBACK) continue;
        struct sockaddr_in *addr = (struct sockaddr_in *)ifa->ifa_addr;
        strcpy(netinfo.intf[netinfo.count], ifa->ifa_name);
        inet_ntop(AF_INET, &addr->sin_addr.s_addr,
            netinfo.ipaddr[netinfo.count], sizeof(*netinfo.ipaddr));
        HAL_INFO("network", "Interface %s has address %s\n",
            netinfo.intf[netinfo.count], netinfo.ipaddr[netinfo.count]);
        netinfo.count++;
    }
    freeifaddrs(ifaddr);

    configured = 1;
}

static pthread_mutex_t mdns_mtx = PTHREAD_MUTEX_INITIALIZER;

/* The responder can fail to come up at boot -- no route to the multicast
   group yet, say -- and used to stay down until the next restart, leaving
   the unit undiscoverable. Keep trying for two minutes. */
static void *mdns_retry_thread(void *arg) {
    (void)arg;
    for (int i = 0; i < 60 && keepRunning && !mdns; i++) {
        sleep(2);
        if (mdns_start() == EXIT_SUCCESS) {
            HAL_INFO("mdns", "Started on retry %d\n", i + 1);
            exmachina_mdns_ready();
            break;
        }
    }
    return NULL;
}

int network_start(void) {
    network_init();
    if (!configured)
        return EXIT_FAILURE;

    if (app_config.mdns_enable && mdns_start() != EXIT_SUCCESS) {
        pthread_t t;
        if (!pthread_create(&t, NULL, mdns_retry_thread, NULL))
            pthread_detach(t);
    }

    if (app_config.onvif_enable)
        start_onvif();

    exmachina_start();

    return EXIT_SUCCESS;
}

void network_stop(void) {
    exmachina_stop();

    if (app_config.mdns_enable)
        mdns_stop();

    if (app_config.onvif_enable)
        stop_onvif();
}

int mdns_start(void) {
    char hostname[71];

    pthread_mutex_lock(&mdns_mtx);
    if (mdns) {                       /* already up (retry thread vs. a toggle) */
        pthread_mutex_unlock(&mdns_mtx);
        return EXIT_SUCCESS;
    }

    mdnsd_set_interface(htonl(ip_to_int(netinfo.ipaddr[0])));
    if (!(mdns = mdnsd_start())) {
        pthread_mutex_unlock(&mdns_mtx);
        HAL_ERROR("mdns", "Failed to start mDNS server!\n");
    }

    strcpy(hostname, netinfo.host);
    strcat(hostname, ".local");
    mdnsd_set_hostname(mdns, hostname, htonl(ip_to_int(netinfo.ipaddr[0])));

    for (char i = 0; i < netinfo.count; i++) {
        struct rr_entry *entry = NULL;
        HAL_INFO("mdns", "Adding an A entry for IP %s...\n", netinfo.ipaddr[i]);
        entry = rr_create_a(create_nlabel(hostname), htonl(ip_to_int(netinfo.ipaddr[i])));
        mdnsd_add_rr(mdns, entry);
    }

    pthread_mutex_unlock(&mdns_mtx);
    return EXIT_SUCCESS;
}

void mdns_stop(void) {
    pthread_mutex_lock(&mdns_mtx);
    if (mdns)
        mdnsd_stop(mdns);

    mdns = NULL;
    pthread_mutex_unlock(&mdns_mtx);
}

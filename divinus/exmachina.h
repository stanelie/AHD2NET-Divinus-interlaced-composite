#pragma once

#define EXM_PORT 5054

/* At boot: start the ExMachino TCP server and its mDNS _epoccam._tcp advert,
   unless the config has epoccam:enable off. */
int exmachina_start(void);

/* Close the listener and any viewer (shutdown). */
void exmachina_stop(void);

/* Switch it on or off while running: opens/closes the listener and adds/removes
   the mDNS advert. The caller updates app_config and saves it. */
void exmachina_set_enabled(int on);

/* The mDNS responder started late (it can fail at boot); advertise now. */
void exmachina_mdns_ready(void);

/* "off", "listening" or "viewer connected". */
const char *exmachina_status(void);

/* Feed one H.264 NAL (with Annex-B start code) to the connected viewer. */
void exmachina_send_nal(unsigned char *data, unsigned int len, int nal_type);

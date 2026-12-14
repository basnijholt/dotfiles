// Focus an existing window by app ID, without searching window titles.
// COSMIC v1 sends app IDs on the handle itself, before the initial sync.
#include <string.h>
#include <strings.h>
#include <wayland-client.h>
#include "info.h"
#include "manager.h"

static struct wl_seat *seat;
static struct zcosmic_toplevel_manager_v1 *manager;
static struct zcosmic_toplevel_handle_v1 *match;
static char **ids;

static int event(const void *unused, void *object, uint32_t opcode,
                 const struct wl_message *message, union wl_argument *args) {
    if (!strcmp(message->name, "toplevel")) {
        wl_proxy_add_dispatcher((struct wl_proxy *)args[0].o, event, NULL, NULL);
    } else if (!strcmp(message->name, "app_id") && !match) {
        for (char **id = ids; *id; ++id)
            if (args[0].s && !strcasecmp(*id, args[0].s)) match = object;
    } else if (!strcmp(message->name, "closed") && object == match) {
        match = NULL;
    }
    return 0;
}

static void global(void *data, struct wl_registry *registry, uint32_t id,
                   const char *iface, uint32_t version) {
    if (!strcmp(iface, "wl_seat") && !seat) {
        seat = wl_registry_bind(registry, id, &wl_seat_interface, 1);
        wl_proxy_add_dispatcher((struct wl_proxy *)seat, event, NULL, NULL);
    } else if (!strcmp(iface, "zcosmic_toplevel_manager_v1")) {
        manager = wl_registry_bind(registry, id, &zcosmic_toplevel_manager_v1_interface, 1);
        wl_proxy_add_dispatcher((struct wl_proxy *)manager, event, NULL, NULL);
    } else if (!strcmp(iface, "zcosmic_toplevel_info_v1")) {
        struct wl_proxy *info = wl_registry_bind(registry, id, &zcosmic_toplevel_info_v1_interface, 1);
        wl_proxy_add_dispatcher(info, event, NULL, NULL);
    }
}
static void removed(void *data, struct wl_registry *r, uint32_t id) {}

int main(int argc, char **argv) {
    if (argc < 2) return 2;
    ids = argv + 1;
    struct wl_display *d = wl_display_connect(NULL);
    if (!d) return 2;
    const struct wl_registry_listener listener = {global, removed};
    wl_registry_add_listener(wl_display_get_registry(d), &listener, NULL);
    if (wl_display_roundtrip(d) < 0 || wl_display_roundtrip(d) < 0 || !manager || !seat) return 2;
    if (!match) return 1;
    zcosmic_toplevel_manager_v1_activate(manager, match, seat);
    int status = wl_display_roundtrip(d) < 0 ? 2 : 0;
    wl_display_disconnect(d);
    return status;
}

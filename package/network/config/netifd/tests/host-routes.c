// SPDX-License-Identifier: GPL-2.0-only
/*
 * Compile against the prepared netifd tree and its development headers.
 * The test uses libubox and simulates kernel route operations.
 *
 * cc -I"$NETIFD_DIR" -Os -ffunction-sections -fdata-sections host-routes.c \
 *    -Wl,--gc-sections -lubox -o host-routes
 */
#include "proto-ext.c"
#include "interface-ip.c"
#include <assert.h>

struct vlist_tree interfaces;
static struct interface wan, tunnel;
static bool installed;
static unsigned int writes;

/* The route and its exception replace one entry in the main table. */
int system_add_route(struct device *dev, struct device_route *route)
{
	if (route->mask) {
		installed = true;
		writes++;
	}
	return 0;
}

int system_del_route(struct device *dev, struct device_route *route)
{
	if (route->mask) {
		assert(installed);
		installed = false;
		writes++;
	}
	return 0;
}

time_t system_get_rtime(void) { return 900; }
bool device_ipv6_enabled(const struct device *dev) { return true; }
void interface_set_available(struct interface *iface, bool available) { iface->available = available; }
void interface_add_user(struct interface_user *user, struct interface *iface) { user->iface = iface; }
void interface_remove_user(struct interface_user *user) { user->iface = NULL; }

static void init_state(struct proto_ext_state *state)
{
	tunnel.state = IFS_SETUP;
	state->proto.iface = &tunnel;
	INIT_LIST_HEAD(&state->deps);
	INIT_LIST_HEAD(&state->retired_deps);
}

static void add_peer(struct proto_ext_state *state, const char *endpoint)
{
	struct blob_attr *tb[__NOTIFY_LAST];
	struct blob_buf buf = {};

	blob_buf_init(&buf, 0);
	blobmsg_add_string(&buf, "host", endpoint);
	blobmsg_parse_attr(notify_attr, __NOTIFY_LAST, tb, buf.head);
	assert(!proto_ext_add_host_dependency(state, tb));
	blob_buf_free(&buf);
	assert(wan.host_routes.avl.count == 1);
}

static struct device_route *make_route(bool v6, const char *endpoint)
{
	struct device_route *route = calloc(1, sizeof(*route));

	assert(route);
	route->flags = v6 ? DEVADDR_INET6 : DEVADDR_INET4;
	if (endpoint) {
		route->mask = v6 ? 128 : 32;
		assert(inet_pton(v6 ? AF_INET6 : AF_INET, endpoint, &route->addr) == 1);
		route->valid_until = 899;
	}
	return route;
}

static struct device_route *add_route(bool v6, const char *endpoint)
{
	struct device_route *route = make_route(v6, endpoint);

	vlist_add(&wan.proto_ip.route, &route->node, route);
	return route;
}

static void run(bool v6, const char *endpoint)
{
	struct proto_ext_state a = {}, b = {};
	struct device_route *def;
	unsigned int before;

	init_state(&a);
	init_state(&b);
	def = add_route(v6, NULL);
	add_peer(&a, endpoint);
	assert(installed);
	before = writes;
	proto_ext_retire_host_dep(&a);
	interface_ip_valid_until_handler(&valid_until_timeout);
	add_peer(&a, endpoint);
	proto_ext_release_retired(&a);
	add_peer(&b, endpoint);
	proto_ext_clear_host_dep(&a);
	interface_ip_valid_until_handler(&valid_until_timeout);
	assert(installed && writes == before);

	/* A WAN update can replace the route without detaching its users. */
	add_route(v6, endpoint);
	interface_host_routes_refresh(&wan, 0);
	before = writes;
	interface_ip_valid_until_handler(&valid_until_timeout);
	assert(installed && writes == before + 2);
	vlist_delete(&wan.proto_ip.route, &def->node);
	interface_host_routes_refresh(&wan, 0);
	assert(!installed);
	add_route(v6, NULL);
	interface_host_routes_refresh(&wan, 0);
	assert(installed);
	proto_ext_clear_host_dep(&b);
	interface_ip_valid_until_handler(&valid_until_timeout);
	assert(!installed && !wan.host_routes.avl.count);

	/* A dependency may borrow an existing host route, never own it. */
	add_route(v6, endpoint);
	before = writes;
	add_peer(&a, endpoint);
	proto_ext_clear_host_dep(&a);
	interface_host_routes_refresh(&wan, 0);
	assert(installed && writes == before && !wan.host_routes.avl.count);
	vlist_flush_all(&wan.proto_ip.route);
	assert(!installed);
}

static void address_update(struct vlist_tree *tree, struct vlist_node *node,
			   struct vlist_node *old)
{
}

static void takeover(bool v6, const char *endpoint, bool late)
{
	struct proto_ext_state state = {};
	struct device_route *route;
	unsigned int before;

	init_state(&state);
	add_route(v6, NULL);
	if (late) {
		add_peer(&state, endpoint);
		proto_ext_clear_host_dep(&state);
		assert(installed);
	}

	route = make_route(v6, endpoint);
	route->valid_until = 1000;
	if (!v6) {
		/* DHCP uses the WAN address as the preferred IPv4 source. */
		route->sourcemask = 32;
		assert(inet_pton(AF_INET, "192.0.2.2", &route->source) == 1);
	}
	vlist_add(&wan.proto_ip.route, &route->node, route);
	before = writes;
	if (!late) {
		add_peer(&state, endpoint);
		proto_ext_clear_host_dep(&state);
	}
	interface_ip_valid_until_handler(&valid_until_timeout);
	assert(installed && writes == before && !wan.host_routes.avl.count);
	vlist_flush_all(&wan.proto_ip.route);
	assert(!installed);
}

static void tunnel_down(struct interface_proto_state *proto, enum interface_proto_event ev)
{
	assert(ev == IFPEV_DOWN);
	proto->iface->state = IFS_DOWN;
}

static void stopped(bool v6, const char *endpoint)
{
	struct proto_ext_state state = {};
	struct proto_ext_dep *dep;
	unsigned int before;

	init_state(&state);
	add_route(v6, NULL);
	add_peer(&state, endpoint);
	dep = list_first_entry(&state.deps, struct proto_ext_dep, list);
	tunnel.state = IFS_TEARDOWN;
	tunnel.autostart = false;
	state.sm = S_TEARDOWN;
	state.proto.proto_event = tunnel_down;
	proto_ext_task_finish(&state, NULL);
	assert(tunnel.state == IFS_DOWN);
	interface_ip_valid_until_handler(&valid_until_timeout);
	assert(!installed);
	before = writes;
	wan.state = IFS_DOWN;
	dep->dep.cb(&dep->dep, &wan, IFEV_DOWN);
	assert(!dep->dep.iface && !tunnel.available);
	vlist_flush_all(&wan.proto_ip.route);
	wan.state = IFS_UP;
	dep->dep.cb(&dep->dep, &wan, IFEV_UP);
	assert(!dep->dep.iface && !tunnel.available);
	add_route(v6, NULL);
	dep->dep.cb(&dep->dep, &wan, IFEV_UPDATE);
	interface_ip_valid_until_handler(&valid_until_timeout);
	assert(dep->dep.iface == &wan && tunnel.available);
	assert(!installed && writes == before && !wan.host_routes.avl.count);

	proto_ext_clear_host_dep(&state);
	tunnel.state = IFS_SETUP;
	add_peer(&state, endpoint);
	assert(installed);
	proto_ext_clear_host_dep(&state);
	interface_ip_valid_until_handler(&valid_until_timeout);
	assert(!installed);
	vlist_flush_all(&wan.proto_ip.route);
}

static void priority(bool v6, const char *endpoint, int metric)
{
	struct proto_ext_state state = {};
	struct device_route *other, *host;
	int implicit = v6 ? IP6_RT_PRIO_USER : 0;

	init_state(&state);
	add_route(v6, NULL);
	other = make_route(v6, NULL);
	other->flags |= DEVROUTE_METRIC;
	other->metric = metric;
	vlist_add(&wan.proto_ip.route, &other->node, other);

	add_peer(&state, endpoint);
	host = avl_first_element(&wan.host_routes.avl, host, node.avl);
	assert(host && host->metric == (metric < implicit ? metric : implicit));
	vlist_delete(&wan.proto_ip.route, &other->node);
	interface_host_routes_refresh(&wan, 0);
	assert(wan.host_routes.avl.count == 1);
	host = avl_first_element(&wan.host_routes.avl, host, node.avl);
	assert(host && host->metric == implicit);
	proto_ext_clear_host_dep(&state);
	interface_ip_valid_until_handler(&valid_until_timeout);
	assert(!installed && !wan.host_routes.avl.count);
	vlist_flush_all(&wan.proto_ip.route);
}

static void connected(bool v6, const char *endpoint, const char *local)
{
	struct proto_ext_state state = {};
	struct device_addr addr = {
		.flags = v6 ? DEVADDR_INET6 : DEVADDR_INET4,
		.mask = v6 ? 65 : 25,
		.enabled = true,
	};
	struct device_route *exact;

	init_state(&state);
	assert(inet_pton(v6 ? AF_INET6 : AF_INET, local, &addr.addr) == 1);
	vlist_add(&wan.proto_ip.addr, &addr.node, &addr);
	add_route(v6, NULL);
	exact = add_route(v6, endpoint);
	add_peer(&state, endpoint);
	assert(installed);
	addr.mask--;
	interface_host_routes_refresh(&wan, 0);
	assert(installed);
	interface_ip_valid_until_handler(&valid_until_timeout);
	assert(!installed);
	addr.mask++;
	interface_host_routes_refresh(&wan, 0);
	assert(installed);

	exact = add_route(v6, endpoint);
	interface_host_routes_refresh(&wan, 0);
	addr.mask--;
	interface_host_routes_refresh(&wan, 0);
	assert(installed);
	vlist_delete(&wan.proto_ip.route, &exact->node);
	interface_host_routes_refresh(&wan, 0);
	assert(!installed);
	proto_ext_clear_host_dep(&state);
	interface_ip_valid_until_handler(&valid_until_timeout);
	add_peer(&state, endpoint);
	assert(!installed);
	addr.valid_until = 899;
	interface_ip_valid_until_handler(&valid_until_timeout);
	assert(installed);
	proto_ext_clear_host_dep(&state);
	interface_ip_valid_until_handler(&valid_until_timeout);
	assert(!installed && !wan.host_routes.avl.count);
	vlist_flush_all(&wan.proto_ip.route);
}

int main(void)
{
	wan.name = "wan";
	wan.state = IFS_UP;
	wan.proto_ip.iface = &wan;
	wan.proto_ip.enabled = true;
	tunnel.name = "wg";
	vlist_init(&interfaces, avl_strcmp, NULL);
	vlist_init(&wan.proto_ip.route, route_cmp, interface_update_proto_route);
	vlist_init(&wan.host_routes, host_route_cmp, interface_update_host_route);
	vlist_init(&wan.proto_ip.addr, addr_cmp, address_update);
	vlist_init(&wan.config_ip.addr, addr_cmp, NULL);
	vlist_init(&wan.config_ip.route, route_cmp, NULL);
	vlist_init(&wan.proto_ip.prefix, prefix_cmp, NULL);
	wan.node.avl.key = wan.name;
	assert(!avl_insert(&interfaces.avl, &wan.node.avl));
	run(false, "192.0.2.1");
	run(true, "2001:db8::1");
	takeover(false, "192.0.2.1", false);
	takeover(false, "192.0.2.1", true);
	takeover(true, "2001:db8::1", true);
	stopped(false, "192.0.2.1");
	stopped(true, "2001:db8::1");
	priority(false, "192.0.2.1", 10);
	priority(true, "2001:db8::1", 10);
	priority(true, "2001:db8::1", 2048);
	connected(false, "192.0.2.200", "192.0.2.2");
	connected(true, "2001:db8::8000:0:0:1", "2001:db8::2");
	return 0;
}

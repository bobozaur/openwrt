let libubus = require("ubus");
import * as uloop from "uloop";
import * as nl80211 from "nl80211";
import { open, readfile, access } from "fs";
import { wdev_remove, is_equal, vlist_new, phy_is_fullmac, phy_open, wdev_set_radio_mask, wdev_set_up, macaddr_keep, macaddr_sync, macaddr_sync_defer, macaddr_sync_entry, macaddr_release_defer, mld_prev_match } from "common";

let ubus = libubus.connect(null, 60);

function ex_handler(e)
{
	e = split(`${e}\n${e.stacktrace[0].context}`, '\n');
	for (let line in e)
		hostapd.printf(line);
	return libubus.STATUS_UNKNOWN_ERROR;
}
libubus.guard(ex_handler);

hostapd.data.config = {};
hostapd.data.pending_config = {};
hostapd.data.apsta_freq = {};
hostapd.data.apsta_stopped = {};
hostapd.data.apsta_pending = {};
hostapd.data.apsta_sequence = 0;

hostapd.data.file_fields = {
	vlan_file: true,
	wpa_psk_file: true,
	wpa_psk_file_static: true,
	sae_password_file: true,
	rxkh_file: true,
	accept_mac_file: true,
	deny_mac_file: true,
	eap_user_file: true,
	ca_cert: true,
	server_cert: true,
	server_cert2: true,
	private_key: true,
	private_key2: true,
	dh_file: true,
	eap_sim_db: true,
};

hostapd.data.iface_fields = {
	ft_iface: true,
	upnp_iface: true,
	snoop_iface: true,
	bridge: true,
	iapp_interface: true,
};

hostapd.data.bss_info_fields = {
	// radio
	hw_mode: true,
	channel: true,
	ieee80211ac: true,
	ieee80211ax: true,

	// bss
	bssid: true,
	ssid: true,
	wpa: true,
	wpa_key_mgmt: true,
	wpa_pairwise: true,
	auth_algs: true,
	ieee80211w: true,
	owe_transition_ifname: true,
};

hostapd.data.mld = {};
hostapd.data.dpp_hooks = {};
hostapd.data.station_macaddr = {};
let iface_config_remove;

function iface_remove(cfg)
{
	if (!cfg || !cfg.bss || !cfg.bss[0] || !cfg.bss[0].ifname)
		return;

	for (let bss in cfg.bss)
		if (!bss.mld_ap)
			wdev_remove(bss.ifname);
}

function iface_gen_config(config, start_disabled)
{
	let str = `data:
${join("\n", config.radio.data)}
channel=${config.radio.channel}
`;

	for (let i = 0; i < length(config.bss); i++) {
		let bss = config.bss[i];
		let type = i > 0 ? "bss" : "interface";
		let nasid = bss.nasid ?? replace(bss.bssid, ":", "");
		let bssid = bss.bssid;
		if (bss.mld_ap)
			bssid += "\nmld_addr=" + bss.mld_bssid;
		str += `
${type}=${bss.ifname}
bssid=${bssid}
${join("\n", bss.data)}
nas_identifier=${nasid}
`;
		if (start_disabled)
			str += `
start_deferred=1
`;
	}

	return str;
}

function iface_freq_info(iface, config, params)
{
	// A completed station or CSA supplies its negotiated channel definition.
	// AP configuration is only the fallback when that information is absent.
	if (params.chandef) {
		if (params.chandef.frequency != params.frequency)
			return null;
		return { ...params.chandef };
	}

	let freq = params.frequency;
	if (!freq)
		return null;

	let sec_offset = params.sec_chan_offset;
	if (sec_offset != -1 && sec_offset != 1)
		sec_offset = 0;

	let width = 0;
	for (let line in config.radio.data) {
		if (!sec_offset && match(line, /^ht_capab=.*HT40/)) {
			sec_offset = null; // auto-detect
			continue;
		}

		let val = match(line, /^(vht_oper_chwidth|he_oper_chwidth)=(\d+)/);
		if (!val)
			continue;

		val = int(val[2]);
		if (val > width)
			width = val;
	}

	if (freq < 4000)
		width = 0;

	/*
	 * 6 GHz has no HT Operation IE, so the secondary channel offset cannot
	 * be derived the usual way. For wide channels pass a null offset so the
	 * C helper auto-derives it and computes the segment centre frequency; a
	 * 0 offset would make it skip the centre calculation.
	 */
	if (freq > 5925 && width > 0 && sec_offset == 0)
		sec_offset = null;

	return hostapd.freq_info(freq, sec_offset, width);
}

function apsta_release(tx)
{
	tx.release = ubus.defer('wpa_supplicant', 'phy_transition', {
		phy: tx.peer, owner: tx.phy, token: tx.token, action: 'cancel',
	}, (ret) => {
		delete tx.release;
		if (ret && ret != libubus.STATUS_NOT_FOUND)
			hostapd.printf(`STA release on ${tx.peer} was not acknowledged; owner lease remains bounded`);
	});
}

function apsta_cancel(phy, stop)
{
	let tx = hostapd.data.apsta_pending[phy];
	if (!tx)
		return;
	delete hostapd.data.apsta_pending[phy];
	tx.canceled = true;
	if (tx.timer)
		tx.timer.cancel();
	if (stop && tx.iface && hostapd.interfaces[phy] == tx.iface)
		tx.iface.stop();
	// The remote pause may have completed even if its acknowledgment was lost.
	apsta_release(tx);
}

function apsta_fail(tx, reason)
{
	if (hostapd.data.apsta_pending[tx.phy] != tx)
		return;
	hostapd.printf(`AP/STA transition on ${tx.phy} failed: ${reason}`);
	// An independently selected fallback channel remains usable when
	// station creation fails. A following AP still requires its peer.
	let keep = tx.phase == 'resuming' && !tx.follow && !tx.target &&
		tx.iface && hostapd.interfaces[tx.phy] == tx.iface &&
		tx.iface.channel_status()?.ready;
	apsta_cancel(tx.phy, !keep);
}

function apsta_deadline(tx, milliseconds)
{
	if (tx.timer)
		tx.timer.cancel();
	tx.timer = uloop.timer(milliseconds, () => apsta_fail(tx, 'completion timeout'));
	if (tx.paused)
		tx.lease = ubus.defer('wpa_supplicant', 'phy_transition', {
			phy: tx.peer, owner: tx.phy, token: tx.token, action: 'renew',
			lease_ms: milliseconds + 5000,
		}, (ret) => {
			delete tx.lease;
			if (ret)
				apsta_fail(tx, 'STA pause lease rejected');
		});
}

function apsta_check(tx)
{
	if (!tx.iface || hostapd.data.apsta_pending[tx.phy] != tx ||
	    hostapd.interfaces[tx.phy] != tx.iface || tx.phase == 'pausing')
		return;
	let status = tx.iface.channel_status(tx.target);
	if (!status)
		return apsta_fail(tx, 'AP state unavailable');
	if (tx.phase == 'resuming') {
		if (!status.ready || (tx.target && !status.matches))
			apsta_fail(tx, 'AP permission changed during STA resume');
		return;
	}
	if (status.state == 'DFS') {
		if (tx.phase != 'cac') {
			tx.phase = 'cac';
			apsta_deadline(tx, (status.cac_time_ms || 600000) + 10000);
		}
		return;
	}
	if (status.state == 'DISABLED' || status.state == 'NO_IR')
		return apsta_fail(tx, `AP entered ${status.state}`);
	if (!status.ready)
		return;
	if (tx.target && !status.matches)
		return apsta_fail(tx, 'AP selected a different channel');
	tx.phase = 'resuming';
	apsta_deadline(tx, 30000);
	tx.defer = ubus.defer('wpa_supplicant', 'phy_transition', {
		phy: tx.peer, owner: tx.phy, token: tx.token, action: 'resume',
		frequency: tx.follow ? tx.target.frequency : 0,
	}, (ret) => {
		delete tx.defer;
		if (hostapd.data.apsta_pending[tx.phy] != tx)
			return;
		if (ret)
			return apsta_fail(tx, 'STA resume rejected');
		if (!tx.follow) {
			delete hostapd.data.apsta_pending[tx.phy];
			tx.timer.cancel();
		}
	});
}

function apsta_follow(phy, config, iface, target, follow, csa_count)
{
	let status = iface ? iface.channel_status(target) : {};
	if (!status)
		return false;
	let previous = hostapd.data.apsta_pending[phy];
	if (previous && previous.follow == follow && is_equal(previous.target, target))
		return true;
	apsta_cancel(phy, true);
	if (!previous && target && status.ready &&
	    status.needs_cac === false && !(csa_count != null && status.radar)) {
		if (csa_count != null) {
			// The native STA callback submits the single physical firmware
			// switch. Confirmed AP notifications refresh its beacons below.
			return true;
		}
		return iface.start(target);
	}
	let tx = {
		phy, peer: config.station_phy, iface, target, follow,
		token: `${hostapd.getpid()}:${++hostapd.data.apsta_sequence}`,
		phase: 'pausing', paused: false,
	};
	hostapd.data.apsta_pending[phy] = tx;
	apsta_deadline(tx, 10000);
	let request = {
		phy: tx.peer, owner: phy, token: tx.token, action: 'pause',
	};
	if (previous)
		request.replaces = previous.token;
	tx.defer = ubus.defer('wpa_supplicant', 'phy_transition', request, (ret, data) => {
		delete tx.defer;
		if (ret || data?.token != tx.token)
			return apsta_fail(tx, 'STA pause rejected');
		tx.paused = true;
		if (tx.canceled || hostapd.data.apsta_pending[phy] != tx) {
			apsta_release(tx);
			return;
		}
		// ACS can take longer than removing a STA. CAC supplies its own native
		// duration below; neither setup deadline establishes successful startup.
		apsta_deadline(tx, 120000);
		if (!tx.iface) {
			let inline = iface_gen_config(config, true);
			let ret = hostapd.add_iface(`bss_config=${phy}:${inline}`);
			tx.iface = hostapd.interfaces[phy];
			if (ret < 0 || !tx.iface)
				return apsta_fail(tx, 'AP creation rejected');
		}
		if (!tx.iface.stop())
			return apsta_fail(tx, 'AP stop rejected');
		tx.phase = 'starting';
		if (!tx.iface.start(tx.target))
			return apsta_fail(tx, 'AP start rejected');
		apsta_check(tx);
	});
	return true;
}

function iface_add(phy, config, phy_status)
{
	if (config.station_phy) {
		if (phy_status?.state == 'COMPLETED' && !phy_status.chandef)
			return false;
		// Interface initialization itself may enter ACS/CAC. Pause its peer
		// before creating the native AP, not merely before enabling beacons.
		return apsta_follow(phy, config, null, phy_status?.chandef ?? null,
			!!phy_status?.chandef);
	}
	let config_inline = iface_gen_config(config, !!phy_status);

	let bss = config.bss[0];
	let ret = hostapd.add_iface(`bss_config=${phy}:${config_inline}`);
	if (ret < 0)
		return false;

	if (!phy_status)
		return true;

	let iface = hostapd.interfaces[phy];
	if (iface && iface.start(iface_freq_info(iface, config, phy_status)))
		return true;

	// A failed native start still owns the added interface. Retire it before
	// the pending setup retries without the supplicant-provided channel.
	hostapd.remove_iface(phy);
	return false;
}

function bss_macaddr_name(group, bss)
{
	return group + "/" + bss.ifname;
}

// A link carries the MLD address where the configuration names it as its
// BSSID. A generated MLD address comes from radio 0 (mld_add_bss()).
function bss_mld_share(phydev, bss)
{
	if (!bss.mld_ap)
		return null;
	if (bss.bssid && bss.bssid == bss.mld_bssid)
		return bss.ifname;
	if (!phydev.radio && bss.default_macaddr &&
	    hostapd.data.mld[bss.ifname]?.default_macaddr)
		return bss.ifname;

	return null;
}

function bss_macaddr_args(phydev, config, bss)
{
	let data = {
		group: phydev.name,
		ifname: bss.ifname,
		share: bss_mld_share(phydev, bss),
		num_global: config.num_global_macaddr,
		macaddr_base: config.macaddr_base,
		mbssid: config.mbssid,
	};

	if (!bss.default_macaddr) {
		data.macaddr = bss.bssid;
		data.static = true;
	} else if (data.share) {
		data.macaddr = bss.mld_bssid;
	}

	return data;
}

function bss_macaddr_get(phydev, config, bss, prev)
{
	let ret = phydev.macaddr_get(ubus, "hostapd", bss_macaddr_name(phydev.name, bss),
				     bss_macaddr_args(phydev, config, bss));
	if (ret.macaddr)
		return ret.macaddr;

	let addr = ret.transport ? (bss.default_macaddr ? prev : bss.bssid) : null;
	hostapd.printf(`No MAC address from netifd for ${bss.ifname} on phy ${phydev.name}: ${ret.error}${addr ? ", using " + addr : ""}`);

	return addr;
}

function bss_macaddr_entry(phydev, bss, from)
{
	return phydev.macaddr_sync_entry(bss.bssid, {
		share: bss_mld_share(phydev, bss),
		static: !bss.default_macaddr,
		from,
	});
}

function iface_macaddr_options(config)
{
	return {
		num_global: config.num_global_macaddr,
		macaddr_base: config.macaddr_base,
		mbssid: config.mbssid,
	};
}

function iface_macaddr_prune(name, config)
{
	let names = map(config?.bss ?? [], (bss) => bss_macaddr_name(name, bss));

	macaddr_sync_defer(ubus, "hostapd", name, macaddr_keep(names),
			   iface_macaddr_options(config ?? {}));
}

function iface_macaddr_sync(phydev, config)
{
	let list = {};

	for (let bss in config.bss)
		list[bss_macaddr_name(phydev.name, bss)] = bss_macaddr_entry(phydev, bss);

	macaddr_sync_defer(ubus, "hostapd", phydev.name, list,
			   iface_macaddr_options(config));
}

// A channel-following AP and its station may expose separate wiphys for one
// physical radio. Reserve the AP's real BSS addresses in the station allocator
// before pending channel setup can resume that station. This is a separate
// hostapd group, so neither role's ordinary per-PHY prune discards the mirror.
function iface_station_macaddr_sync(name, config)
{
	let group = name + "/station";
	let list = {};
	if (config?.station_phy && config.station_phy != config.phy && length(config.bss)) {
		let addresses = {};
		for (let bss in config.bss) {
			if (!bss.bssid)
				return false;
			addresses[lc(bss.bssid)] = true;
		}
		let phydev = phy_open(config.phy, config.radio_idx);
		if (!phydev)
			return false;
		nl80211.error();
		let wdevs = phydev.wdev_list();
		if (nl80211.error())
			return false;
		// These aliases intentionally share a MAC, as in native netifd.
		let shared = [ nl80211.const.NL80211_IFTYPE_AP_VLAN,
			nl80211.const.NL80211_IFTYPE_MONITOR, nl80211.const.NL80211_IFTYPE_P2P_DEVICE ];
		for (let wdev in wdevs)
			if (index(shared, wdev.iftype) < 0 && wdev.mac)
				addresses[lc(wdev.mac)] = true;
		for (let address in addresses)
			list[group + "/" + address] =
				macaddr_sync_entry(config.station_phy, -1, address, { static: true });
	}
	if (!length(list) && !hostapd.data.station_macaddr[name])
		return true;

	// A refused sync can have applied other entries. Retain ownership until
	// an empty sync is acknowledged, including after transport failure.
	hostapd.data.station_macaddr[name] = true;
	let result = macaddr_sync(ubus, "hostapd", group, list);
	let error = ubus.error();
	if (error || type(result) != "object" ||
	    type(result.refused) != "array" || length(result.refused)) {
		hostapd.printf(`Station MAC reservation failed on phy ${name}`);
		return false;
	}
	if (!length(list))
		delete hostapd.data.station_macaddr[name];
	return true;
}

function iface_station_macaddr_require(name, config)
{
	if (iface_station_macaddr_sync(name, config))
		return;
	// Keep AP addresses reserved until its pending work and live BSSes have
	// actually been removed. The existing ubus guard returns a native error.
	iface_config_remove(name, config);
	die(`Could not reserve station MAC addresses on phy ${name}\n`);
}

function iface_supplicant_start(phydev)
{
	ubus.defer("wpa_supplicant", "phy_set_state", {
		phy: hostapd.data.config[phydev.name]?.station_phy ?? phydev.phy,
		radio: phydev.radio ?? -1,
		stop: false,
	});
}

function __iface_pending_next(pending, state, ret, data)
{
	let config = pending.config;
	let phydev = pending.phydev;
	let phy = pending.phy;
	let bss = config.bss[0];

	if (pending.defer)
		pending.defer.abort();
	delete pending.defer;
	if (pending.timer)
		pending.timer.cancel();
	delete pending.timer;
	switch (state) {
	case "init":
		return "create_bss";
	case "create_bss":
		if (!bss.mld_ap) {
			let err = phydev.wdev_add(bss.ifname, {
				mode: "ap",
				macaddr: bss.bssid,
				radio: phydev.radio,
			});
			if (err) {
				hostapd.printf(`Failed to create ${bss.ifname} on phy ${phy}: ${err}`);
				if (config.station_phy)
					die(`Could not create AP interface ${bss.ifname} on phy ${phy}\n`);
				iface_supplicant_start(phydev);
				return null;
			}
		}

		pending.call("wpa_supplicant", "phy_status", {
			phy: config.station_phy ?? phydev.phy,
			radio: phydev.radio ?? -1,
		});
		return "check_phy";
	case "check_phy":
		let phy_status = data;
		if (phy_status && phy_status.state == "COMPLETED") {
			if (iface_add(phy, config, phy_status))
				return "done";

			hostapd.printf(`Failed to bring up phy ${phy} ifname=${bss.ifname} with supplicant provided frequency`);
		}
		if (config.station_phy) {
			// Keep the AP disabled until the physical owner has stopped STA.
			if (!iface_add(phy, config, { state: 'INACTIVE' }))
				die(`Could not add channel-following AP on phy ${phy}\n`);
			return 'done';
		}
		pending.call("wpa_supplicant", "phy_set_state", {
			phy: phydev.phy,
			radio: phydev.radio ?? -1,
			stop: true
		});
		return "wpas_stopped";
	case "wpas_stopped":
		if (!iface_add(phy, config))
			hostapd.printf(`hostapd.add_iface failed for phy ${phy} ifname=${bss.ifname}`);
		pending.call("wpa_supplicant", "phy_set_state", {
			phy: phydev.phy,
			radio: phydev.radio ?? -1,
			stop: false
		});
		return null;
	case "done":
	default:
		delete hostapd.data.pending_config[phy];
		break;
	}
}

function iface_pending_next(ret, data)
{
	let pending = true;
	let cfg = this;

	while (pending) {
		try {
			this.next_state = __iface_pending_next(cfg, this.next_state, ret, data);
			if (!this.next_state) {
				__iface_pending_next(cfg, "done");
				return;
			}
		} catch(e) {
			hostapd.printf(`Exception: ${e}\n${e.stacktrace[0].context}`);
			if (cfg.config.station_phy) {
				cfg.error = `${e}`;
				cfg.abort();
				apsta_cancel(cfg.phy, true);
				hostapd.remove_iface(cfg.phy);
				iface_remove(cfg.config);
				// The persistent radio master can remain after BSS removal.
				// Keep its mirror until explicit reset or owner teardown.
			}
			return;
		}
		pending = !this.defer;
	}
}

function iface_pending_abort()
{
	this.next_state = "done";
	this.next();
}

function iface_pending_ubus_call(obj, method, arg)
{
	let ubus = hostapd.data.ubus;
	let pending = this;

	/* libubus can run this from inside a synchronous ubus call, so continue
	 * from the event loop */
	this.defer = ubus.defer(obj, method, arg, (ret, data) => {
		delete pending.defer;
		pending.timer = uloop.timer(0, () => {
			delete pending.timer;
			pending.next(ret, data);
		});
	});
}

const iface_pending_proto = {
	next: iface_pending_next,
	call: iface_pending_ubus_call,
	abort: iface_pending_abort,
};

function iface_pending_init(phydev, config)
{
	let phy = phydev.name;

	let pending = proto({
		next_state: "init",
		phydev: phydev,
		phy: phy,
		config: config,
		next: iface_pending_next,
	}, iface_pending_proto);

	hostapd.data.pending_config[phy] = pending;
	pending.next();
	if (pending.error)
		die(`Initial AP setup failed on phy ${phy}: ${pending.error}\n`);
}

function csa_timer_cancel(name)
{
	let timers = hostapd.data.csa_timer;
	if (timers && timers[name]) {
		timers[name].cancel();
		delete timers[name];
	}
}

function iface_restart(phydev, config, old_config)
{
	let phy = phydev.name;
	apsta_cancel(phy, true);
	let pending = hostapd.data.pending_config[phy];

	csa_timer_cancel(phy);

	if (pending)
		pending.abort();

	delete hostapd.data.apsta_stopped[phy];
	hostapd.remove_iface(phy);

	let prev_bssid = {};
	for (let bss in old_config?.bss ?? [])
		if (bss.ifname && bss.bssid)
			prev_bssid[bss.ifname] = bss.bssid;

	iface_remove(old_config);
	iface_remove(config);
	if (hostapd.data.station_macaddr[phy] &&
	    (hostapd.interfaces[phy] || !iface_station_macaddr_sync(phy, null)))
		die(`Could not retire station MAC addresses on phy ${phy}\n`);

	// an aborted setup can have stopped wpa_supplicant
	if (!config.bss || !config.bss[0]) {
		hostapd.printf(`No bss for phy ${phy}`);
		if (pending)
			iface_supplicant_start(phydev);
		return;
	}

	iface_macaddr_prune(phydev.name, config);
	for (let bss in config.bss) {
		let addr = bss_macaddr_get(phydev, config, bss, prev_bssid[bss.ifname]);
		if (addr) {
			bss.bssid = addr;
			continue;
		}

		hostapd.printf(`Failed to get a MAC address for phy ${phy}`);
		for (let cur in config.bss)
			if (cur.default_macaddr)
				delete cur.bssid;
		if (config.station_phy)
			die(`Could not allocate AP MAC addresses on phy ${phy}\n`);
		if (pending)
			iface_supplicant_start(phydev);
		return;
	}
	iface_macaddr_sync(phydev, config);
	iface_station_macaddr_require(phy, config);

	iface_pending_init(phydev, config);
}

function array_to_obj(arr, key, start)
{
	let obj = {};

	start ??= 0;
	for (let i = start; i < length(arr); i++) {
		let cur = arr[i];
		obj[cur[key]] = cur;
	}

	return obj;
}

function find_array_idx(arr, key, val)
{
	for (let i = 0; i < length(arr); i++)
		if (arr[i][key] == val)
			return i;

	return -1;
}

function bss_reload_psk(bss, config, old_config, inline, idx)
{
	if (is_equal(old_config.hash.wpa_psk_file, config.hash.wpa_psk_file) &&
	    is_equal(old_config.hash.wpa_psk_file_static, config.hash.wpa_psk_file_static))
		return 0;

	let hash = { ...old_config.hash };
	for (let field in [ 'wpa_psk_file', 'wpa_psk_file_static' ])
		if (config.hash[field] == null)
			delete hash[field];
		else
			hash[field] = config.hash[field];
	if (!is_equal({ ...old_config, hash }, config))
		return 0;

	let ret = bss.set_config(inline, idx, true);
	if (ret < 0)
		return ret;
	old_config.hash = hash;
	return 0;
}

// Earlier BSS operations have already completed. Keep their accepted state,
// and retain the unchanged policy of the rejected/unprocessed BSSes for retry.
function bss_file_reload_failed(config, accepted, idx, current)
{
	config.bss[idx] = current;
	for (let i = idx + 1; i < length(config.bss); i++)
		if (accepted[i])
			config.bss[i] = accepted[i];
	config.orig_bss = [ ...config.bss ];
	return -1;
}

function normalize_rxkhs(txt)
{
	const pat = {
		sep: "\x20",
		mac: "([[:xdigit:]]{2}:?){5}[[:xdigit:]]{2}",
		r0kh_id: "[\x21-\x7e]{1,48}",
		r1kh_id: "([[:xdigit:]]{2}:?){5}[[:xdigit:]]{2}",
		key: "[[:xdigit:]]{32,}",
		r0kh: function() {
			return "r0kh=" + this.mac + this.sep + this.r0kh_id;
		},
		r1kh: function() {
			return "r1kh=" + this.mac + this.sep + this.r1kh_id;
		},
		rxkh: function() {
			return "(" + this.r0kh() + "|" + this.r1kh() + ")" + this.sep + this.key;
		},
	};

	let rxkhs = filter(
		split(txt, "\n"), (line) => match(line, regexp("^" + pat.rxkh() + "$"))
	) ?? [];

	rxkhs = map(rxkhs, function(k) {
		k = split(k, " ", 3);
		k[0] = lc(k[0]);
		if(match(k[0], /^r1kh/)) {
			k[1] = lc(k[1]);
		}
		if(!k[2] = hostapd.rkh_derive_key(k[2])) {
			return;
		}
		return join(" ", k);
	});

	return join("\n", sort(filter(rxkhs, length)));
}

function bss_reload_rxkhs(bss, config, old_config)
{
	let bss_rxkhs = join("\n", sort(split(bss.ctrl("GET_RXKHS"), "\n")));
	let bss_rxkhs_hash = hostapd.sha1(bss_rxkhs);

	if (is_equal(config.hash.rxkh_file, bss_rxkhs_hash)) {
		if (is_equal(old_config.hash.rxkh_file, config.hash.rxkh_file))
			return;
	}

	old_config.hash.rxkh_file = config.hash.rxkh_file;
	if (!is_equal(old_config, config))
		return;

	let ret = bss.ctrl("RELOAD_RXKHS");
	ret ??= "failed";

	hostapd.printf(`Reload RxKH file for bss ${config.ifname}: ${ret}`);
}

function remove_file_fields(config)
{
	return filter(config, (line) =>
		!match(line, /^\s*$/) &&
		!match(line, /^\s*#/) &&
		!hostapd.data.file_fields[split(line, "=")[0]]
	);
}

function bss_remove_file_fields(config)
{
	let new_cfg = {};

	for (let key in config)
		new_cfg[key] = config[key];
	new_cfg.data = remove_file_fields(new_cfg.data);
	new_cfg.hash = {};
	for (let key in config.hash)
		new_cfg.hash[key] = config.hash[key];
	delete new_cfg.hash.wpa_psk_file;
	delete new_cfg.hash.wpa_psk_file_static;
	delete new_cfg.hash.sae_password_file;
	delete new_cfg.hash.vlan_file;

	return new_cfg;
}

function bss_ifindex_list(config)
{
	config = filter(config, (line) => !!hostapd.data.iface_fields[split(line, "=")[0]]);

	return join(",", map(config, (line) => {
		try {
			let file = "/sys/class/net/" + split(line, "=")[1] + "/ifindex";
			let val = trim(readfile(file));
			return val;
		} catch (e) {
			return "";
		}
	}));
}

function bss_config_hash(config)
{
	return hostapd.sha1(remove_file_fields(config) + bss_ifindex_list(config));
}

function bss_find_existing(config, prev_config, prev_hash)
{
	let hash = bss_config_hash(config.data);

	for (let i = 0; i < length(prev_config.bss); i++) {
		if (!prev_hash[i] || hash != prev_hash[i])
			continue;

		// An MLD BSS is identified by its netdev name, which is shared with
		// all radios that contribute a link. A rename onto the name of
		// another MLD fails with EEXIST.
		if (config.mld_ap && prev_config.bss[i].ifname != config.ifname)
			continue;

		prev_hash[i] = null;
		return i;
	}

	return -1;
}

function bss_ctrl_ok(bss, ifname, cmd)
{
	let ret = bss.ctrl(cmd);
	if (ret == "OK")
		return true;

	hostapd.printf(`Could not run ${split(cmd, " ")[0]} on bss ${ifname}: ${ret}`);
	return false;
}

let qos_map_ctrl;

// SET_QOS_MAP_SET and SEND_QOS_MAP_CONF exist only with CONFIG_INTERWORKING.
// SEND_QOS_MAP_CONF without an address fails and sends no frame.
function bss_qos_map_ctrl(bss)
{
	qos_map_ctrl ??= bss.ctrl("SEND_QOS_MAP_CONF ") == "FAIL";

	return qos_map_ctrl;
}

const STA_ADDR_RE = /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/;
const STA_ASSOC_RE = /^flags=.*\[ASSOC\]/;
const STA_EXT_CAPAB_RE = /^ext_capab=([0-9a-f]+)/;

// hostapd sends a QoS Map Configure frame only to a station that set the QoS
// Map bit (bit 32) of its Extended Capabilities.
function sta_qos_map_capable(reply)
{
	let capab = match(reply, STA_EXT_CAPAB_RE)?.[1];

	return !!match(reply, STA_ASSOC_RE) && length(capab) >= 10 &&
	       !!(hex(substr(capab, 8, 2)) & 1);
}

function bss_qos_map_stations(bss)
{
	let list = [];
	let reply = bss.ctrl("STA-FIRST");

	while (reply) {
		let addr = split(reply, "\n")[0];
		if (!match(addr, STA_ADDR_RE))
			break;

		if (sta_qos_map_capable(reply))
			push(list, addr);
		reply = bss.ctrl(`STA-NEXT ${addr}`);
	}

	return list;
}

// An empty SET_QOS_MAP_SET clears the map (patch 781). No frame removes a map
// from a station, so it keeps the old one until it associates again.
function bss_qos_map_apply(bss, ifname, value)
{
	if (!bss_ctrl_ok(bss, ifname, `SET_QOS_MAP_SET ${value ?? ""}`))
		return false;

	if (!value)
		return true;

	for (let addr in bss_qos_map_stations(bss)) {
		let ret = bss.ctrl(`SEND_QOS_MAP_CONF ${addr}`);
		if (ret != "OK")
			hostapd.printf(`Could not send the QoS Map of bss ${ifname} to ${addr}: ${ret}`);
	}

	return true;
}

// hostapd reads multi_ap_vlanid only when it builds a (Re)Association
// Response, so an associated station keeps the old value until it associates
// again.
const BSS_INPLACE_FIELDS = {
	multi_ap_vlanid: {
		apply: (bss, ifname, value) =>
			bss_ctrl_ok(bss, ifname, `SET multi_ap_vlanid ${value ?? "0"}`),
	},
	qos_map_set: {
		supported: bss_qos_map_ctrl,
		apply: bss_qos_map_apply,
	},
};

function bss_inplace_field(bss, key)
{
	let field = BSS_INPLACE_FIELDS[key];

	return !!field && (!field.supported || field.supported(bss));
}

function bss_inplace_changes(config, prev, bss, changed)
{
	let data = remove_file_fields(config.data);
	let prev_data = remove_file_fields(prev.data);
	let changes = {};
	let inplace = true;

	for (let line in prev_data) {
		if (index(data, line) >= 0)
			continue;

		let val = split(line, "=", 2);
		push(changed, val[0]);
		if (!bss_inplace_field(bss, val[0]))
			inplace = false;
		changes[val[0]] = { value: null };
	}

	for (let line in data) {
		if (index(prev_data, line) >= 0)
			continue;

		let val = split(line, "=", 2);
		push(changed, val[0]);
		if (!bss_inplace_field(bss, val[0]))
			inplace = false;
		changes[val[0]] = { value: val[1] };
	}

	return (inplace && length(changes)) ? changes : null;
}

// A new BSS drops its stations, so the log names what keeps a bss from an
// update in place. Any bss of the hostapd process answers for `supported`.
function bss_find_inplace(config, prev_config, prev_hash, bss)
{
	for (let i = 0; i < length(prev_config.bss); i++) {
		let prev = prev_config.bss[i];

		if (!prev_hash[i] || prev.ifname != config.ifname)
			continue;

		let changed = [];
		let changes = bss_inplace_changes(config, prev, bss, changed);
		if (!changes) {
			let reason = length(changed) ? join(", ", uniq(changed)) :
				"line order or ifindex of a named interface";
			hostapd.printf(`bss ${config.ifname} changed in ${reason}, replacing it`);
			continue;
		}

		prev_hash[i] = null;
		return { index: i, changes };
	}

	return null;
}

function bss_inplace_apply(bss, ifname, changes)
{
	for (let key, change in changes)
		if (!BSS_INPLACE_FIELDS[key].apply(bss, ifname, change.value))
			return false;

	hostapd.printf(`Updated ${join(", ", keys(changes))} of bss ${ifname} in place`);
	return true;
}

function get_config_bss(name, config, idx)
{
	if (!config.bss[idx]) {
		hostapd.printf(`Invalid bss index ${idx}`);
		return;
	}

	let ifname = config.bss[idx].ifname;
	if (!ifname) {
		hostapd.printf(`Could not find bss ${config.bss[idx].ifname}`);
		return;
	}

	let if_bss = hostapd.bss[name];
	if (!if_bss) {
		hostapd.printf(`Could not find interface ${name} bss list`);
		return;
	}

	return if_bss[ifname];
}

function bss_remove(name, bss, config)
{
	hostapd.printf(`Remove bss '${config.ifname}' on phy '${name}'`);
	bss.delete();
	if (!config.mld_ap)
		wdev_remove(config.ifname);
}

const radio_chan_fields = [
	"op_class",
	"vht_oper_chwidth", "vht_oper_centr_freq_seg0_idx",
	"he_oper_chwidth", "he_oper_centr_freq_seg0_idx",
	"eht_oper_chwidth", "eht_oper_centr_freq_seg0_idx",
];

function radio_line_is_chan(line)
{
	return index(radio_chan_fields, split(line, "=", 2)[0]) >= 0;
}

// The HT40+/- direction in ht_capab is channel-derived and re-applied through
// the CSA secondary-channel offset, so strip it when comparing the base config;
// the remaining ht_capab bits are device capabilities that require a restart.
function radio_base(radio)
{
	return map(filter(radio.data, (line) => !radio_line_is_chan(line)), (line) => {
		if (substr(line, 0, 9) != "ht_capab=")
			return line;
		return replace(replace(line, "[HT40+]", ""), "[HT40-]", "");
	});
}

function radio_reload_class(old_radio, new_radio)
{
	if (is_equal(old_radio, new_radio))
		return "same";

	// anything beyond channel/width, or the channel-follow flag flipping,
	// needs a full restart
	if (!is_equal(radio_base(old_radio), radio_base(new_radio)) ||
	    (!old_radio.channel_follow) != (!new_radio.channel_follow))
		return "restart";

	// base identical and apsta flag unchanged: only treat this as a channel
	// switch if the channel or its derived width lines actually differ (the
	// derived frequency field alone appearing is not a real change)
	if (old_radio.channel == new_radio.channel &&
	    is_equal(filter(old_radio.data, radio_line_is_chan),
	             filter(new_radio.data, radio_line_is_chan)))
		return "same";

	return "channel";
}

function iface_channel_is_dfs(radio)
{
	let freq = radio.frequency;

	/* 5 GHz DFS sub-bands; 2.4 GHz and 6 GHz have no radar channels */
	return freq && ((freq >= 5250 && freq <= 5330) ||
	                (freq >= 5490 && freq <= 5730));
}

function iface_csa_check(name)
{
	if (hostapd.data.csa_timer)
		delete hostapd.data.csa_timer[name];

	let config = hostapd.data.config[name];
	let iface = hostapd.interfaces[name];
	if (!config || !iface || !iface.csa_in_progress())
		return;

	hostapd.printf(`Config channel switch on phy ${name} did not complete, restarting`);
	let phydev = phy_open(config.phy, config.radio_idx);
	if (phydev)
		iface_restart(phydev, config, config);
}

function iface_channel_switch(name, config)
{
	let radio = config.radio;

	/*
	 * The runtime channel is followed from a co-located supplicant
	 * interface (STA/mesh/adhoc) via apsta_state; the AP never picks its
	 * own channel here. Adopt the new fallback channel without touching the
	 * running BSSes.
	 *
	 * A station MLD marks every radio it spans as channel following, yet it
	 * only drives the channel of the radios it holds a link on. Radios
	 * without a link have no channel to follow, so let them apply their own
	 * configuration instead of deferring to a station that never reports one.
	 */
	if (radio.channel_follow && hostapd.data.apsta_freq[name])
		return true;

	/*
	 * A single iface-level CSA cannot coordinate the links of an MLD AP
	 * that span multiple radios, and DFS targets need CAC before use.
	 * Fall back to a full restart for both.
	 */
	for (let bss in config.bss)
		if (bss.mld_ap)
			return false;

	if (!radio.frequency || iface_channel_is_dfs(radio))
		return false;

	let iface = hostapd.interfaces[name];
	if (!iface || iface.state() != "ENABLED")
		return false;

	let freq_info = iface_freq_info(iface, config, { frequency: radio.frequency });
	if (!freq_info)
		return false;

	freq_info.csa_count = 10;
	if (!iface.switch_channel(freq_info))
		return false;

	hostapd.printf(`Channel switch to ${radio.channel} on phy ${name}`);

	/*
	 * Verify the switch actually completes; if the driver never finishes it,
	 * fall back to a full restart. Armed only here, so ubus- or apsta-
	 * triggered channel switches are left to their own recovery.
	 */
	hostapd.data.csa_timer ??= {};
	csa_timer_cancel(name);

	let beacon_int = 100;
	for (let line in config.radio.data) {
		let m = match(line, /^beacon_int=([0-9]+)/);
		if (m) {
			beacon_int = int(m[1]);
			break;
		}
	}

	hostapd.data.csa_timer[name] = uloop.timer(freq_info.csa_count * beacon_int + 2000,
		() => iface_csa_check(name));

	return true;
}

function bss_list_prev_macaddr(bss_list, old_bss_list)
{
	let old = {};
	for (let bss in old_bss_list)
		old[bss.ifname] = bss;

	return map(bss_list, (bss) => {
		let prev = old[bss.ifname];
		if (!prev ||
		    prev.default_macaddr != bss.default_macaddr ||
		    prev.random_macaddr != bss.random_macaddr)
			return bss;
		if (!bss.default_macaddr && !bss.random_macaddr)
			return bss;

		return { ...bss, bssid: prev.bssid };
	});
}

// Move the addresses in one step, so that a rename or a swap of names
// does not give an address to another BSS.
function iface_macaddr_move(phydev, config, old_config, bss_list_cfg)
{
	let list = {};

	if (!length(bss_list_cfg))
		list[bss_macaddr_name(phydev.name, old_config.bss[0])] = "";

	for (let pass = 0; pass < 2; pass++) {
		for (let i = 0; i < length(config.bss); i++) {
			let bss = config.bss[i];
			let configured = !bss.default_macaddr;
			if (configured != (pass == 0))
				continue;

			let name = bss_macaddr_name(phydev.name, bss);
			let prev = bss_list_cfg[i];
			if (!bss.bssid) {
				list[name] = "";
				continue;
			}

			list[name] = bss_macaddr_entry(phydev, bss,
				prev ? bss_macaddr_name(phydev.name, prev) : null);
		}
	}

	let ret = macaddr_sync(ubus, "hostapd", phydev.name, list,
			       iface_macaddr_options(config));
	if (!ret) {
		hostapd.printf(`Could not move the MAC addresses on phy ${phydev.name}: ${ubus.error()}`);
		return true;
	}

	if (length(ret.refused)) {
		hostapd.printf(`MAC addresses refused on phy ${phydev.name}: ${join(", ", ret.refused)}`);
		return false;
	}

	return true;
}

// A failed start leaves the interface DISABLED until a restart. apsta_state
// can also leave it DISABLED, while it waits for its station.
function iface_start_failed(name)
{
	let iface = hostapd.interfaces[name];

	return !!iface && iface.state() == "DISABLED" &&
	       !hostapd.data.apsta_stopped[name];
}

// Whether the interface runs the channel `config` names already. A channel
// switch hostapd makes by itself, after a radar, leaves the stored config on
// the channel it left, so a config that names the channel it moved to is no
// change of channel.
function iface_runs_channel(name, config)
{
	let iface = hostapd.interfaces[name];
	if (!iface || iface.state() != "ENABLED" || !config.radio.frequency)
		return false;

	let running = iface.freq_running();
	let wanted = iface_freq_info(iface, config, { frequency: config.radio.frequency });
	if (!running || !wanted)
		return false;

	return running.frequency == wanted.frequency &&
	       running.sec_channel == wanted.sec_channel &&
	       (!wanted.sec_channel || running.center_seg0_idx == wanted.center_seg0_idx);
}

function iface_reload_config(name, phydev, config, old_config)
{
	let phy = phydev.name;
	let channel_change = false;

	if (!old_config || old_config.station_phy != config.station_phy)
		return false;

	// A paused/authenticating AP+STA must retain its start barrier. Use the
	// existing restart/setup owner to arbitrate again; never incrementally
	// start BSSs or cancel a pending transition as an unchanged-config side effect.
	if (config.station_phy &&
	    (hostapd.data.apsta_pending[name] ||
	     !hostapd.interfaces[name]?.channel_status()?.ready))
		return false;

	switch (radio_reload_class(old_config.radio, config.radio)) {
	case "restart":
		return false;
	case "channel":
		if (iface_runs_channel(name, config))
			break;
		if (config.station_phy)
			channel_change = true;
		else if (!iface_channel_switch(name, config))
			return false;
		break;
	}

	// A configuration whose restart failed has no interface, and one whose
	// start failed has a disabled one. Only a running or pending one is up
	// to date.
	let prev_macaddr_bss = bss_list_prev_macaddr(config.bss, old_config.bss);
	if (is_equal(old_config.bss, prev_macaddr_bss)) {
		if (!hostapd.data.pending_config[name] && iface_start_failed(name)) {
			hostapd.printf(`Interface for phy ${name} failed to start`);
			return false;
		}

		if (hostapd.interfaces[name] || hostapd.data.pending_config[name]) {
			for (let i = 0; i < length(config.bss); i++)
				config.bss[i].bssid = prev_macaddr_bss[i].bssid;
			iface_station_macaddr_require(phy, config);
			if (channel_change && !iface_channel_switch(name, config))
				return false;
			return true;
		}
	}

	if (hostapd.data.pending_config[name])
		return false;

	if (!old_config.bss || !old_config.bss[0])
		return false;

	let iface = hostapd.interfaces[name];
	let iface_name = old_config.bss[0].ifname;
	if (!iface) {
		hostapd.printf(`Could not find previous interface ${iface_name}`);
		return false;
	}

	if (iface.state() != "ENABLED") {
		hostapd.printf(`Interface ${iface_name} is not fully configured`);
		return false;
	}

	let first_bss = get_config_bss(name, old_config, 0);
	if (!first_bss) {
		hostapd.printf(`Could not find bss of previous interface ${iface_name}`);
		return false;
	}

	let bss_list = [];
	let bss_list_cfg = [];
	let prev_bss_hash = [];

	for (let bss in old_config.bss) {
		let hash = bss_config_hash(bss.data);
		push(prev_bss_hash, bss_config_hash(bss.data));
	}

	// Step 1: find (possibly renamed) interfaces with the same config
	// and store them in the new order (with gaps), then interfaces of the
	// same name whose changes apply in place (bss_find_inplace())
	let inplace = [];
	for (let pass = 0; pass < 2; pass++)
	for (let i = 0; i < length(config.bss); i++) {
		let prev = -1;

		if (bss_list[i])
			continue;

		// For fullmac devices, the first interface needs to be preserved,
		// since it's treated as the master
		let fullmac_first = !i && phy_is_fullmac(phydev.phy);
		if (pass) {
			let found = !fullmac_first &&
				bss_find_inplace(config.bss[i], old_config, prev_bss_hash, first_bss);
			if (found) {
				prev = found.index;
				inplace[i] = found.changes;
			}
		} else if (fullmac_first) {
			prev = 0;
			prev_bss_hash[0] = null;
		} else {
			prev = bss_find_existing(config.bss[i], old_config, prev_bss_hash);
		}
		if (prev < 0)
			continue;

		let cur_config = config.bss[i];
		let prev_config = old_config.bss[prev];
		if (prev_config.force_reload) {
			delete prev_config.force_reload;
			continue;
		}

		let prev_bss = get_config_bss(name, old_config, prev);
		if (!prev_bss)
			return false;

		if ((cur_config.default_macaddr || cur_config.random_macaddr) &&
		    cur_config.random_macaddr == prev_config.random_macaddr &&
		    cur_config.default_macaddr == prev_config.default_macaddr)
			cur_config.bssid = prev_config.bssid;

		if (!cur_config.bssid)
			return false;

		bss_list[i] = prev_bss;
		bss_list_cfg[i] = old_config.bss[prev];
	}

	if (config.mbssid && !bss_list_cfg[0]) {
		hostapd.printf("First BSS changed with MBSSID enabled");
		return false;
	}

	// A BSS cannot change between plain and MLD link in place, because
	// hostapd_bss_setup_multi_link() only runs when a BSS is allocated. A
	// rename to an MLD name fails as well, since bss_check_mld() already
	// created that netdev, and a rename of an MLD link renames the netdev of
	// all radios. Delete and recreate the first BSS instead. If no other BSS
	// is kept, keep the old one until the first new BSS exists, so that the
	// PHY never runs without a BSS, but no longer: its netdev and its
	// control socket keep its name, which a later new BSS can reuse.
	let deferred_bss, deferred_cfg;
	const first_bss_converts =
		(config.bss[0].mld_ap || old_config.bss[0].mld_ap) &&
		old_config.bss[0].ifname != config.bss[0].ifname;

	// Step 2: if none were found, rename and preserve the first one
	if (length(bss_list) == 0 && !first_bss_converts) {
		// can't change the bssid of the first bss
		let mld_addr = config.bss[0].default_macaddr &&
			bss_mld_share(phydev, config.bss[0]) &&
			config.bss[0].mld_bssid;
		if (mld_addr && old_config.bss[0].bssid != mld_addr) {
			hostapd.printf(`MLD address of first interface changed: ${lc(old_config.bss[0].bssid)} -> ${lc(mld_addr)}`);
			return false;
		}

		if (config.bss[0].bssid != old_config.bss[0].bssid) {
			if (!config.bss[0].default_macaddr) {
				hostapd.printf(`BSSID of first interface changed: ${lc(old_config.bss[0].bssid)} -> ${lc(config.bss[0].bssid)}`);
				return false;
			}

			config.bss[0].bssid = old_config.bss[0].bssid;
		}

		let prev_bss = get_config_bss(name, old_config, 0);
		if (!prev_bss)
			return false;

		bss_list[0] = prev_bss;
		bss_list_cfg[0] = old_config.bss[0];
		prev_bss_hash[0] = null;
	}

	if (!iface_macaddr_move(phydev, config, old_config, bss_list_cfg))
		return false;

	// Step 3: delete all unused old interfaces
	for (let i = 0; i < length(prev_bss_hash); i++) {
		if (!prev_bss_hash[i])
			continue;

		let prev_bss = get_config_bss(name, old_config, i);
		if (!prev_bss)
			return false;

		if (!i && !length(bss_list)) {
			deferred_bss = prev_bss;
			deferred_cfg = old_config.bss[0];
			continue;
		}

		bss_remove(name, prev_bss, old_config.bss[i]);
	}

	// Step 4: rename preserved interfaces, use temporary name on duplicates
	let rename_list = [];
	for (let i = 0; i < length(bss_list); i++) {
		if (!bss_list[i])
			continue;

		let old_ifname = bss_list_cfg[i].ifname;
		let new_ifname = config.bss[i].ifname;
		if (old_ifname == new_ifname)
			continue;

		if (hostapd.bss[name][new_ifname]) {
			new_ifname = "tmp_" + substr(hostapd.sha1(new_ifname), 0, 8);
			push(rename_list, i);
		}

		hostapd.printf(`Rename bss ${old_ifname} to ${new_ifname}`);
		if (!bss_list[i].rename(new_ifname)) {
			hostapd.printf(`Failed to rename bss ${old_ifname} to ${new_ifname}`);
			return false;
		}

		bss_list_cfg[i].ifname = new_ifname;
	}

	// Step 5: rename interfaces with temporary names
	for (let i in rename_list) {
		let new_ifname = config.bss[i].ifname;
		if (!bss_list[i].rename(new_ifname)) {
			hostapd.printf(`Failed to rename bss to ${new_ifname}`);
			return false;
		}
		bss_list_cfg[i].ifname = new_ifname;
	}

	// Step 6: assign BSSID for newly created interfaces
	for (let i = 0; i < length(config.bss); i++) {
		let bsscfg = config.bss[i];
		if (bsscfg.bssid)
			continue;

		let addr = bss_macaddr_get(phydev, config, bsscfg);
		if (!addr) {
			hostapd.printf(`Failed to get a MAC address for phy ${name}`);
			return false;
		}
		bsscfg.bssid = addr;
	}

	iface_station_macaddr_require(phy, config);
	if (channel_change && !iface_channel_switch(name, config))
		return false;
	let config_inline = iface_gen_config(config);

	// Step 7: fill in the gaps with new interfaces
	for (let i = 0; i < length(config.bss); i++) {
		let ifname = config.bss[i].ifname;
		let bss = bss_list[i];

		if (bss)
			continue;

		hostapd.printf(`Add bss ${ifname} on phy ${name}`);
		bss_list[i] = iface.add_bss(config_inline, i);
		if (!bss_list[i]) {
			hostapd.printf(`Failed to add new bss ${ifname} on phy ${name}`);
			return false;
		}

		if (deferred_bss) {
			bss_remove(name, deferred_bss, deferred_cfg);
			deferred_bss = null;
		}
	}

	// Step 8: update interface bss order
	if (!iface.set_bss_order(bss_list)) {
		hostapd.printf(`Failed to update BSS order on phy '${name}'`);
		return false;
	}

	// Step 9: update config
	for (let i = 0; i < length(config.bss); i++) {
		if (!bss_list_cfg[i])
			continue;

		let ifname = config.bss[i].ifname;
		let bss = bss_list[i];
		let prev_cfg = bss_list_cfg[i];

		if (inplace[i]) {
			if (!bss_inplace_apply(bss, ifname, inplace[i]))
				return false;

			prev_cfg = { ...prev_cfg, data: config.bss[i].data };
		}

		if (is_equal(config.bss[i], prev_cfg))
			continue;

		if (is_equal(bss_remove_file_fields(config.bss[i]),
		             bss_remove_file_fields(prev_cfg))) {
			hostapd.printf(`Update config data files for bss ${ifname}`);
			let ret = bss.set_config(config_inline, i, true);
			if (ret == -2) {
				hostapd.printf(`Could not accept PSK files for bss ${ifname}`);
				return bss_file_reload_failed(config, bss_list_cfg, i, prev_cfg);
			}
			if (ret < 0)
				return false;
			continue;
		}

		let psk_ret = bss_reload_psk(bss, config.bss[i], prev_cfg, config_inline, i);
		if (psk_ret == -2)
			return bss_file_reload_failed(config, bss_list_cfg, i, prev_cfg);
		if (psk_ret < 0)
			return false;
		bss_reload_rxkhs(bss, config.bss[i], prev_cfg);
		if (is_equal(config.bss[i], prev_cfg))
			continue;

		hostapd.printf(`Reload config for bss '${config.bss[0].ifname}' on phy '${name}'`);
		if (bss.set_config(config_inline, i) < 0) {
			hostapd.printf(`Failed to set config for bss ${ifname}`);
			return false;
		}
	}

	iface_macaddr_sync(phydev, config);
	iface_station_macaddr_require(phy, config);

	return true;
}

function bss_check_mld(phydev, iface_name, bss)
{
	if (!bss.ifname)
		return;

	let mld_data = hostapd.data.mld[bss.ifname];
	if (!mld_data || !mld_data.ifname || !mld_data.macaddr)
		return;

	bss.mld_bssid = mld_data.macaddr;
	mld_data.iface[iface_name] = true;

	if (!access('/sys/class/net/' + bss.ifname, 'x'))
		mld_data.has_wdev = false;

	if (mld_data.has_wdev)
		return true;

	hostapd.printf(`Create MLD interface ${bss.ifname} on phy ${phydev.name}, radio mask: ${mld_data.radio_mask}`);
	let err = phydev.wdev_add(bss.ifname, {
		mode: "ap",
		macaddr: mld_data.macaddr,
		radio_mask: mld_data.radio_mask,
	});
	if (err) {
		hostapd.printf(`Failed to create MLD ${bss.ifname} on phy ${phydev.name}: ${err}`);
		delete mld_data.iface[iface_name];
		return;
	}

	err = wdev_set_up(bss.ifname, true);
	if (err) {
		hostapd.printf(`Failed to bring up MLD ${bss.ifname} on phy ${phydev.name}: ${err}`);
		wdev_remove(bss.ifname);
		delete mld_data.iface[iface_name];
		return;
	}

	mld_data.has_wdev = true;

	return true;
}

function iface_check_mld(phydev, name, config)
{
	phydev = phy_open(phydev.phy);

	for (let mld_name, mld_data in hostapd.data.mld)
		delete mld_data.iface[name];

	for (let i = 0; i < length(config.bss); i++) {
		let bss = config.bss[i];
		if (!bss.mld_ap)
			continue;

		if (!bss_check_mld(phydev, name, bss)) {
			hostapd.printf(`Skip MLD interface ${name} on phy ${phydev.name}`);
			splice(config.bss, i--, 1);
		}
	}

	for (let mld_name, mld_data in hostapd.data.mld) {
		if (length(mld_data.iface) > 0)
			continue;

		hostapd.printf(`Remove MLD interface ${mld_name}`);
		wdev_remove(mld_name);
		delete mld_data.has_wdev;
	}
}

iface_config_remove = function(name, old_config)
{
	let pending = hostapd.data.pending_config[name];

	if (pending)
		pending.abort();

	apsta_cancel(name, true);
	delete hostapd.data.apsta_freq[name];
	delete hostapd.data.apsta_stopped[name];
	hostapd.remove_iface(name);
	iface_remove(old_config);
	if (hostapd.data.station_macaddr[name] &&
	    (hostapd.interfaces[name] || !iface_station_macaddr_sync(name, null)))
		die(`Could not retire station MAC addresses on phy ${name}\n`);
};

// No fallback to a PHY restart, which would take the other BSSes down.
function mld_link_bss_remove(phy, name)
{
	let config = hostapd.data.config[phy];
	let bss = hostapd.bss[phy]?.[name];
	if (!config || !bss)
		return;

	let idx = index(map(config.bss, (b) => b.ifname), name);
	if (idx < 0)
		return;

	hostapd.printf(`Remove expired link of MLD ${name} on phy '${phy}'`);

	let mld_data = hostapd.data.mld[name];
	if (mld_data?.iface)
		delete mld_data.iface[phy];
	if (mld_data?.config?.radios)
		mld_data.config = {
			...mld_data.config,
			radios: filter(mld_data.config.radios, (r) => r != config.radio_idx),
		};

	config.orig_bss = filter(config.orig_bss ?? config.bss, (b) => b.ifname != name);

	if (length(config.bss) == 1) {
		delete hostapd.data.config[phy];
		iface_macaddr_prune(phy, null);
		iface_config_remove(phy, config);
		return;
	}

	let bss_config = config.bss[idx];
	splice(config.bss, idx, 1);
	bss_remove(phy, bss, bss_config);
	iface_macaddr_prune(phy, config);
	iface_station_macaddr_require(phy, config);
}

function iface_set_config(name, config)
{
	let old_config = hostapd.data.config[name];

	if (!config) {
		delete hostapd.data.config[name];
		return iface_config_remove(name, old_config);
	}

	hostapd.data.config[name] = config;

	let phy = config.phy;
	let phydev = phy_open(phy, config.radio_idx);
	if (!phydev && length(config.bss)) {
		hostapd.printf(`Failed to open phy ${phy}`);
		if (config.station_phy)
			die(`Could not open channel-following AP phy ${phy}\n`);
		return false;
	}

	config.orig_bss = [ ...config.bss ];
	// Hot-unplug can remove the phy before its empty configuration arrives.
	iface_check_mld(phydev ?? { phy }, name, config);
	if (!length(config.bss)) {
		iface_macaddr_prune(name, config);
		return iface_config_remove(name, old_config);
	}

	try {
		let ret = iface_reload_config(name, phydev, config, old_config);
		if (ret === -1)
			return false;
		if (ret) {
			hostapd.printf(`Reloaded settings for phy ${name}`);
			return 0;
		}
	} catch (e) {
		hostapd.printf(`Error reloading config: ${e}\n${e.stacktrace[0].context}`);
	}

	hostapd.printf(`Restart interface for phy ${name}`);
	let ret = iface_restart(phydev, config, old_config);

	return ret;
}

function config_add_bss(config, name)
{
	let bss = {
		ifname: name,
		data: [],
		hash: {}
	};

	push(config.bss, bss);

	return bss;
}

function iface_load_config(phy, radio, filename)
{
	if (radio < 0)
		radio = null;

	let config = {
		phy,
		radio_idx: radio,
		radio: {
			data: []
		},
		bss: [],
		orig_file: filename,
	};

	let f = open(filename, "r");
	if (!f)
		return config;

	let bss;
	let line;
	while ((line = rtrim(f.read("line"), "\n")) != null) {
		let val = split(line, "=", 2);
		if (!val[0])
			continue;

		if (substr(line, 0, 2) == "# ")
			continue;

		if (val[0] == "interface") {
			bss = config_add_bss(config, val[1]);
			break;
		}

		if (val[0] == "channel") {
			config.radio.channel = val[1];
			continue;
		}

		if (val[0] == "#frequency") {
			config.radio.frequency = int(val[1]);
			continue;
		}

		if (val[0] == "#channel_follow") {
			config.radio.channel_follow = int(val[1]) == 1;
			continue;
		}
		if (val[0] == '#station_phy') {
			config.station_phy = val[1];
			continue;
		}

		if (val[0] == "#num_global_macaddr")
			config[substr(val[0], 1)] = int(val[1]);
		else if (val[0] == "#macaddr_base")
			config[substr(val[0], 1)] = val[1];
		else if (val[0] == "mbssid")
			config[val[0]] = int(val[1]);

		push(config.radio.data, line);
	}

	while ((line = rtrim(f.read("line"), "\n")) != null) {
		if (line == "#default_macaddr")
			bss.default_macaddr = true;
		if (line == "#random_macaddr")
			bss.random_macaddr = true;

		let val = split(line, "=", 2);
		if (!val[0])
			continue;

		if (substr(line, 0, 2) == "# ")
			continue;

		if (val[0] == "bssid") {
			bss.bssid = lc(val[1]);
			continue;
		}

		if (val[0] == "nas_identifier")
			bss.nasid = val[1];

		if (val[0] == "mld_ap")
			bss[val[0]] = int(val[1]);

		if (val[0] == "bss") {
			bss = config_add_bss(config, val[1]);
			continue;
		}

		if (hostapd.data.file_fields[val[0]]) {
			if (val[0] == "rxkh_file") {
				bss.hash[val[0]] = hostapd.sha1(normalize_rxkhs(readfile(val[1])));
			} else {
				bss.hash[val[0]] = hostapd.sha1(readfile(val[1]));
			}
		}

		push(bss.data, line);
	}
	f.close();

	for (let bss in config.bss)
		if (!bss.bssid)
			bss.default_macaddr = true;

	return config;
}

function phy_name(phy, radio)
{
	if (!phy)
		return null;

	if (radio != null && radio >= 0)
		phy += "." + radio;

	return phy;
}

function bss_config(bss_name) {
	for (let phy, config in hostapd.data.config) {
		if (!config)
			continue;

		for (let bss in config.bss)
			if (bss.ifname == bss_name)
				return [ config, bss ];
	}
}

function mld_radio_mask(radios)
{
	let radio_mask = 0;
	for (let r in radios)
		if (r != null)
			radio_mask |= 1 << r;

	return radio_mask;
}

function mld_macaddr_get(phydev, name, config, prev)
{
	let ret = phydev.macaddr_get(ubus, "hostapd", name, {
		group: "mld",
		ifname: name,
		macaddr: config.macaddr,
		static: !!config.macaddr,
		any_radio: true,
	});
	if (ret.macaddr)
		return ret.macaddr;

	let addr = ret.transport ? (config.macaddr ?? prev) : null;
	hostapd.printf(`No MAC address from netifd for MLD ${name}: ${ret.error}${addr ? ", using " + addr : ""}`);

	return addr;
}

function mld_add_bss(name, data, phy_list, prev)
{
	let config = data.config;
	if (!config.phy)
		return;

	hostapd.printf(`Add MLD interface ${name}`);
	wdev_remove(name);
	let phydev = phy_list[config.phy];
	if (!phydev) {
		phydev = phy_open(config.phy, 0);
		if (!phydev)
			return;

		phy_list[config.phy] = phydev;
	}

	data.macaddr = mld_macaddr_get(phydev, name, config, prev?.macaddr);
	if (!data.macaddr)
		return;

	data.default_macaddr = !config.macaddr;

	data.radio_mask = mld_radio_mask(config.radios);
	data.ifname = name;
}

// An MLD netdev is defined by its name, wiphy, radio mask and address, i.e. the
// config fields used by mld_add_bss(). The caller looks up the previous entry by
// name. All remaining fields are BSS level and reach hostapd through the per PHY
// config file, so a change to them must not destroy the netdev and all BSSes
// attached to it.
//
// A radio that leaves the MLD removes only its own link. A radio that joins
// gets a new netdev, as mt7996 keeps the state of a removed link until the
// netdev goes.
function mld_config_matches(data, config)
{
	if (!data.ifname || !data.config)
		return false;

	if (data.config.phy != config.phy)
		return false;

	if (mld_radio_mask(config.radios) & ~mld_radio_mask(data.config.radios))
		return false;

	// cfg80211 refuses a link with another SSID while a link beacons
	if (data.config.ssid != config.ssid)
		return false;

	if (config.macaddr)
		return data.macaddr == config.macaddr;

	return !!data.default_macaddr;
}

function mld_reload_interface(name)
{
	let config = hostapd.data.config[name];
	if (!config)
		return;

	config = { ...config };
	config.bss = config.orig_bss;

	iface_set_config(name, config);
}

function mld_prev_set(new_mld, prev_mld)
{
	let news = {};
	let prevs = {};

	for (let name, data in new_mld)
		if (!data.ifname && !data.config.macaddr)
			news[name] = data.config;
	for (let name, data in prev_mld)
		if (data.default_macaddr && data.macaddr)
			prevs[name] = data.config;

	for (let name, from in mld_prev_match(news, prevs))
		new_mld[name].prev_name = from;
}

// The links of a removed MLD give up their entries on every radio, and
// those of a continued MLD move to the links of the new MLD. A move needs
// a target name without a live entry; in a cycle of renames the entries
// stay stale and the links claim them by name.
function mld_links_release(new_mld, prev_mld)
{
	let next = {};
	for (let name, data in new_mld)
		if (data.prev_name)
			next[data.prev_name] = name;

	let order = [];
	let seen = {};
	let visit;
	visit = function(name) {
		if (seen[name])
			return;

		seen[name] = true;
		if (next[name] && prev_mld[next[name]])
			visit(next[name]);
		push(order, name);
	};
	for (let name in prev_mld)
		visit(name);

	for (let group, config in hostapd.data.config) {
		if (!config)
			continue;

		for (let name in order)
			macaddr_release_defer(ubus, "hostapd", bss_macaddr_name(group, { ifname: name }),
				next[name] && next[name] != name ? {
					to: bss_macaddr_name(group, { ifname: next[name] }),
					ifname: next[name],
					share: next[name],
					replace: !prev_mld[next[name]],
				} : null);
	}
}

function mld_macaddr_list(new_mld, prev_mld)
{
	let list = {};

	for (let name, data in new_mld) {
		let prev = prev_mld[data.prev_name];
		list[name] = "";
		if (data.ifname || !prev || data.prev_name == name)
			continue;

		list[name] = macaddr_sync_entry(data.config.phy, -1, prev.macaddr, {
			any_radio: true,
		});
	}

	return list;
}

function mld_set_config(config)
{
	let prev_mld = { ...hostapd.data.mld };
	let new_mld = {};
	let phy_list = {};
	let new_config = !length(prev_mld) && length(config);

	hostapd.printf(`Set MLD config: ${keys(config)}`);

	// find kept/new interfaces
	for (let name, data in config) {
		let prev = prev_mld[name];
		if (prev && mld_config_matches(prev, data)) {
			let mask = mld_radio_mask(data.radios);
			if (mask != mld_radio_mask(prev.config.radios))
				hostapd.printf(`Keep MLD interface ${name}, radios ${mask} of mask ${prev.radio_mask}`);
			if (!prev.has_wdev)
				prev.radio_mask = mask;
			prev.config = data;
			new_mld[name] = prev;
			delete prev_mld[name];
			continue;
		}

		new_mld[name] = {
			config: data,
			iface: {},
		};
	}

	let reload_iface = {};
	for (let name, data in prev_mld) {
		delete hostapd.data.mld[name];

		if (!data.ifname)
			continue;

		for (let iface, bss_list in hostapd.bss) {
			if (!bss_list[name])
				continue;
			reload_iface[iface] = true;
		}
	}

	for (let name in reload_iface)
		mld_reload_interface(name);

	for (let name, data in prev_mld) {
		if (data.ifname)
			hostapd.printf(`Remove MLD interface ${name}`);
		wdev_remove(name);
	}

	mld_prev_set(new_mld, prev_mld);
	mld_links_release(new_mld, prev_mld);

	// add new interfaces
	hostapd.data.mld = new_mld;
	macaddr_sync_defer(ubus, "hostapd", "mld", mld_macaddr_list(new_mld, prev_mld));
	for (let name, data in new_mld)
		if (!data.ifname)
			mld_add_bss(name, data, phy_list, prev_mld[data.prev_name ?? name]);

	if (!new_config)
		return;

	hostapd.printf(`Reload all interfaces`);
	for (let name in hostapd.data.config)
		mld_reload_interface(name);
}

function dpp_find_bss(ifname)
{
	for (let phy, bss_list in hostapd.bss) {
		if (bss_list[ifname])
			return bss_list[ifname];
	}
	return null;
}

function dpp_channel_handle_request(channel, req)
{
	let data = req.args ?? {};
	let bss;

	switch (req.type) {
	case "start":
		if (!data.ifname)
			return libubus.STATUS_INVALID_ARGUMENT;
		let old_hook = hostapd.data.dpp_hooks[data.ifname];
		if (old_hook && old_hook.channel != channel)
			old_hook.channel.disconnect();
		hostapd.data.dpp_hooks[data.ifname] = {
			channel: channel,
			timeout_count: 0,
		};
		return 0;

	case "stop":
		if (!data.ifname)
			return libubus.STATUS_INVALID_ARGUMENT;
		let hook = hostapd.data.dpp_hooks[data.ifname];
		if (hook && hook.channel == channel)
			delete hostapd.data.dpp_hooks[data.ifname];
		return 0;

	case "tx_action":
		bss = dpp_find_bss(data.ifname);
		if (!bss)
			return libubus.STATUS_NOT_FOUND;
		if (!bss.dpp_send_action(data.dst, data.freq ?? 0, data.frame))
			return libubus.STATUS_UNKNOWN_ERROR;
		return 0;

	case "tx_gas_resp":
		bss = dpp_find_bss(data.ifname);
		if (!bss)
			return libubus.STATUS_NOT_FOUND;
		if (!bss.dpp_send_gas_resp(data.dst, data.dialog_token, data.data, data.freq ?? 0))
			return libubus.STATUS_UNKNOWN_ERROR;
		return 0;

	case "set_cce":
		bss = dpp_find_bss(data.ifname);
		if (!bss)
			return libubus.STATUS_NOT_FOUND;
		let val = data.enable ? "dd04506f9a1e" : "";
		bss.ctrl("SET vendor_elements " + val);
		bss.update_beacon();
		return 0;

	default:
		return libubus.STATUS_METHOD_NOT_FOUND;
	}
}

function dpp_channel_handle_disconnect(channel)
{
	for (let ifname, hook in hostapd.data.dpp_hooks) {
		if (hook.channel == channel)
			delete hostapd.data.dpp_hooks[ifname];
	}
}

function dpp_rx_via_channel(ifname, method, data)
{
	let hook = hostapd.data.dpp_hooks[ifname];
	if (!hook)
		return null;

	let response = hook.channel.request({
		method: method,
		data: data,
	});
	if (hook.channel.error(true) == libubus.STATUS_TIMEOUT) {
		hook.timeout_count++;
		if (hook.timeout_count >= 3) {
			hostapd.printf(`DPP channel timeout for ${ifname}, disconnecting`);
			hook.channel.disconnect();
			delete hostapd.data.dpp_hooks[ifname];
		}
		return null;
	}

	hook.timeout_count = 0;
	return response;
}

let main_obj = {
	wps_state: {
		args: {},
		call: function(req) {
			return hostapd.wps_state();
		},
	},
	reload: {
		args: {
			phy: "",
			radio: 0,
		},
		call: function(req) {
			let phy_list = req.args.phy ? [ phy_name(req.args.phy, req.args.radio) ] : keys(hostapd.data.config);
			let error = 0;
			for (let phy_name in phy_list) {
				let phy = hostapd.data.config[phy_name];
				let config = iface_load_config(phy.phy, phy.radio_idx, phy.orig_file);
				let previous = array_to_obj(phy.orig_bss ?? phy.bss, 'ifname');
				for (let bss in config.bss)
					if (previous[bss.ifname]?.uci != null)
						bss.uci = previous[bss.ifname].uci;
				if (iface_set_config(phy_name, config) === false)
					error = libubus.STATUS_UNKNOWN_ERROR;
			}

			return error;
		}
	},
	apsta_state: {
		args: {
			phy: "",
			radio: 0,
			up: true,
			frequency: 0,
			sec_chan_offset: 0,
			chandef: {},
			transition_token: '',
			station_state: '',
			csa: true,
			csa_count: 0,
			no_link: true,
		},
		call: function(req) {
			let phy = phy_name(req.args.phy, req.args.radio);
			if (req.args.up == null || !phy)
				return libubus.STATUS_INVALID_ARGUMENT;

			let config = hostapd.data.config[phy];
			if (!config || !config.bss || !config.bss[0] || !config.bss[0].ifname)
				return 0;

			let iface = hostapd.interfaces[phy];
			if (!iface)
				return 0;

			let tx = hostapd.data.apsta_pending[phy];
			if (tx && req.args.transition_token == tx.token) {
				if (tx.phase == 'resuming' && tx.follow &&
				    req.args.station_state == 'COMPLETED' && req.args.chandef) {
					if (!iface.channel_status(req.args.chandef)?.matches)
						apsta_fail(tx, 'STA resumed on a different channel');
					else {
						delete hostapd.data.apsta_pending[phy];
						tx.timer.cancel();
					}
				}
				return 0;
			}
			if (config.station_phy) {
				if (!req.args.up) {
					if (req.args.station_state == 'DISCONNECTED')
						delete hostapd.data.apsta_freq[phy];
					if (req.args.station_state == 'AUTHENTICATING') {
						apsta_cancel(phy, true);
						if (!iface.stop())
							return libubus.STATUS_UNKNOWN_ERROR;
					} else if (!iface.channel_status()?.ready) {
						apsta_follow(phy, config, iface, null, false);
					}
					return 0;
				}
				if (req.args.frequency) {
					if (!req.args.chandef)
						return libubus.STATUS_INVALID_ARGUMENT;
					hostapd.data.apsta_freq[phy] = req.args.frequency;
					return apsta_follow(phy, config, iface, req.args.chandef,
						true, req.args.csa ? req.args.csa_count : null)
						? 0 : libubus.STATUS_UNKNOWN_ERROR;
				}
				return 0;
			}

			if (!req.args.up) {
				delete hostapd.data.apsta_freq[phy];
				hostapd.data.apsta_stopped[phy] = true;
				return iface.stop() ? 0 : libubus.STATUS_UNKNOWN_ERROR;
			}

			if (req.args.frequency)
				hostapd.data.apsta_freq[phy] = req.args.frequency;
			else if (req.args.no_link && hostapd.data.apsta_freq[phy]) {
				/*
				 * The station gave up the link that dictated this radio's
				 * channel. Hand the radio back to its own configuration
				 * rather than leaving the AP on the channel the station
				 * happened to use last.
				 */
				delete hostapd.data.apsta_freq[phy];

				if (iface_channel_switch(phy, config)) {
					delete hostapd.data.apsta_stopped[phy];
					return 0;
				}

				let phydev = phy_open(config.phy, config.radio_idx);
				if (phydev)
					iface_restart(phydev, config, config);

				return 0;
			}

			let freq_info;
			if (req.args.frequency) {
				freq_info = iface_freq_info(iface, config, req.args);
				if (!freq_info)
					return libubus.STATUS_UNKNOWN_ERROR;

				if (req.args.csa) {
					freq_info.csa_count = req.args.csa_count ?? 10;
					let ret = iface.switch_channel(freq_info);
					if (!ret)
						return libubus.STATUS_UNKNOWN_ERROR;

					delete hostapd.data.apsta_stopped[phy];
					return 0;
				}
			}

			let ret = iface.start(freq_info);
			if (!ret)
				return libubus.STATUS_UNKNOWN_ERROR;

			delete hostapd.data.apsta_stopped[phy];
			return 0;
		}
	},
	switch_channel: {
		args: {
			phy: "",
			radio: 0,
			csa_count: 0,
			sec_channel: 0,
			oper_chwidth: 0,
			frequency: 0,
			center_freq1: 0,
			center_freq2: 0,
		},
		call: function(req) {
			let phy = phy_name(req.args.phy, req.args.radio);
			if (!req.args.frequency || !phy)
				return libubus.STATUS_INVALID_ARGUMENT;

			let iface = hostapd.interfaces[phy];
			if (!iface)
				return libubus.STATUS_NOT_FOUND;

			req.args.csa_count ??= 10;
			let ret = iface.switch_channel(req.args);
			if (!ret)
				return libubus.STATUS_UNKNOWN_ERROR;

			return 0;
		},
	},
	mld_set: {
		args: {
			config: {}
		},
		call: function(req) {
			if (!req.args.config)
				return libubus.STATUS_INVALID_ARGUMENT;

			mld_set_config(req.args.config);

			return {
				pid: hostapd.getpid()
			};
		}
	},
	config_reset: {
		args: {
		},
		call: function(req) {
			for (let name in hostapd.data.config)
				iface_set_config(name);
			mld_set_config({});
			return 0;
		}
	},
	config_set: {
		args: {
			phy: "",
			radio: 0,
			config: "",
			prev_config: "",
			uci: {},
		},
		call: function(req) {
			let phy = req.args.phy;
			let radio = req.args.radio;
			let name = phy_name(phy, radio);
			let file = req.args.config;
			let prev_file = req.args.prev_config;

			if (!phy)
				return libubus.STATUS_INVALID_ARGUMENT;

			if (prev_file && !hostapd.data.config[name]) {
				let config = iface_load_config(phy, radio, prev_file);
				if (config)
					config.radio.data = [];
				hostapd.data.config[name] = config;
			}

			let config = iface_load_config(phy, radio, file);
			for (let bss in config.bss)
				bss.uci = req.args.uci ? req.args.uci[bss.ifname] : null;

			hostapd.printf(`Set new config for phy ${name}: ${file}`);
			if (iface_set_config(name, config) === false)
				return libubus.STATUS_UNKNOWN_ERROR;

			if (hostapd.data.auth_obj)
				hostapd.data.auth_obj.notify("reload", { phy, radio });

			return {
				pid: hostapd.getpid()
			};
		}
	},
	config_add: {
		args: {
			iface: "",
			config: "",
		},
		call: function(req) {
			if (!req.args.iface || !req.args.config)
				return libubus.STATUS_INVALID_ARGUMENT;

			if (hostapd.add_iface(`bss_config=${req.args.iface}:${req.args.config}`) < 0)
				return libubus.STATUS_INVALID_ARGUMENT;

			return {
				pid: hostapd.getpid()
			};
		}
	},
	config_remove: {
		args: {
			iface: ""
		},
		call: function(req) {
			if (!req.args.iface)
				return libubus.STATUS_INVALID_ARGUMENT;

			hostapd.remove_iface(req.args.iface);
			return 0;
		}
	},
	bss_info: {
		args: {
			iface: ""
		},
		call: function(req) {
			if (!req.args.iface)
				return libubus.STATUS_INVALID_ARGUMENT;

			let config = bss_config(req.args.iface);
			if (!config)
				return libubus.STATUS_NOT_FOUND;

			let bss = config[1];
			config = config[0];
			let ret = {};

			for (let line in [ ...config.radio.data, ...bss.data ]) {
				let fields = split(line, "=", 2);
				let name = fields[0];
				if (hostapd.data.bss_info_fields[name])
					ret[name] = fields[1];
			}

			return ret;
		}
	},
	mbo_assoc_disallow: {
		args: {
			iface: "",
			reason: 0,
		},
		call: function(req) {
			if (!req.args.iface)
				return libubus.STATUS_INVALID_ARGUMENT;

			// Every link of an AP MLD is a BSS of its own, and each builds
			// its own Beacon.
			let found = false;
			for (let phy, bss_list in hostapd.bss) {
				let bss = bss_list[req.args.iface];
				if (!bss)
					continue;

				found = true;
				if (bss.ctrl(`SET mbo_assoc_disallow ${+req.args.reason}`) != "OK")
					return libubus.STATUS_UNKNOWN_ERROR;
			}

			return found ? 0 : libubus.STATUS_NOT_FOUND;
		}
	},
	mld_link_remove: {
		args: {
			phy: "",
			radio: 0,
			iface: "",
			count: 0,
		},
		call: function(req) {
			let phy = phy_name(req.args.phy, req.args.radio);
			if (!phy || !req.args.iface || !req.args.count ||
			    req.args.count < 0 || req.args.count > 0xffff)
				return libubus.STATUS_INVALID_ARGUMENT;

			let bss = hostapd.bss[phy]?.[req.args.iface];
			if (!bss)
				return libubus.STATUS_NOT_FOUND;

			let removal = bss.link_remove?.(req.args.count);
			if (removal == null)
				return libubus.STATUS_NOT_SUPPORTED;

			return removal;
		}
	},
	status: {
		args: {},
		call: function(req) {
			let interfaces = {};

			for (let phy_name, config in hostapd.data.config) {
				if (!config || !config.bss)
					continue;

				let is_pending = !!hostapd.data.pending_config[phy_name] ||
					!!hostapd.data.apsta_pending[phy_name];
				let iface = hostapd.interfaces[phy_name];
				let state = iface?.state();
				let bss_state = iface?.channel_status()?.bss;

				for (let bss in config.bss) {
					let is_running = !!bss_state?.[bss.ifname]?.beaconing && !is_pending;
					let ifname = bss.ifname;
					let entry = interfaces[ifname];

					if (bss.mld_ap) {
						if (!entry) {
							let mld = hostapd.data.mld[ifname];
							entry = interfaces[ifname] = {
								wiphy: config.phy,
								macaddr: mld ? mld.macaddr : bss.mld_bssid,
								links: {},
							};
						}
						entry.links[config.radio_idx ?? 0] = {
							radio: config.radio_idx ?? 0,
							macaddr: bss.bssid,
							running: is_running,
							pending: is_pending,
							state,
						};
					} else {
						entry = {
							wiphy: config.phy,
							macaddr: bss.bssid,
							running: is_running,
							pending: is_pending,
							state,
						};
						if (config.radio_idx != null && config.radio_idx >= 0)
							entry.radio = config.radio_idx;
						interfaces[ifname] = entry;
					}
				}
			}

			return { interfaces };
		}
	},
	dpp_channel: {
		args: {},
		call: function(req) {
			let channel;
			let on_request = (chan_req) => dpp_channel_handle_request(channel, chan_req);
			let on_disconnect = () => dpp_channel_handle_disconnect(channel);

			channel = req.new_channel(on_request, on_disconnect, 1);
			if (!channel)
				return libubus.STATUS_UNKNOWN_ERROR;

			return 0;
		}
	},
};

hostapd.data.ubus = ubus;
hostapd.data.obj = ubus.publish("hostapd", main_obj);

hostapd.data.wpas_watch = ubus.subscriber(() => 0, () => {
	let lost = values(hostapd.data.apsta_pending);
	uloop.timer(0, () => {
		for (let tx in lost)
			apsta_fail(tx, 'STA owner disconnected');
	});
}, [ 'wpa_supplicant' ]);
hostapd.data.wpas_watch.subscribe('wpa_supplicant');


let auth_obj = {};
hostapd.data.auth_obj = ubus.publish("hostapd-auth", auth_obj);
hostapd.udebug_set("hostapd", hostapd.data.ubus);

function bss_event(type, name, data) {
	let ubus = hostapd.data.ubus;

	data ??= {};
	data.name = name;
	hostapd.data.obj.notify(`bss.${type}`, data, null, null, null, -1);
	ubus.call("service", "event", { type: `hostapd.${name}.${type}`, data: {} });
}

function wps_ap_values(cred)
{
	if (type(cred.ssid) != 'string' || length(cred.ssid) < 1 ||
	    length(cred.ssid) > 32 || index(cred.ssid, '\x00') >= 0 ||
	    type(cred.key) != 'string' || index(cred.key, '\x00') >= 0 ||
	    cred.ieee80211w < 0 || cred.ieee80211w > 2)
		return null;

	// These are native WPS Authentication/Encryption Type attributes.
	// WEP and enterprise credentials have no complete personal UCI profile.
	let mode = { '2': 'psk', '32': 'psk2', '34': 'psk-mixed' }[sprintf('%d', cred.auth_type)];
	let cipher = { '4': 'tkip', '8': 'ccmp', '12': 'tkip+ccmp' }[sprintf('%d', cred.encr_type)];
	let pmf = cred.ieee80211w;
	if (cred.auth_type == 1 && cred.encr_type == 1 &&
	    !length(cred.key) && !pmf)
		return { ssid: cred.ssid, encryption: 'none', key: null,
			 ieee80211w: '0', sae_password: null, wps_state: '2' };
	if (!mode || !cipher || length(cred.key) < 8 || length(cred.key) > 64 ||
	    (length(cred.key) == 64 && !match(cred.key, /^[0-9a-fA-F]{64}$/)) ||
	    (pmf && (mode == 'psk' || cipher != 'ccmp')))
		return null;
	if (cred.add_sae && (cred.auth_type & 32) && length(cred.key) < 64) {
		if (cipher != 'ccmp')
			return null;
		mode = 'sae-mixed';
		if (!pmf)
			pmf = 1;
	}
	return { ssid: cred.ssid, encryption: mode + '+' + cipher, key: cred.key,
		 ieee80211w: sprintf('%d', pmf), sae_password: null, wps_state: '2' };
}

return {
	wps_credential: function(phy, ifname, iface, cred) {
		let config = hostapd.data.config[phy];
		let bss = filter(config?.bss ?? [], (v) => v.ifname == ifname);
		if (length(bss) != 1 || !hostapd.bss[phy] ||
		    hostapd.bss[phy][ifname] != iface)
			return false;
		let owner = bss[0].uci;
		let devices = owner?.expected?.device;
		if (type(owner?.section) != 'string' || !length(owner.section) ||
		    type(owner.device) != 'string' || !length(owner.device) ||
		    type(owner.expected) != 'object' ||
		    owner.expected['.type'] != 'wifi-iface' ||
		    owner.expected.mode != 'ap' ||
		    type(owner.expected_device) != 'object' ||
		    owner.expected_device['.type'] != 'wifi-device' ||
		    !((type(devices) == 'string' && devices == owner.device) ||
		      (type(devices) == 'array' && length(devices) == 1 &&
		       devices[0] == owner.device)))
			return false;
		let values = wps_ap_values(cred);
		if (!values)
			return false;

		// This is the same registered ubus context that owns config_set.
		// A synchronous call queues nested INVOKE messages until the current
		// native WPS/SOAP callback unwinds. Commit and committed-wireless
		// reload acceptance precede protocol success.
		let result = ubus.call('uci', 'wireless_enroll', { ...owner, mode: 'ap', values });
		if (result?.status != 'saved') {
			hostapd.printf('WPS AP settings on ' + ifname + ': ' +
				       (result?.status ?? 'transaction failed'));
			return false;
		}
		return true;
	},
	wps_state_changed: function() {
		hostapd.data.obj.notify("wps.state", {}, null, null, null, -1);
	},
	iface_state: function(phy, iface, state, channel_changed) {
		let tx = hostapd.data.apsta_pending[phy];
		if (channel_changed && hostapd.data.config[phy]?.station_phy &&
		    hostapd.interfaces[phy] == iface && iface.channel_status()?.ready &&
		    !iface.update_beacons()) {
			hostapd.printf(`Failed to refresh AP beacons after shared channel switch on ${phy}`);
			apsta_cancel(phy, true);
			iface.stop();
			return;
		}
		if (tx && tx.iface == iface)
			apsta_check(tx);
	},
	shutdown: function() {
		for (let phy in hostapd.data.config)
			iface_set_config(phy);
		hostapd.udebug_set(null);
		hostapd.data.ubus.disconnect();
	},
	bss_create: function(phy, name, obj) {
		phy = hostapd.data.config[phy];
		if (!phy)
			return;

		if (phy.radio_idx != null && phy.radio_idx >= 0)
			wdev_set_radio_mask(name, 1 << phy.radio_idx);
	},
	bss_add: function(phy, name, obj) {
		bss_event("add", name);
	},
	bss_reload: function(phy, name, obj, reconf) {
		bss_event("reload", name, { reconf: reconf != 0 });
	},
	bss_remove: function(phy, name, obj) {
		delete hostapd.data.dpp_hooks[name];
		bss_event("remove", name);
	},
	bss_link_removed: function(phy, name, obj) {
		mld_link_bss_remove(phy, name);
	},
	sta_auth: function(iface, sta) {
		let msg = { iface, sta };
		let ret = {};
		let data_cb = (type, data) => {
			ret = { ...ret, ...data };
		};
		if (hostapd.data.auth_obj)
			hostapd.data.auth_obj.notify("sta_auth", msg, data_cb, null, null, 1000);
		return ret;
	},
	sta_connected: function(iface, sta, data) {
		let msg = { iface, sta, ...data };
		let ret = {};
		let data_cb = (type, data) => {
			ret = { ...ret, ...data };
		};
		if (hostapd.data.auth_obj)
			hostapd.data.auth_obj.notify("sta_connected", msg, data_cb, null, null, 1000);
		return ret;
	},
	dpp_rx_action: function(iface, src, frame_type, freq, frame) {
		let response = dpp_rx_via_channel(iface, "rx_action", {
			ifname: iface, src, frame_type, freq, frame,
		});
		if (response && response.handled)
			return true;
		return false;
	},
	dpp_rx_gas: function(iface, src, dialog_token, query, freq) {
		let response = dpp_rx_via_channel(iface, "rx_gas", {
			ifname: iface, src, dialog_token, query, freq,
		});
		if (response && response.response)
			return response.response;
		if (response && response.pending)
			return true;
		return null;
	},
	wps_m7_rx: function(ifname, addr, data) {
		let response = dpp_rx_via_channel(ifname, "wps_m7_rx", {
			ifname, addr, data,
		});
		if (!response)
			return null;
		return response;
	},
};

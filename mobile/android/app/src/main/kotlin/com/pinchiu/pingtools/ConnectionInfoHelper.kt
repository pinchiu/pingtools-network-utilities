package com.pinchiu.pingtools

import android.content.Context
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.TrafficStats
import android.net.wifi.WifiInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.provider.Settings
import android.telephony.TelephonyManager
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.NetworkInterface

/**
 * Collects connection and telemetry details for the Flutter method channel.
 * Every framework call is individually guarded: missing permissions simply
 * produce nulls.
 */
object ConnectionInfoHelper {

    fun collect(context: Context): Map<String, Any?> {
        val app = context.applicationContext
        val manager = app.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
        val active = view(manager, activeNetwork(manager))
        // While a VPN is active its LinkProperties describe the tunnel (a 10.x
        // address and no LAN gateway). Search ConnectivityManager.allNetworks
        // for the underlying Wi-Fi/Ethernet network instead so local IP,
        // prefix, gateway and Wi-Fi details keep describing the real LAN.
        val lan = selectLan(manager, active)
        val lanLink = lan.linkProperties
        // A VPN-only device has no underlying LAN: skip the tunnel addresses
        // and let interface enumeration find the physical interface instead.
        val lanIsVpn = lan.capabilities?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true

        val addresses = localAddresses(manager, if (lanIsVpn) null else lanLink)
        val gateway = if (lanIsVpn) null else defaultIpv4Gateway(lanLink)
        // DNS intentionally follows the routing network (possibly the VPN) so
        // name resolution keeps matching how traffic actually flows.
        val dns = dnsServers(active.linkProperties ?: lanLink)
        val wifi = readWifi(app, lan.capabilities)
        val isVpn = active.capabilities?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true

        return mapOf(
            "connectionType" to connectionType(active.capabilities),
            "localIpv4" to addresses.ipv4,
            "localIpv6" to addresses.ipv6,
            "prefixLength" to addresses.prefixLength,
            "gateway" to gateway,
            "dnsServers" to dns,
            "isVpn" to isVpn,
            "mobileOperator" to readOperator(app),
            "deviceName" to readDeviceName(app),
            "cellularSignalPercent" to readCellularSignalPercent(app),
            "wifi" to wifi,
        )
    }

    /**
     * Lightweight live-telemetry sample polled by the dashboard. Counters come
     * from [TrafficStats]; -1 means the platform does not expose them.
     */
    fun telemetry(context: Context): Map<String, Any?> {
        val app = context.applicationContext
        val manager = app.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
        val active = view(manager, activeNetwork(manager))
        val lan = selectLan(manager, active)
        val wifi = readWifi(app, lan.capabilities)

        return mapOf(
            "timestampMs" to System.currentTimeMillis(),
            "deviceName" to readDeviceName(app),
            "wifiSsid" to wifi?.get("ssid"),
            "wifiSignalPercent" to wifi?.get("signalPercent"),
            "wifiRssiDbm" to wifi?.get("rssiDbm"),
            "mobileOperator" to readOperator(app),
            "cellularSignalPercent" to readCellularSignalPercent(app),
            "rxBytes" to runCatching { TrafficStats.getTotalRxBytes() }.getOrDefault(-1L),
            "txBytes" to runCatching { TrafficStats.getTotalTxBytes() }.getOrDefault(-1L),
        )
    }

    fun appVersion(context: Context): String = try {
        context.packageManager.getPackageInfo(context.packageName, 0).versionName ?: "2.0.0"
    } catch (_: Exception) {
        "2.0.0"
    }

    private data class NetworkView(
        val capabilities: NetworkCapabilities?,
        val linkProperties: LinkProperties?,
    )

    private data class LocalAddresses(
        val ipv4: String?,
        val ipv6: String?,
        val prefixLength: Int?,
    )

    private data class WifiSnapshot(
        val ssid: String? = null,
        val bssid: String? = null,
        val rssiDbm: Int? = null,
        val linkSpeedMbps: Int? = null,
        val frequencyMhz: Int? = null,
    )

    private fun activeNetwork(manager: ConnectivityManager?): Network? = try {
        manager?.activeNetwork
    } catch (_: Exception) {
        null
    }

    private fun view(manager: ConnectivityManager?, network: Network?): NetworkView {
        if (manager == null || network == null) return NetworkView(null, null)
        return NetworkView(
            capabilities = runCatching { manager.getNetworkCapabilities(network) }.getOrNull(),
            linkProperties = runCatching { manager.getLinkProperties(network) }.getOrNull(),
        )
    }

    private fun isLanTransport(capabilities: NetworkCapabilities?): Boolean {
        if (capabilities == null) return false
        if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) return false
        return capabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
            capabilities.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
    }

    private fun selectLan(manager: ConnectivityManager?, active: NetworkView): NetworkView {
        if (isLanTransport(active.capabilities)) return active
        if (manager == null) return active
        val candidates = runCatching { manager.allNetworks }.getOrNull().orEmpty()
            .map { view(manager, it) }
            .filter { isLanTransport(it.capabilities) }
        return candidates.firstOrNull {
            it.capabilities?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true
        } ?: candidates.firstOrNull() ?: active
    }

    private fun connectionType(capabilities: NetworkCapabilities?): String = when {
        capabilities == null -> "Offline"
        capabilities.hasTransport(NetworkCapabilities.TRANSPORT_VPN) -> "VPN"
        capabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "Wi-Fi"
        capabilities.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "Cellular"
        capabilities.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "Ethernet"
        capabilities.hasTransport(NetworkCapabilities.TRANSPORT_BLUETOOTH) -> "Bluetooth"
        else -> "Other"
    }

    private fun dnsServers(linkProperties: LinkProperties?): List<String> = try {
        linkProperties?.dnsServers
            ?.mapNotNull { it.hostAddress?.substringBefore('%')?.takeIf { host -> host.isNotBlank() } }
            ?.distinct()
            .orEmpty()
    } catch (_: Exception) {
        emptyList()
    }

    /**
     * Prefers the LAN link properties; interface enumeration is only a fallback
     * and skips VPN interfaces so a tunnel never shadows the physical address.
     */
    private fun localAddresses(
        manager: ConnectivityManager?,
        linkProperties: LinkProperties?,
    ): LocalAddresses {
        val fromLink = linkAddresses(linkProperties)
        if (fromLink.ipv4 != null || fromLink.ipv6 != null) return fromLink
        return interfaceAddresses(manager)
    }

    private fun linkAddresses(linkProperties: LinkProperties?): LocalAddresses {
        if (linkProperties == null) return LocalAddresses(null, null, null)
        var ipv4: String? = null
        var ipv4Private = false
        var ipv6: String? = null
        var prefix: Int? = null
        try {
            for (linkAddress in linkProperties.linkAddresses) {
                val addr = linkAddress.address ?: continue
                val host = addr.hostAddress?.substringBefore('%') ?: continue
                when (addr) {
                    is Inet4Address -> {
                        if (addr.isLoopbackAddress) continue
                        val isPrivate = addr.isSiteLocalAddress
                        if (ipv4 == null || (isPrivate && !ipv4Private)) {
                            ipv4 = host
                            prefix = linkAddress.prefixLength
                            ipv4Private = isPrivate
                        }
                    }
                    is Inet6Address -> {
                        if (addr.isLoopbackAddress || addr.isLinkLocalAddress) continue
                        if (ipv6 == null) ipv6 = host
                    }
                }
            }
        } catch (_: Exception) {
            // Best effort.
        }
        return LocalAddresses(ipv4, ipv6, prefix)
    }

    private fun interfaceAddresses(manager: ConnectivityManager?): LocalAddresses {
        var ipv4: String? = null
        var ipv4Private = false
        var ipv6: String? = null
        var prefix: Int? = null
        try {
            val vpnNames = vpnInterfaceNames(manager)
            val interfaces = NetworkInterface.getNetworkInterfaces() ?: return LocalAddresses(null, null, null)
            while (interfaces.hasMoreElements()) {
                val iface = interfaces.nextElement()
                if (!iface.isUp || iface.isLoopback) continue
                if (vpnNames.contains(iface.name)) continue
                for (address in iface.interfaceAddresses) {
                    val host = address.address?.hostAddress?.substringBefore('%') ?: continue
                    when (val addr = address.address) {
                        is Inet4Address -> {
                            val isPrivate = addr.isSiteLocalAddress
                            if (ipv4 == null || (isPrivate && !ipv4Private)) {
                                ipv4 = host
                                prefix = address.networkPrefixLength.toInt()
                                ipv4Private = isPrivate
                            }
                        }
                        is Inet6Address -> {
                            if (!addr.isLinkLocalAddress && !addr.isLoopbackAddress) ipv6 = host
                        }
                    }
                }
            }
        } catch (_: Exception) {
            // Best effort.
        }
        return LocalAddresses(ipv4, ipv6, prefix)
    }

    private fun vpnInterfaceNames(manager: ConnectivityManager?): Set<String> {
        if (manager == null) return emptySet()
        return try {
            manager.allNetworks.mapNotNull { network ->
                val caps = manager.getNetworkCapabilities(network) ?: return@mapNotNull null
                if (!caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) return@mapNotNull null
                manager.getLinkProperties(network)?.interfaceName
            }.toSet()
        } catch (_: Exception) {
            emptySet()
        }
    }

    private fun defaultIpv4Gateway(linkProperties: LinkProperties?): String? = try {
        val routes = linkProperties?.routes.orEmpty()
        (routes.firstOrNull { it.isDefaultRoute && it.gateway is Inet4Address }
            ?: routes.firstOrNull { it.gateway is Inet4Address })
            ?.gateway
            ?.hostAddress
    } catch (_: Exception) {
        null
    }

    private fun readDeviceName(context: Context): String? = try {
        Settings.Global.getString(context.contentResolver, "device_name")
            ?.takeIf { it.isNotBlank() }
            ?: Build.MODEL.takeIf { it.isNotBlank() }
    } catch (_: Exception) {
        Build.MODEL.takeIf { it.isNotBlank() }
    }

    private fun readOperator(context: Context): String? = try {
        val telephony = context.getSystemService(Context.TELEPHONY_SERVICE) as? TelephonyManager
        telephony?.networkOperatorName?.takeIf { it.isNotBlank() }
            ?: telephony?.simOperatorName?.takeIf { it.isNotBlank() }
    } catch (_: Exception) {
        null
    }

    /**
     * Maps the platform signal level (0..4) onto a 0..100 percentage. Any
     * permission or platform error yields null instead of a bogus reading.
     */
    private fun readCellularSignalPercent(context: Context): Int? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) return null
        return try {
            val telephony = context.getSystemService(Context.TELEPHONY_SERVICE) as? TelephonyManager
                ?: return null
            val strength = telephony.signalStrength ?: return null
            val fromCells = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                strength.cellSignalStrengths
                    .mapNotNull { it.level.takeIf { level -> level >= 0 } }
                    .maxOrNull()
            } else {
                null
            }
            @Suppress("DEPRECATION")
            val level = fromCells ?: strength.level
            (level.coerceIn(0, 4) * 100) / 4
        } catch (_: Exception) {
            null
        }
    }

    private fun readWifi(context: Context, capabilities: NetworkCapabilities?): Map<String, Any?>? {
        val snapshots = mutableListOf<WifiSnapshot>()

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            try {
                (capabilities?.transportInfo as? WifiInfo)?.let { snapshots += snapshot(it) }
            } catch (_: Exception) {
                // Redacted or unavailable for this network; fall through.
            }
        }
        try {
            @Suppress("DEPRECATION")
            val manager = context.getSystemService(Context.WIFI_SERVICE) as? WifiManager
            manager?.connectionInfo?.let { snapshots += snapshot(it) }
        } catch (_: Exception) {
            // Permission denied for SSID/BSSID; keep whatever we already have.
        }

        val ssid = snapshots.firstNotNullOfOrNull { it.ssid }
        val bssid = snapshots.firstNotNullOfOrNull { it.bssid }
        val rssi = snapshots.firstNotNullOfOrNull { it.rssiDbm }
        val linkSpeed = snapshots.firstNotNullOfOrNull { it.linkSpeedMbps }
        val frequency = snapshots.firstNotNullOfOrNull { it.frequencyMhz }

        if (ssid == null && bssid == null && rssi == null && linkSpeed == null && frequency == null) {
            return null
        }

        return mapOf(
            "ssid" to ssid,
            "bssid" to bssid,
            "rssiDbm" to rssi,
            "linkSpeedMbps" to linkSpeed,
            "frequencyMhz" to frequency,
            "signalPercent" to rssi?.let { ((it + 100) * 2).coerceIn(0, 100) },
        )
    }

    private fun snapshot(info: WifiInfo): WifiSnapshot = try {
        WifiSnapshot(
            ssid = info.ssid
                ?.removeSurrounding("\"")
                ?.takeUnless { it == "<unknown ssid>" || it.isBlank() || it.startsWith("0x") },
            bssid = info.bssid
                ?.takeUnless { it == "02:00:00:00:00:00" || it.isBlank() },
            rssiDbm = info.rssi.takeUnless { it == 0 || it <= -127 },
            linkSpeedMbps = info.linkSpeed.takeIf { it > 0 },
            frequencyMhz = info.frequency.takeIf { it > 0 },
        )
    } catch (_: Exception) {
        WifiSnapshot()
    }
}

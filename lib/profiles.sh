#!/usr/bin/env bash
# shellcheck disable=SC2034  # tables/constants are consumed by the apply/rollback libs that source this file
# profiles.sh — package policy for FireTV+ (sourced by firetv-plus.sh).
#
# Consolidated from the measured Fire OS 6 optimization rounds on an
# AFTMM / Fire OS 6.7.1.1 (API 25) stick. Lists are deliberately static:
# every entry was verified disableable (or safely stub-revertible) on that
# build, and everything here is checked against PROTECTED_PACKAGES before
# anything is touched. Packages that are absent on your model are skipped.

# ---------------------------------------------------------------------------
# Never disable. Fire OS refuses some of these itself ("Cannot disable a
# protected package"); the rest are core, connectivity, input, DRM/WebView
# or settings plumbing whose loss would break the box. Alexa, the Amazon
# Appstore, Wi-Fi, Bluetooth remote, HDMI-CEC, DRM, WebView, Settings and
# all user apps are kept intact by the Safe profile.
# ---------------------------------------------------------------------------
PROTECTED_PACKAGES=(
  # Fire OS protected packages (verified refusals) + OTA plumbing
  com.amazon.tv.launcher com.amazon.device.software.ota com.amazon.device.software.ota.override
  com.amazon.venezia com.amazon.adep com.amazon.ftvads.deeplinking com.amazon.client.metrics
  com.amazon.device.metrics com.amazon.minerva.client.api com.amazon.device.logmanager
  com.amazon.device.crashmanager com.amazon.diode com.fireos.usagestats.proxy
  com.amazon.tv.csapp com.amazon.tv.oobe com.amazon.tcomm com.amazon.securitysyncclient
  com.amazon.whisperlink.core.android
  # Home / shell / input / settings backend (RemoteSettingsAndroid)
  com.amazon.firehomestarter com.android.systemui com.android.settings com.amazon.tv.settings.v2
  com.amazon.tv.settings.core com.amazon.tv.keypolicymanager com.android.providers.settings
  com.amazon.device.settings
  # HDMI-CEC / IR equipment control + settings UI
  com.amazon.tv.devicecontrol com.amazon.tv.devicecontrolsettings
  # Shell / installer / providers Fire OS needs to stay alive
  com.android.shell com.android.packageinstaller com.android.defcontainer
  com.android.providers.downloads com.android.externalstorage com.android.documentsui
  com.android.certinstaller com.android.keychain com.android.vpndialogs com.android.proxyhandler
  com.android.pacprocessor com.android.statementservice com.android.backupconfirm
  com.android.sharedstoragebackup com.android.wallpaperbackup com.android.wallpapercropper
  com.android.onetimeinitializer com.android.managedprovisioning
  com.android.vending
  # Wi-Fi / network
  com.amazon.connectivitycontroller com.amazon.net.smartconnect
  com.amazon.android.service.networkmonitor com.amazon.accessoryconfigservice
  com.android.providers.media
  # Bluetooth / remote (bricking risk if broken)
  com.android.bluetooth com.android.bluetoothmidiservice com.amazon.fireinputdevices
  com.amazon.autopairservice com.amazon.device.bluetoothkeymaplib com.amazon.device.bluetoothpa
  com.amazon.device.bluetoothdfu com.amazon.device.blepa com.amazon.device.smartkeymanager
  com.amazon.franktvinput com.amazon.tv.ime com.amazon.avsyncslider
  # HDMI / TV input / CEC
  com.amazon.tifobserver com.android.providers.tv com.amazon.providers.tv
  com.amazon.tv.ottssocompanionapp
  # MediaTek HAL / core Android / WebView / DRM / identity
  android amazon.fireos android.amazon.perm android.ext.shared android.ext.services
  com.amazon.webview com.amazon.webview.chromium com.android.webview com.amazon.media.tv
  com.amazon.aiondec com.amazon.dcpclient com.amazon.imp com.amazon.appaccesskeyprovider
  com.amazon.identity.auth.device.authorization com.amazon.providers
  com.amazon.providers.contentsupport com.amazon.metrics.api amazon.jackson19
  com.fireos.arcus.proxy
)

# HomeBridge itself plus common custom-launcher / VPN packages: never
# package-disabled and never parked (they must survive to be useful).
DO_NOT_TOUCH_ALWAYS=(
  tv.dumbtv.homebridge tv.dumbtv.home dnsfilter.android
)

is_protected() {
  local p="$1" x
  case "$p" in
    com.mediatek.*|com.amazon.dcp|com.amazon.dcp.contracts.*|com.amazon.webview*|\
    com.android.providers.calendar|\
    com.android.providers.contacts|com.android.providers.userdictionary|\
    com.android.location.fused)
      return 0 ;;
  esac
  for x in "${PROTECTED_PACKAGES[@]}"; do [ "$x" = "$p" ] && return 0; done
  return 1
}

is_do_not_touch() {
  local p="$1" x
  is_protected "$p" && return 0
  for x in "${DO_NOT_TOUCH_ALWAYS[@]}"; do [ "$x" = "$p" ] && return 0; done
  # The detected custom launcher is never disabled/parked either.
  if [ -n "${DETECTED_LAUNCHER_PKG:-}" ] && [ "$p" = "$DETECTED_LAUNCHER_PKG" ]; then
    return 0
  fi
  return 1
}

# ---------------------------------------------------------------------------
# Safe debloat (Safe + Max). Ads / telemetry / sponsored rows / clutter /
# unused Amazon media apps. Zero Alexa, Appstore, casting or sync loss.
# com.amazon.ftv.screensaver is deliberately NOT here: Safe only turns the
# screensaver off via settings; Max disables the package behind a gate.
# ---------------------------------------------------------------------------
SAFE_PACKAGES=(
  # ads / bidding / promos / sponsored rows
  com.amazon.kso.blackbird com.amazon.avls.experience com.amazon.device.sale.service
  com.amazon.minitv.android.app com.amazon.stillwatching.activity
  com.amazon.storm.lightning.tutorial com.amazon.platform.fdrw com.amazon.tv.consents
  # clutter / legal / support UIs
  com.amazon.tv.legalresources com.amazon.tv.legal.notices com.amazon.tv.support
  com.amazon.csm.htmlruntime com.amazon.device.rdmapplication com.android.printspooler
  com.android.dreams.basic com.svox.pico com.amazon.kindleautomatictimezone
  com.amazon.device.lowstoragemanager com.amazon.tv.resolutioncycler
  com.google.android.athome.globalkeyinterceptor
  # unused media apps
  com.amazon.bueller.photos com.imdb.livingroom.firetv com.amazon.imdb.tv.android.app
  com.amazon.cloud9 com.amazon.ssm com.android.providers.downloads.ui
  # persistent telemetry / sync with no user-visible function
  com.amazon.ftv.xpicker com.amazon.neodelegate com.amazon.alta.h2clientservice
  com.amazon.neopactservice com.amazon.ods.kindleconnect
)

# ---------------------------------------------------------------------------
# Aggressive debloat (Max only, non-Alexa). Loses Kids/FreeTime profiles,
# casting/mirroring receivers, Amazon cloud sync and app-store background
# plumbing. Voice search still works. (com.amazon.device.settings from the
# original Tier-2 list is dropped on purpose: it is the Settings backend
# and is in PROTECTED_PACKAGES.)
# ---------------------------------------------------------------------------
MAX_PACKAGES=(
  com.amazon.tahoe                        # FreeTime / Kids profiles
  com.amazon.cast.sink com.amazon.awvflingreceiver com.amazon.ssdpservice
  com.amazon.dialservice com.amazon.storm.lightning.services
  com.amazon.device.sync com.amazon.sync.service com.amazon.sync.provider.ipc
  com.amazon.dcpms.fos.service com.amazon.assetsync.service
  com.amazon.firerestapiframework com.amazon.prism.android.service
  com.amazon.bueller.notification com.amazon.tv.notificationcenter
  com.amazon.aria com.amazon.mvpdauth com.amazon.tv.turnstile com.amazon.recess
  com.amazon.naatyam com.amazon.aca com.amazon.cardinal
  com.amazon.sharingservice.android.client.proxy com.amazon.whisperplay.contracts
  com.amazon.whisperplay.service.install com.amazon.whisperjoin.middleware.np com.amazon.cpl
  com.amazon.device.messaging             # Amazon ADM push
  com.amazon.whad                         # persistent multi-room speaker daemon (not Alexa voice search)
)

# ---------------------------------------------------------------------------
# Alexa stack (Max + explicit opt-in only). Kills voice search and
# "Alexa, switch to HDMI 1". devicecontrol packages are NOT here: they are
# protected HDMI-CEC equipment control and stay untouched.
# ---------------------------------------------------------------------------
ALEXA_PACKAGES=(
  com.amazon.vizzini com.amazon.audiohome com.amazon.wha.mediabrowserservice
  com.amazon.whasettings com.amazon.alexa.externalmediaplayer.fireos
  com.amazon.alexamediaplayer.runtime.ftv com.amazon.alexa.datastore.app
  com.amazon.tv.alexaalerts com.amazon.tv.alexanotifications com.amazon.livedeviceservice
  com.amazon.tv.routing
)

# Disabled Amazon apps whose /data/app update (16-135 MB) sits on top of a
# tiny /system "-stub" APK and is parsed on every boot. Max pulls each APK
# to backups/<device>/stub_updates/ with a SHA-256 manifest BEFORE the
# `pm uninstall` that reverts it to the stub. Only currently-disabled
# packages with a /data/app/base.apk are reverted; anything else is skipped.
STUB_CANDIDATES=(
  com.amazon.cloud9 com.amazon.firebat com.amazon.alexamediaplayer.runtime.ftv
  com.amazon.bueller.music com.amazon.bueller.photos com.amazon.csm.htmlruntime
  com.amazon.aiondec
  com.amazon.ftv.xpicker com.amazon.shoptv.firetv.client com.amazon.ods.kindleconnect
  com.amazon.alexa.datastore.app com.amazon.tv.ffsprovisioneeclient
  com.amazon.shoptv.client com.amazon.gamehub
)

# Boot-receiver pruning (Safe + Max): keeps each app fully functional when
# opened, removes only its boot hook. The VPN's own boot receiver is kept
# on purpose so filtering restores itself after a reboot.
PRUNE_COMPONENTS=(
  tv.mxliptv.app/com.cumberland.sdk.core.broadcast.receiver.BootReceiver
  tv.mxliptv.app/com.cumberland.utils.init.android.AppUpdateReceiver
  tv.mxliptv.app/androidx.work.impl.background.systemalarm.RescheduleReceiver
  io.github.jqssun.airplay/.BootReceiver
  ar.tvplayer.tv/.base.BootReceiver
  com.stremio.one/com.stremio.tv.providers.BootReceiver
  com.github.razenfr.xtratv/androidx.work.impl.background.systemalarm.RescheduleReceiver
  com.esaba.downloader/androidx.work.impl.background.systemalarm.RescheduleReceiver
  org.smarttube.stable/com.liskovsoft.leanbackassistant.channels.UpdateChannelsReceiver
)

# appops starvation for protected packages that cannot be disabled:
# RUN_IN_BACKGROUND + WAKE_LOCK -> ignore. (Includes OTA packages: their
# background wakeups stop, the OTA service itself stays installed.)
APPOPS_TARGETS=(
  com.amazon.venezia com.amazon.client.metrics com.amazon.device.metrics
  com.amazon.device.crashmanager com.amazon.device.logmanager com.amazon.diode
  com.fireos.usagestats.proxy com.amazon.adep com.amazon.ftvads.deeplinking
  com.amazon.whisperlink.core.android com.amazon.tcomm com.amazon.tv.csapp
  com.amazon.tv.oobe com.amazon.securitysyncclient
  com.amazon.device.software.ota com.amazon.device.software.ota.override
  com.amazon.device.rdmapplication com.amazon.device.messaging
)

BRIDGE_PKG="tv.dumbtv.homebridge"
BRIDGE_COMPONENT="tv.dumbtv.homebridge/.HomeBridgeActivity"
SCREENSAVER_PKG="com.amazon.ftv.screensaver"

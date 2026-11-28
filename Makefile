include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-dashboard
PKG_VERSION:=2.0.0
PKG_RELEASE:=8
PKG_LICENSE:=MIT-License
PKG_MAINTAINER:=Mahid
PKG_URL:=https://github.com/OppsError404/luci-app-dashboard

include $(INCLUDE_DIR)/package.mk

define Package/luci-app-dashboard
  SECTION:=luci
  CATEGORY:=LuCI
  TITLE:=Realtime Dashboard with vnStat Backup
  DEPENDS:=+luci-base +cgi-io +rpcd-mod-ucode +rpcd-mod-file +rpcd-mod-iwinfo +ucode +ucode-mod-fs +ucode-mod-ubus +ucode-mod-uci +ucode-mod-math
  PKGARCH:=all
  AUTHOR:=Mahid
endef

define Package/luci-app-dashboard/description
  A modern graphical dashboard for OpenWrt LuCI. 
endef

define Build/Configure
endef

define Build/Compile
	# Compress static assets for flash storage (decompressed to RAM at boot)
	find $(PKG_BUILD_DIR)/www/luci-static/resources/view/dashboard \
	     $(PKG_BUILD_DIR)/www/luci-static/resources/icons \
	     -type f ! -name '*.gz' -exec gzip -9n -kf {} +
endef

LUCI_TMPL_DIR:=/usr/share/ucode/luci/template/dashboard

DASH_VIEW_RES:=/www/luci-static/resources/view/dashboard
DASH_ICONS_RES:=/www/luci-static/resources/icons
LUCI_MENU_DIR:=/usr/share/luci/menu.d
RPCD_ACL_DIR:=/usr/share/rpcd/acl.d

define Dashboard/InstallRuntime
	$(INSTALL_DIR) $(1)/usr/libexec $(1)/usr/share/ucode/luci/dashboard $(1)/usr/share/rpcd/ucode
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/usr/share/ucode/luci/dashboard/*.uc \
	                $(1)/usr/share/ucode/luci/dashboard/
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/usr/share/rpcd/ucode/dashboard.uc \
	                $(1)/usr/share/rpcd/ucode/dashboard.uc
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/usr/libexec/dashboard-collect.uc \
	               $(PKG_BUILD_DIR)/usr/libexec/dashboard-worker.uc \
	               $(PKG_BUILD_DIR)/usr/libexec/dashboard-service.uc \
	               $(PKG_BUILD_DIR)/usr/libexec/dashboard-migrate.uc $(1)/usr/libexec/
endef

define Package/luci-app-dashboard/install
	$(INSTALL_DIR) $(1)$(LUCI_TMPL_DIR)
	$(INSTALL_DIR) $(1)$(DASH_VIEW_RES)
	$(INSTALL_DIR) $(1)$(DASH_ICONS_RES)
	$(INSTALL_DIR) $(1)$(LUCI_MENU_DIR)
	$(INSTALL_DIR) $(1)$(RPCD_ACL_DIR)

	$(INSTALL_DATA) $(PKG_BUILD_DIR)/usr/share/ucode/luci/template/dashboard/dashboard.ut \
	                $(1)$(LUCI_TMPL_DIR)/dashboard.ut
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/usr/share/ucode/luci/template/dashboard/vnstat_backup.ut \
	                $(1)$(LUCI_TMPL_DIR)/vnstat_backup.ut

	# Install compressed static assets (decompressed to RAM at boot by init.d)
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/www/luci-static/resources/view/dashboard/*.gz \
	                $(1)$(DASH_VIEW_RES)/
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/www/luci-static/resources/icons/*.gz \
	                $(1)$(DASH_ICONS_RES)/

	# Menu registration and ACL
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/usr/share/luci/menu.d/luci-app-dashboard.json \
	                $(1)$(LUCI_MENU_DIR)/luci-app-dashboard.json
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/usr/share/rpcd/acl.d/luci-app-dashboard.json \
	                $(1)$(RPCD_ACL_DIR)/luci-app-dashboard.json

	$(call Dashboard/InstallRuntime,$(1))

	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/etc/init.d/dashboard \
	               $(1)/etc/init.d/dashboard

	$(INSTALL_DIR)  $(1)/etc/config
	$(INSTALL_CONF) $(PKG_BUILD_DIR)/etc/config/dashboard \
	                $(1)/etc/config/dashboard

	$(INSTALL_DIR) $(1)/usr/sbin
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/usr/sbin/vnstat_backup \
	               $(1)/usr/sbin/vnstat_backup
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/usr/sbin/vnstat_restore \
	               $(1)/usr/sbin/vnstat_restore
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/usr/sbin/dashboard_monitor \
	               $(1)/usr/sbin/dashboard_monitor
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/usr/sbin/dashboard_collect \
	               $(1)/usr/sbin/dashboard_collect
endef

define Package/luci-app-dashboard/conffiles
/etc/config/dashboard
endef

# SDK maps preinst to APK pre-install/pre-upgrade and opkg preinst. Embed the
# stock-only owner because the installed r7 package has no native helper yet.
define Package/luci-app-dashboard/preinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0
[ "$${IPKG_NO_SCRIPT}" = "1" ] && exit 0
/usr/bin/ucode -S - pre "$$@" <<'DASHBOARD_MIGRATION_UCODE'
$(file <$(CURDIR)/src/usr/libexec/dashboard-migrate.uc)
DASHBOARD_MIGRATION_UCODE
endef

define Package/luci-app-dashboard/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0

rm -f /tmp/luci-indexcache /tmp/luci-modulecache /tmp/luci-*cache* 2>/dev/null || true

# a changed init script is only written as .apk-new by apk and as
# .opkg-new by opkg, both are the new file so we take it over
if [ -f /etc/init.d/dashboard.apk-new ]; then
	mv /etc/init.d/dashboard.apk-new /etc/init.d/dashboard
fi
if [ -f /etc/init.d/dashboard.opkg-new ]; then
	mv /etc/init.d/dashboard.opkg-new /etc/init.d/dashboard
fi

# VERSION is explicit: APK does not publish its installed DB until after hooks.
# Reconcile backup policy even for a disabled dashboard, without boot restore.
/usr/libexec/dashboard-migrate.uc activate '$(VERSION)' || exit 1

# default_postinst handles boot enablement. Do not restart a disabled service
# during an upgrade just to refresh assets; a later manual enable/start does it.
if /etc/init.d/dashboard enabled >/dev/null 2>&1; then
	/etc/init.d/dashboard restart 2>/dev/null || exit 1
fi

/etc/init.d/rpcd restart 2>/dev/null || exit 1

# Keep recovery snapshots until native monitor/RPC/collector readback passes.
/usr/libexec/dashboard-migrate.uc finish '$(VERSION)' || exit 1

exit 0
endef

define Package/luci-app-dashboard/prerm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0
[ "$${PKG_UPGRADE}" = "1" ] && exit 0

# Native file handling performs the enabled final backup before cron cleanup.
# default_prerm owns tracked dashboard service stop/disable.
/usr/libexec/dashboard-service.uc vnstat_backup_cleanup prerm >/dev/null || exit 1
exit 0
endef

define Package/luci-app-dashboard/postrm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0
[ "$${PKG_UPGRADE}" = "1" ] && exit 0
[ "$$1" = "upgrade" ] && exit 0

# Remove only package RAM symlinks that survived tracked file removal.
for asset in /www/luci-static/resources/view/dashboard/*; do
    [ -L "$$asset" ] || continue
    if [ "$$(readlink "$$asset")" = "/tmp/luci-static/resources/view/dashboard/$${asset##*/}" ]; then
        rm -f "$$asset"
    fi
done
asset=/www/luci-static/resources/icons/dashboard_icons.svg
if [ -L "$$asset" ] && [ "$$(readlink "$$asset")" = "/tmp/luci-static/resources/icons/dashboard_icons.svg" ]; then
    rm -f "$$asset"
fi

# opkg/apk has already removed tracked files; clean up now-empty dirs.
rmdir /usr/share/ucode/luci/template/dashboard 2>/dev/null || true
rmdir /usr/lib/lua/luci/dashboard_pkg 2>/dev/null || true
rmdir /usr/share/ucode/luci/dashboard 2>/dev/null || true
rmdir /www/luci-static/resources/view/dashboard 2>/dev/null || true
rmdir /www/luci-static/resources/icons 2>/dev/null || true

rm -f /tmp/luci-indexcache /tmp/luci-modulecache /tmp/luci-*cache* 2>/dev/null || true

/etc/init.d/rpcd restart 2>/dev/null || true

exit 0
endef

$(eval $(call BuildPackage,luci-app-dashboard))

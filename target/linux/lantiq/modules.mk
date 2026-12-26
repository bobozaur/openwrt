# SPDX-License-Identifier: GPL-2.0-only
#
# Copyright (C) 2010 OpenWrt.org

I2C_LANTIQ_MODULES:= \
  CONFIG_I2C_LANTIQ:drivers/i2c/busses/i2c-lantiq

define KernelPackage/i2c-lantiq
  TITLE:=Lantiq I2C controller
  $(call i2c_defaults,$(I2C_LANTIQ_MODULES),52)
  DEPENDS:=+kmod-i2c-core @TARGET_lantiq_falcon
endef

define KernelPackage/i2c-lantiq/description
  Kernel support for the Lantiq/Falcon I2C controller
endef

$(eval $(call KernelPackage,i2c-lantiq))

define KernelPackage/dsa-gswip
  SUBMENU:=$(NETWORK_DEVICES_MENU)
  TITLE:=Lantiq xRx200/xRx300/xRx330 switch support
  DEPENDS:=@TARGET_lantiq_xrx200||TARGET_lantiq_xrx200_legacy
  KCONFIG:= \
	CONFIG_NET_DSA_LANTIQ_GSWIP \
	CONFIG_NET_DSA_TAG_GSWIP
  FILES:= \
	$(LINUX_DIR)/drivers/net/dsa/lantiq/lantiq_gswip.ko \
	$(LINUX_DIR)/net/dsa/tag_gswip.ko
  AUTOLOAD:=$(call AutoLoad,41,tag_gswip lantiq_gswip,1)
endef

define KernelPackage/dsa-gswip/description
 Lantiq xRx200/xRx300/xRx330 switch support
endef

$(eval $(call KernelPackage,dsa-gswip))

define KernelPackage/crypto-hw-eip97-grx500
  TITLE:=GRX500 SafeXcel EIP97 AES-GCM (experimental)
  DEPENDS:=@TARGET_lantiq_grx500 @TARGET_ROOTFS_INITRAMFS @!TARGET_ROOTFS_SQUASHFS \
	+kmod-crypto-gcm +kmod-crypto-authenc +kmod-crypto-des \
	+kmod-crypto-md5 +kmod-crypto-hmac +kmod-crypto-sha1 \
	+kmod-crypto-sha256 +kmod-crypto-sha512
  KCONFIG:=CONFIG_CRYPTO_HW=y CONFIG_CRYPTO_DEV_SAFEXCEL \
	CONFIG_CRYPTO_SELFTESTS=y CONFIG_CRYPTO_SELFTESTS_FULL=y
  FILES:=$(LINUX_DIR)/drivers/crypto/inside-secure/crypto_safexcel.ko
  $(call AddDepends/crypto)
endef

define KernelPackage/crypto-hw-eip97-grx500/description
  RAM boot qualification of the GRX500 EIP97 Crypto API driver. Load
  crypto_safexcel manually from a serial console to run the self-tests.
endef

$(eval $(call KernelPackage,crypto-hw-eip97-grx500))

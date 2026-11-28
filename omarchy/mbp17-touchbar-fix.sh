#!/usr/bin/env bash
# ==============================================================================
# Apple T1 Touch Bar (iBridge) DKMS Fix for Linux 7.3+ on Omarchy
# Targets: MacBookPro14,3 (and 13,2/13,3/14,2) using appleibridge-0.1 DKMS
#
# Linux 7.3 removed `struct acpi_driver` and `module_acpi_driver`.
# This script patches /usr/src/appleibridge-0.1/apple-ibridge.c to use
# `struct platform_driver` + `module_platform_driver` with ACPI_COMPANION,
# rebuilds/installs the DKMS module, and restarts touchbar.service.
# ==============================================================================

set -euo pipefail

KVER="$(uname -r)"
DKMS_SRC="/usr/src/appleibridge-0.1"
TARGET_FILE="${DKMS_SRC}/apple-ibridge.c"

usage() {
  echo "Usage: sudo $0 [--kernel <kver>]"
  echo "  --kernel <kver>  Target kernel version for DKMS (default: $(uname -r))"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --kernel)
      [ $# -ge 2 ] || { echo "[-] --kernel requires an argument"; exit 1; }
      KVER="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "[-] Unknown option: $1"
      usage
      exit 1
      ;;
  esac
done

if [ "${EUID}" -ne 0 ]; then
  echo "[-] This script requires root privileges."
  echo "    Please run with sudo: sudo $0"
  exit 1
fi

if [ ! -f "$TARGET_FILE" ]; then
  echo "[-] Missing DKMS source file: $TARGET_FILE"
  exit 1
fi

if [ ! -d "/lib/modules/${KVER}/build" ]; then
  echo "[-] Kernel headers not found for ${KVER} (/lib/modules/${KVER}/build)."
  exit 1
fi

echo "========================================================"
echo " Apple T1 Touch Bar (appleibridge) Linux 7.3+ DKMS Fix"
echo " Kernel: ${KVER}"
echo " Source: ${TARGET_FILE}"
echo "========================================================"

# ------------------------------------------------------------------------------
# 1. Patch apple-ibridge.c (acpi_driver -> platform_driver) if needed
# ------------------------------------------------------------------------------
if grep -q 'module_platform_driver(appleib_driver)' "$TARGET_FILE"; then
  echo "[+] 1/3 ${TARGET_FILE} is already patched for platform_driver."
else
  echo "[+] 1/3 Patching ${TARGET_FILE} (acpi_driver -> platform_driver)..."
  PATCH_FILE="$(mktemp)"
  trap 'rm -f "$PATCH_FILE"' EXIT

  cat > "$PATCH_FILE" << 'EOF'
--- a/apple-ibridge.c
+++ b/apple-ibridge.c
@@ -49,6 +49,7 @@
 #include <linux/mfd/core.h>
 #include <linux/module.h>
 #include <linux/mutex.h>
+#include <linux/platform_device.h>
 #include <linux/rculist.h>
 #include <linux/slab.h>
 #include <linux/srcu.h>
@@ -73,7 +74,7 @@
 
 #define APPLETB_BASIC_CONFIG	1
 
-#define	LOG_DEV(ib_dev)		(&(ib_dev)->acpi_dev->dev)
+#define	LOG_DEV(ib_dev)		((ib_dev)->dev)
 
 static const struct mfd_cell appleib_subdevs[] = {
 	{ .name = PLAT_NAME_IB_TB },
@@ -86,7 +87,7 @@
 };
 
 struct appleib_device {
-	struct acpi_device		*acpi_dev;
+	struct device			*dev;
 	acpi_handle			asoc_socw;
 	struct list_head		hid_drivers;
 	struct list_head		hid_devices;
@@ -925,12 +926,18 @@
 #endif
 };
 
-static struct appleib_device *appleib_alloc_device(struct acpi_device *acpi_dev)
+static struct appleib_device *appleib_alloc_device(struct platform_device *pdev)
 {
+	struct acpi_device *acpi_dev = ACPI_COMPANION(&pdev->dev);
 	struct appleib_device *ib_dev;
 	acpi_status sts;
 
-	ib_dev = devm_kzalloc(&acpi_dev->dev, sizeof(*ib_dev), GFP_KERNEL);
+	if (!acpi_dev) {
+		dev_err(&pdev->dev, "No ACPI companion device\n");
+		return ERR_PTR(-ENODEV);
+	}
+
+	ib_dev = devm_kzalloc(&pdev->dev, sizeof(*ib_dev), GFP_KERNEL);
 	if (!ib_dev)
 		return ERR_PTR(-ENOMEM);
 
@@ -939,7 +946,7 @@
 	mutex_init(&ib_dev->update_lock);
 	init_srcu_struct(&ib_dev->lists_srcu);
 
-	ib_dev->acpi_dev = acpi_dev;
+	ib_dev->dev = &pdev->dev;
 
 	/* get iBridge acpi power control method for suspend/resume */
 	sts = acpi_get_handle(acpi_dev->handle, "SOCW", &ib_dev->asoc_socw);
@@ -959,7 +966,7 @@
 	return ib_dev;
 }
 
-static int appleib_probe(struct acpi_device *acpi)
+static int appleib_probe(struct platform_device *pdev)
 {
 	struct appleib_device *ib_dev;
 	int i;
@@ -968,10 +975,10 @@
         apple_tb_mode = appleib_parse_tb_mode_param();
         apple_ib_prefer_binding = prefer_apple_ib;
         #if LINUX_VERSION_CODE >= KERNEL_VERSION(6,15,0)
-               dev_info(&acpi->dev, "MBP14,3 TB coordinator: tb_mode=%s prefer_apple_ib=%d\n", tb_mode_param ? tb_mode_param : "auto", prefer_apple_ib);
+               dev_info(&pdev->dev, "MBP14,3 TB coordinator: tb_mode=%s prefer_apple_ib=%d\n", tb_mode_param ? tb_mode_param : "auto", prefer_apple_ib);
         #endif
 
-	ib_dev = appleib_alloc_device(acpi);
+	ib_dev = appleib_alloc_device(pdev);
 	if (IS_ERR_OR_NULL(ib_dev))
 		return PTR_ERR(ib_dev);
 
@@ -986,7 +993,7 @@
 		ib_dev->subdevs[i].pdata_size = sizeof(ib_dev->dev_data);
 	}
 
-	ret = devm_mfd_add_devices(&acpi->dev, PLATFORM_DEVID_NONE,
+	ret = devm_mfd_add_devices(&pdev->dev, PLATFORM_DEVID_NONE,
 				   ib_dev->subdevs, ARRAY_SIZE(ib_dev->subdevs),
 				   NULL, 0, NULL);
 	if (ret) {
@@ -1011,14 +1018,14 @@
 		return ret;
 	}
 
-	acpi->driver_data = ib_dev;
+	platform_set_drvdata(pdev, ib_dev);
 
 	return 0;
 }
 
-static void appleib_remove(struct acpi_device *acpi)
+static void appleib_remove(struct platform_device *pdev)
 {
-	struct appleib_device *ib_dev = acpi_driver_data(acpi);
+	struct appleib_device *ib_dev = platform_get_drvdata(pdev);
 
 	hid_unregister_driver(&ib_dev->ib_driver);
 
@@ -1030,7 +1037,7 @@
 	struct appleib_device *ib_dev;
 	int rc;
 
-	ib_dev = acpi_driver_data(to_acpi_device(dev));
+	ib_dev = dev_get_drvdata(dev);
 
 	rc = acpi_execute_simple_method(ib_dev->asoc_socw, NULL, 0);
 	if (ACPI_FAILURE(rc))
@@ -1045,7 +1052,7 @@
 	struct appleib_device *ib_dev;
 	int rc;
 
-	ib_dev = acpi_driver_data(to_acpi_device(dev));
+	ib_dev = dev_get_drvdata(dev);
 
 	rc = acpi_execute_simple_method(ib_dev->asoc_socw, NULL, 1);
 	if (ACPI_FAILURE(rc))
@@ -1068,20 +1075,17 @@
 
 MODULE_DEVICE_TABLE(acpi, appleib_acpi_match);
 
-static struct acpi_driver appleib_driver = {
-	.name		= "apple-ibridge",
-	.class		= "topcase", /* ? */
-	.ids		= appleib_acpi_match,
-	.ops		= {
-		.add		= appleib_probe,
-		.remove		= appleib_remove,
-	},
-	.drv		= {
+static struct platform_driver appleib_driver = {
+	.probe		= appleib_probe,
+	.remove		= appleib_remove,
+	.driver		= {
+		.name		= "apple-ibridge",
+		.acpi_match_table = ACPI_PTR(appleib_acpi_match),
 		.pm		= &appleib_pm,
 	},
 };
 
-module_acpi_driver(appleib_driver)
+module_platform_driver(appleib_driver);
 
 MODULE_AUTHOR("Ronald Tschalär");
 MODULE_DESCRIPTION("Apple iBridge driver");
EOF

  if [ ! -f "${TARGET_FILE}.bak" ]; then
    cp -a "$TARGET_FILE" "${TARGET_FILE}.bak"
  fi
  patch --dry-run -d "$DKMS_SRC" -p1 < "$PATCH_FILE"
  patch -d "$DKMS_SRC" -p1 < "$PATCH_FILE"
fi

# ------------------------------------------------------------------------------
# 2. Build & install DKMS module for target kernel
# ------------------------------------------------------------------------------
echo "[+] 2/3 Building and installing appleibridge/0.1 for ${KVER}..."
dkms install -m appleibridge -v 0.1 -k "$KVER"

# ------------------------------------------------------------------------------
# 3. Restart touchbar.service
# ------------------------------------------------------------------------------
echo "[+] 3/3 Restarting touchbar.service..."
systemctl restart touchbar.service
systemctl status touchbar.service --no-pager

echo "[+] Done."

#!/usr/bin/env bash
# Argus — Debian/Ubuntu .deb builder (ADR-0006).
# Usage: ./build-deb.sh [output-dir]   (from linux/packaging/debian/)
#
# Stages the Python package + desktop/systemd files into a temp tree and
# builds argus_<version>_all.deb with dpkg-deb. No debhelper toolchain needed.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LINUX_DIR="$(cd "${HERE}/../.." && pwd)"
VERSION="$(sed -n 's/^Version: //p' "${HERE}/control" | head -n1)"
OUT_DIR="${1:-${HERE}}"

STAGE="$(mktemp -d)"
trap 'rm -rf "${STAGE}"' EXIT

# -- Python package (pure, zero deps) ---------------------------------------
mkdir -p "${STAGE}/usr/lib/python3/dist-packages"
python3 -m pip install \
    --no-deps \
    --target "${STAGE}/usr/lib/python3/dist-packages" \
    "${LINUX_DIR}"

# -- Launchers ---------------------------------------------------------------
mkdir -p "${STAGE}/usr/bin"
cat > "${STAGE}/usr/bin/argus" <<'EOF'
#!/bin/sh
exec /usr/bin/python3 -m argus_linux.ui "$@"
EOF
cat > "${STAGE}/usr/bin/argus-probe" <<'EOF'
#!/bin/sh
exec /usr/bin/python3 -m argus_linux.cli "$@"
EOF
chmod 755 "${STAGE}/usr/bin/argus" "${STAGE}/usr/bin/argus-probe"

# -- Desktop + service -------------------------------------------------------
install -Dm644 "${HERE}/argus.desktop" \
    "${STAGE}/usr/share/applications/argus.desktop"
install -Dm644 "${HERE}/argus.service" \
    "${STAGE}/usr/lib/systemd/user/argus.service"

# -- Control metadata ---------------------------------------------------------
mkdir -p "${STAGE}/DEBIAN"
install -m644 "${HERE}/control" "${STAGE}/DEBIAN/control"
# Installed-Size keeps dpkg quiet.
SIZE="$(du -sk "${STAGE}/usr" | cut -f1)"
sed -i "/^Architecture:/a Installed-Size: ${SIZE}" "${STAGE}/DEBIAN/control"

mkdir -p "${OUT_DIR}"
dpkg-deb --build --root-owner-group "${STAGE}" \
    "${OUT_DIR}/argus_${VERSION}_all.deb"

echo "Built ${OUT_DIR}/argus_${VERSION}_all.deb"
echo "Install with: sudo apt install ./argus_${VERSION}_all.deb"

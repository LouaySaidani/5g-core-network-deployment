#!/usr/bin/env bash
# =============================================================================
#  00-install-gtp5g.sh
#  Compile ET charge le module noyau gtp5g (requis par l'UPF de free5GC)
#  depuis un conteneur Docker privilegie.
#
#  Pourquoi ? Les conteneurs partagent le noyau de l'hote. Sous Docker Desktop
#  (Windows/macOS), cet hote est une VM Linux (WSL2) dont on ne controle pas le
#  noyau : on recupere ses sources exactes, on prepare l'arbre de compilation
#  (make modules_prepare, ~1 min, sans recompiler tout le noyau), on compile
#  gtp5g et on le charge avec insmod.
#
#  Version : l'UPF free5GC v4.3.0 exige 0.9.3 <= gtp5g < 0.10.3  ->  v0.10.2.
#  La v0.10.2 ne compile pas sur Linux >= 6.18 : on lui applique le correctif
#  amont a2a19e2 de la v0.10.3 (scripts/gtp5g-v0.10.2-linux-6.18.patch).
#
#  Teste avec : Docker Desktop 28.5 / WSL2, noyau 6.18.58.1-microsoft-standard-WSL2
#  Sous Ubuntu natif : sudo apt install linux-headers-$(uname -r) && make && sudo make install
#
#  Usage : bash scripts/00-install-gtp5g.sh
#  A relancer apres chaque redemarrage de Docker Desktop (le module n'est pas
#  persistant ; le .ko reste en cache dans le volume "gtp5g-build").
#  Espace disque necessaire pendant la compilation : ~2 Go.
# =============================================================================
set -euo pipefail
export MSYS_NO_PATHCONV=1
GTP5G_VERSION="${GTP5G_VERSION:-v0.10.2}"
HERE="$(cd "$(dirname "$0")" && (pwd -W 2>/dev/null || pwd))"

docker volume create gtp5g-build >/dev/null
docker run --rm --privileged --name gtp5g-builder \
  -e GTP5G_VERSION="$GTP5G_VERSION" \
  -v "$HERE/gtp5g-v0.10.2-linux-6.18.patch:/patch/linux-6.18.patch:ro" \
  -v gtp5g-build:/build gcc:13 bash -c '
set -euo pipefail
KREL=$(uname -r); KVER=${KREL%%-*}
# Check-Date=false : tolere une horloge de VM decalee apres un redemarrage de WSL
APT="-o Acquire::Check-Valid-Until=false -o Acquire::Check-Date=false"
echo "==> Noyau de la VM Docker : $KREL"
command -v rmmod >/dev/null || { apt-get update -qq $APT; apt-get install -y -qq kmod >/dev/null; }

if grep -q "^gtp5g " /proc/modules; then
  if [[ "v$(cat /sys/module/gtp5g/version)" == "$GTP5G_VERSION" ]]; then
    echo "[OK] gtp5g $GTP5G_VERSION est deja charge"; exit 0
  fi
  echo "==> Dechargement de gtp5g v$(cat /sys/module/gtp5g/version) (version attendue : $GTP5G_VERSION)"
  rmmod gtp5g
fi

KO=/build/gtp5g-$KREL-$GTP5G_VERSION.ko
KSRC=/build/linux-$KVER
if [[ ! -f $KO ]]; then
  echo "==> 1/4 Outils de compilation (gcc 13, pahole...)"
  apt-get update -qq $APT
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
     flex bison libssl-dev libelf-dev bc curl git kmod dwarves >/dev/null

  if [[ ! -f $KSRC/.complete ]]; then
    echo "==> 2/4 Sources du noyau WSL2 $KVER"
    rm -rf $KSRC && mkdir -p $KSRC
    curl -fsSL --retry 5 --retry-all-errors -o /build/kernel.tar.gz \
      "https://github.com/microsoft/WSL2-Linux-Kernel/archive/refs/tags/linux-msft-wsl-$KVER.tar.gz"
    tar xzf /build/kernel.tar.gz -C $KSRC --strip-components=1
    rm -f /build/kernel.tar.gz && touch $KSRC/.complete
  fi

  echo "==> 3/4 Preparation de l arbre (configuration du noyau en cours + modules_prepare)"
  cd $KSRC
  zcat /proc/config.gz > .config
  make olddefconfig >/dev/null
  # La configuration doit etre identique a celle du noyau en cours, sinon struct module differe
  # ("section size must match the kernel s built struct module size"). pahole (paquet dwarves)
  # est indispensable pour conserver CONFIG_DEBUG_INFO_BTF_MODULES.
  echo "    differences de configuration avec le noyau en cours (hors versions des outils) :"
  F="CC_VERSION_TEXT|GCC_VERSION|PAHOLE_VERSION|AS_VERSION|LD_VERSION"
  diff <(zcat /proc/config.gz | grep -vE "$F") <(grep -vE "$F" .config) | sed "s/^/      /" || true
  make -j"$(nproc)" modules_prepare LOCALVERSION= >/dev/null
  echo "    kernelrelease = $(make -s kernelrelease LOCALVERSION=)"

  echo "==> 4/4 Compilation de gtp5g $GTP5G_VERSION"
  rm -rf /build/gtp5g && git -c advice.detachedHead=false clone -q -b $GTP5G_VERSION https://github.com/free5gc/gtp5g.git /build/gtp5g
  cd /build/gtp5g
  if [[ "$GTP5G_VERSION" == "v0.10.2" ]]; then
    git -c user.name=tp -c user.email=tp@local am -q /patch/linux-6.18.patch
    echo "    correctif noyau 6.18 applique (backport du commit amont a2a19e2)"
  fi
  # Pas de Module.symvers (noyau non recompile) : modpost signale les symboles en avertissement
  make KDIR=$KSRC KBUILD_MODPOST_WARN=1 -j"$(nproc)" 2>&1 | grep -E "error|LD \[M\]" || true
  cp gtp5g.ko $KO
fi

modinfo $KO | grep -E "^(version|vermagic)"
modprobe udp_tunnel 2>/dev/null || true
# CONFIG_MODULE_FORCE_LOAD=y : le noyau accepte un module sans CRC de symboles
insmod $KO 2>/dev/null || insmod -f $KO
grep "^gtp5g " /proc/modules && echo "[OK] gtp5g $(cat /sys/module/gtp5g/version) charge dans le noyau $KREL"
# economie d espace disque : on ne garde que le module compile (.ko)
rm -rf /build/linux-* /build/gtp5g
'

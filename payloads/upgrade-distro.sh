if command -v apt-get >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update && apt-get -y full-upgrade && apt-get -y autoremove
elif command -v pacman >/dev/null 2>&1; then
  pacman -Sy --noconfirm --needed archlinux-keyring && pacman -Su --noconfirm
elif command -v dnf >/dev/null 2>&1; then
  dnf -y upgrade
elif command -v zypper >/dev/null 2>&1; then
  zypper -n refresh && zypper -n update
elif command -v apk >/dev/null 2>&1; then
  apk update && apk upgrade
else
  echo "no known package manager"
fi

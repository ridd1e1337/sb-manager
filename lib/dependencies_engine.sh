#!/usr/bin/env bash
# shellcheck shell=bash
# Core-specific part of dependencies.sh (which loads this file); what is shared with
# xray-manager is in dependencies.sh.

dependency_package_hint() {
  local feature=${1:-base} distro packages
  distro=$(dependency_distro)
  case "$feature:$distro" in
    base:alpine) printf 'apk add --no-cache bash curl ca-certificates jq openssl coreutils findutils flock gcompat libcap-utils\n' ;;
    base:debian) printf 'apt-get install --no-install-recommends bash curl ca-certificates jq openssl coreutils findutils util-linux\n' ;;
    benchmark:alpine) printf 'apk add --no-cache iperf3\n' ;;
    benchmark:debian) printf 'apt-get install --no-install-recommends iperf3\n' ;;
    shaping:alpine) printf 'apk add --no-cache iproute2-tc\n' ;;
    shaping:debian) printf 'apt-get install --no-install-recommends iproute2\n' ;;
    substore:alpine) printf 'apk add --no-cache nodejs python3\n' ;;
    substore:debian) printf 'apt-get install --no-install-recommends nodejs python3\n' ;;
    low-port:alpine) printf 'apk add --no-cache libcap-utils\n' ;;
    low-port:debian) printf 'apt-get install --no-install-recommends libcap2-bin\n' ;;
    traffic:alpine) printf 'apk add --no-cache nftables\n' ;;
    traffic:debian) printf 'apt-get install --no-install-recommends nftables\n' ;;
    subscription:alpine) printf 'apk add --no-cache python3\n' ;;
    subscription:debian) printf 'apt-get install --no-install-recommends python3\n' ;;
    bbr:alpine) printf 'apk add --no-cache kmod\n' ;;
    bbr:debian) printf 'apt-get install --no-install-recommends kmod\n' ;;
    probe:alpine) printf 'apk add --no-cache iproute2-ss\n' ;;
    probe:debian) printf 'apt-get install --no-install-recommends iproute2\n' ;;
    scheduler:alpine) printf 'apk add --no-cache dcron\n' ;;
    logrotate:alpine) printf 'apk add --no-cache logrotate\n' ;;
    logrotate:debian) printf 'apt-get install --no-install-recommends logrotate\n' ;;
    *)
      packages=$(dependency_feature_packages "$feature" | paste -sd ' ' -) || packages=''
      if [[ -z "$packages" ]]; then
        printf '%s\n' '请使用当前发行版的包管理器安装缺少的依赖。'
        return $?
      fi
      case "$distro" in
        dnf|yum) printf '%s install %s\n' "$distro" "$packages";;
        pacman) printf 'pacman -S --needed %s\n' "$packages";;
        zypper) printf 'zypper install %s\n' "$packages";;
        *) printf '请使用当前发行版的包管理器安装：%s\n' "$packages";;
      esac
      ;;
  esac
}

dependency_install_base() {
  local profile=${1:-minimal} distro
  local -a packages=()
  distro=$(dependency_distro)
  case "$distro" in
    alpine)
      # Keep gcompat because official sing-box Linux archives use the glibc
      # ABI.  libcap-utils is small but required for OpenRC low-port binding.
      packages=(bash curl ca-certificates jq openssl coreutils findutils flock gcompat libcap-utils)
      [[ "$profile" == full ]] && packages+=(iproute2 nftables python3 kmod logrotate dcron)
      if ! command_exists tar; then packages+=(tar); fi
      if ! command_exists gzip; then packages+=(gzip); fi
      if ! command_exists rc-service || ! command_exists rc-update || ! command_exists openrc-run; then packages+=(openrc); fi
      if { ! command_exists adduser && ! command_exists useradd; } || { ! command_exists addgroup && ! command_exists groupadd; }; then packages+=(shadow); fi
      ;;
    debian)
      packages=(bash curl ca-certificates jq openssl coreutils findutils)
      command_exists flock || packages+=(util-linux)
      command_exists tar || packages+=(tar)
      command_exists gzip || packages+=(gzip)
      if { ! command_exists useradd && ! command_exists adduser; } || { ! command_exists groupadd && ! command_exists addgroup; }; then packages+=(passwd); fi
      if [[ ${SBM_INIT_SYSTEM:-auto} == openrc ]] || { command_exists rc-service && command_exists rc-update; }; then packages+=(libcap2-bin); fi
      [[ "$profile" == full ]] && packages+=(iproute2 nftables python3 kmod logrotate)
      ;;
    dnf|yum)
      packages=(bash curl ca-certificates jq openssl coreutils findutils util-linux)
      if [[ ${SBM_INIT_SYSTEM:-auto} == openrc ]] || { command_exists rc-service && command_exists rc-update; }; then packages+=(libcap); fi
      [[ "$profile" == full ]] && packages+=(iproute nftables python3 kmod logrotate)
      ;;
    pacman)
      packages=(bash curl ca-certificates jq openssl coreutils findutils util-linux)
      if [[ ${SBM_INIT_SYSTEM:-auto} == openrc ]] || { command_exists rc-service && command_exists rc-update; }; then packages+=(libcap); fi
      [[ "$profile" == full ]] && packages+=(iproute2 nftables python kmod logrotate)
      ;;
    zypper)
      packages=(bash curl ca-certificates jq openssl coreutils findutils util-linux)
      if [[ ${SBM_INIT_SYSTEM:-auto} == openrc ]] || { command_exists rc-service && command_exists rc-update; }; then packages+=(libcap-progs); fi
      [[ "$profile" == full ]] && packages+=(iproute2 nftables python3 kmod logrotate)
      ;;
    *)
      log_error '不支持的包管理器。当前支持 apk、apt、dnf、yum、pacman、zypper。'
      return 1
      ;;
  esac
  dependency_install_packages "${packages[@]}"
}

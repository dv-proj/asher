#!/usr/bin/env bash
#
# deploy-doubleawg.sh — развертывание DoubleAWG (каскад из двух VPS) на AmneziaWG, kernel-mode.
#
#   Клиенты ──IPv4──▶ [VPS1: gate1..gateN │ inway] ══IPv6══▶ [VPS2: outway] ──IPv4/NAT──▶ Интернет
#
#   * Канал: inway (VPS1) <-> outway (VPS2). Адреса внутри Канала — IPv6 ULA, транспорт между VPS —
#     IPv6 (скрипт показывает, что доступно, и спрашивает). Выход в интернет с VPS2 — IPv4 через NAT.
#   * Входные интерфейсы клиентов на VPS1: <префикс>1, <префикс>2, ... Каждый со своей версией AWG,
#     портом, подсетью (любой, /8../30, подсети не обязаны быть смежными) и режимом: listen — клиенты
#     подключаются к серверу, connect — сервер сам подключается к клиенту (у клиента ListenPort).
#   * VPS2 подсети клиентов не знает: соединения из Канала помечаются, NAT и возврат ответов — по метке,
#     поэтому новые входные интерфейсы на VPS1 добавляются без изменений на VPS2.
#   * Один выходной VPS2 может обслуживать несколько входных VPS1: у каждого свой outway-интерфейс
#     (outway, outway2, ...) со своим номером, портом и ULA-подсетью Канала. Если на VPS2 уже есть
#     outway, скрипт спросит: заменить его или добавить новый (EXIT_ACTION=replace|add, EXIT_OUTWAY=имя).
#   * Версии AmneziaWG: 1 (1.0), 1.5, 2 (2.0), 3 (3.0), 3.1 — отдельно для Канала и каждого входа.
#   * Kill-switch: трафик клиентов уходит только в Канал; если Канал лежит — блокируется.
#   * Split (по желанию, отдельно для каждого входного интерфейса, переключается строками в его .conf):
#     трафик к российским IPv4 напрямую с VPS1, остальное в Канал. Список RU обновляется таймером.
#   * Если для загрузки модуля нужна перезагрузка VPS, скрипт перезагрузит узел (с подтверждением).
#
# На серверах рядом с конфигами (/etc/amnezia/amneziawg) остаются скрипты управления:
#   VPS1: dawg-gate-add.sh, dawg-gate-del.sh, dawg-obf-regen.sh, dawg-client-add.sh, dawg-client-del.sh, dawg-client-qr.sh, dawg-channel-del.sh
#   VPS2: dawg-exit.sh, dawg-channel-del.sh [<outway>]; состояние интерфейсов — outway.d/<имя>.env
#
# Машина запуска: Linux/WSL, bash 4.4+, ssh (доступ к VPS по ключу), wireguard-tools (wg), tar.
#   Скрипт можно запустить и на одном из двух VPS: вместо user@host укажите local (команды выполняются на этой машине).
# VPS: Ubuntu 24.04, KVM/выделенный сервер (не OpenVZ/LXC), root или sudo.
# Необязательные переменные окружения: ENTRY_SSH, EXIT_SSH (user@host или local), ENTRY_SSH_PORT, EXIT_SSH_PORT, OUT_DIR,
#   EXIT_ACTION (replace|add — действие, если на VPS2 уже есть outway), EXIT_OUTWAY (имя заменяемого/нового outway)
#   CHANNEL_TRANSPORT (4|6|auto — протокол транспорта между VPS; auto — IPv6, если доступен)
#   CHANNEL_PMTU (число — MTU пути VPS1→VPS2 вручную; no — не измерять)
#
set -Eeuo pipefail

# Версия = номер тега double-awg-v<N> (ставится автоматически при слиянии в main). Определяется по git, если скрипт
# запущен из клона репозитория: на теге — "N", после тега — "N-<коммитов>-g<хэш>"; вне git — "dev".
SCRIPT_VERSION=$(git -C "$(dirname "${BASH_SOURCE[0]}")" describe --tags --match 'double-awg-v*' 2>/dev/null || true)
SCRIPT_VERSION=${SCRIPT_VERSION#double-awg-v}; SCRIPT_VERSION=${SCRIPT_VERSION:-dev}
AWG_DIR=/etc/amnezia/amneziawg      # каталог конфигов awg-quick на серверах
RT_BASE=7100                        # таблица маршрутизации входного интерфейса N = RT_BASE + N

# ─────────────────────────────── оформление ───────────────────────────────
if [[ -t 2 ]]; then
  C_R=$'\e[1;31m'; C_G=$'\e[1;32m'; C_Y=$'\e[1;33m'; C_C=$'\e[1;36m'; C_B=$'\e[1m'; C_0=$'\e[0m'
else
  C_R=; C_G=; C_Y=; C_C=; C_B=; C_0=
fi
info() { printf '%s==>%s %s\n' "$C_C" "$C_0" "$*" >&2; }
ok()   { printf '%s[ok]%s %s\n' "$C_G" "$C_0" "$*" >&2; }
warn() { printf '%s[!]%s %s\n'  "$C_Y" "$C_0" "$*" >&2; }
die()  { printf '%s[x]%s %s\n'  "$C_R" "$C_0" "$*" >&2; exit 1; }

ask() {  # ask VAR "вопрос" ["по умолчанию"]
  local __var=$1 __prompt=$2 __def=${3-} __ans=""
  if [[ -n $__def ]]; then
    read -r -p "$__prompt [$__def]: " __ans </dev/tty || true
  else
    read -r -p "$__prompt: " __ans </dev/tty || true
  fi
  [[ -z $__ans ]] && __ans=$__def
  printf -v "$__var" '%s' "$__ans"
}
confirm() {  # confirm "вопрос" [Y|N]
  local def=${2:-Y} a hint="[Y/n]"
  [[ $def == N ]] && hint="[y/N]"
  while :; do
    read -r -p "$1 $hint: " a </dev/tty || true
    a=${a:-$def}
    case ${a,,} in
      y|yes|д|да) return 0 ;;
      n|no|н|нет) return 1 ;;
    esac
  done
}

# ═══════════ общие функции: используются здесь и на серверах (копируются в dawg-lib.sh) ═══════════
rnd() {  # rnd MIN MAX — криптостойкое случайное целое
  local min=$1 max=$2 r
  r=$(od -An -N4 -tu4 /dev/urandom | tr -d ' \n')
  echo $(( min + r % (max - min + 1) ))
}
hexbytes() { od -An -N"$1" -tx1 /dev/urandom | tr -d ' \n'; }
awg_ver_ok() { case ${1-} in 1|1.5|2|3|3.1) return 0 ;; esac; return 1; }

# gen_obf ВЕРСИЯ [yes|no для I-пакетов] [eco|balanced|strong] [yes|no шифрование заголовков]
#   Параметры обфускации — в переменные O_*; ключ HP берется из $KEYGEN.
#   Уровень: eco — минимум служебного трафика (1 I-пакет, малый джанк), balanced — по умолчанию (I1-I3),
#            strong — максимум маскировки (I1-I5, большой джанк и padding).
#   Шифрование заголовков (HeaderProtectionKey, H1-H4 = 1..4) — только для 3 и 3.1; для остальных игнорируется.
#   1   : Jc Jmin Jmax S1 S2 H1-H4 (одиночные значения)
#   1.5 : 1 + I1..In
#   2   : + S3 S4, H1-H4 диапазонами
#   3   : 2 + ContentPaddingAddition (S4 >= 12); с шифрованием заголовков: HeaderProtectionKey, H1-H4 = 1..4
#   3.1 : 3 + RandomTrailers, DisableCookies, таймеры (Rekey*, RejectAfterTime, KeepaliveTimeout, MaxHandshakeAttempts)
gen_obf() {
  local ver=$1 use_i1=${2:-yes} lvl=${3:-balanced} enc=${4:-no} lo=5 hi=2147483647 band i j tmp blo w s fb a b
  local jc0 jc1 jn0 jn1 jx0 jx1 sm s4a s4b ni c0 c1 c2 c3
  local -a order=(0 1 2 3) hh=()
  case $lvl in
    eco)      jc0=2; jc1=3;  jn0=40;  jn1=70;  jx0=80;  jx1=250; sm=50;  s4a=4;  s4b=8;  ni=1; c0=0;  c1=8;  c2=16; c3=24 ;;
    strong)   jc0=8; jc1=10; jn0=200; jn1=300; jx0=850; jx1=950; sm=150; s4a=12; s4b=16; ni=5; c0=15; c1=22; c2=80; c3=100 ;;
    *)        jc0=4; jc1=6;  jn0=100; jn1=150; jx0=600; jx1=800; sm=100; s4a=8;  s4b=12; ni=3; c0=8;  c1=16; c2=40; c3=56 ;;
  esac
  case $ver in 3|3.1) ;; *) enc=no ;; esac
  O_JC=$(rnd "$jc0" "$jc1"); O_JMIN=$(rnd "$jn0" "$jn1"); O_JMAX=$(( O_JMIN + $(rnd "$jx0" "$jx1") ))
  O_S1=$(rnd 15 "$sm")
  while :; do O_S2=$(rnd 15 "$sm"); [ $(( O_S1 + 148 )) -ne $(( O_S2 + 92 )) ] && break; done
  O_S3=""; O_S4=""; O_I=""; O_HPK=""; O_CPA=""; O_RT=""; O_DC=""; O_TIMERS=""
  case $ver in
    2|3|3.1)
      while :; do
        O_S3=$(rnd 15 "$sm")
        [ $(( O_S3 + 64 )) -ne $(( O_S1 + 148 )) ] && [ $(( O_S3 + 64 )) -ne $(( O_S2 + 92 )) ] && break
      done
      if [ "$ver" = 2 ]; then O_S4=$(rnd "$s4a" "$s4b")
      else
        case $lvl in eco) O_S4=$(rnd 12 14) ;; strong) O_S4=$(rnd 22 32) ;; *) O_S4=$(rnd 15 20) ;; esac
      fi
      ;;
  esac
  if [ "$enc" = yes ]; then
    hh=(1 2 3 4)   # при Header Protection тип сообщения скрыт шифрованием заголовка
  else
    band=$(( (hi - lo + 1) / 4 ))
    for (( i = 3; i > 0; i-- )); do j=$(rnd 0 "$i"); tmp=${order[i]}; order[i]=${order[j]}; order[j]=$tmp; done
    for i in 0 1 2 3; do
      blo=$(( lo + order[i] * band ))
      if [ "$ver" != 1 ] && [ "$ver" != 1.5 ]; then
        w=$(rnd 1000000 50000000); s=$(rnd "$blo" $(( blo + band - w - 1 ))); hh[i]="$s-$(( s + w ))"
      else
        hh[i]=$(rnd "$blo" $(( blo + band - 1 )))
      fi
    done
  fi
  O_H1=${hh[0]}; O_H2=${hh[1]}; O_H3=${hh[2]}; O_H4=${hh[3]}
  if [ "$use_i1" = yes ] && [ "$ver" != 1 ]; then
    # I1 — имитация QUIC Initial (long header, v1, DCID 8 байт, 1200 байт); I2..In — короткие CPS-пакеты
    fb=$(printf '%02x' "$(rnd 192 207)")
    O_I="I1 = <b 0x${fb}0000000108><r 8><b 0x0000449e><r 1000><r 182>"
    for (( i = 2; i <= ni; i++ )); do
      O_I+=$'\n'"I$i = <r $(rnd 40 100)><t><rc $(rnd 4 16)><r $(rnd 9 45)>"
    done
  fi
  case $ver in 3|3.1)
    [ "$enc" = yes ] && O_HPK=$($KEYGEN)
    O_CPA="$(rnd "$c0" "$c1")-$(rnd "$c2" "$c3")"
  ;; esac
  if [ "$ver" = 3.1 ]; then
    O_RT=on; O_DC=on
    a=$(rnd 98 112);  b=$(( a + $(rnd 18 24) ));  O_TIMERS="RekeyAfterTime = $a-$b"
    a=$(rnd 2 5);     b=$(( a + $(rnd 1 2) ));    O_TIMERS+=$'\n'"RekeyTimeout = $a-$b"
    a=$(rnd 150 156); b=$(( a + $(rnd 10 16) ));  O_TIMERS+=$'\n'"RejectAfterTime = $a-$b"
    a=$(rnd 6 8);     b=$(rnd 14 16);             O_TIMERS+=$'\n'"KeepaliveTimeout = $a-$b"
    a=$(rnd 15 17);   b=$(( a + $(rnd 3 5) ));    O_TIMERS+=$'\n'"MaxHandshakeAttempts = $a-$b"
  fi
  return 0
}
obf_lines() {
  printf 'Jc = %s\nJmin = %s\nJmax = %s\n' "$O_JC" "$O_JMIN" "$O_JMAX"
  printf 'S1 = %s\nS2 = %s\n' "$O_S1" "$O_S2"
  if [ -n "$O_S3" ]; then printf 'S3 = %s\nS4 = %s\n' "$O_S3" "$O_S4"; fi
  printf 'H1 = %s\nH2 = %s\nH3 = %s\nH4 = %s\n' "$O_H1" "$O_H2" "$O_H3" "$O_H4"
  if [ -n "$O_I" ]; then printf '%s\n' "$O_I"; fi
  if [ -n "$O_CPA" ]; then printf 'ContentPaddingAddition = %s\n' "$O_CPA"; fi
  if [ -n "$O_HPK" ]; then printf 'HeaderProtectionKey = %s\n' "$O_HPK"; fi
  if [ -n "$O_TIMERS" ]; then printf '%s\n' "$O_TIMERS"; fi
  if [ -n "$O_RT" ]; then printf 'RandomTrailers = %s\nDisableCookies = %s\n' "$O_RT" "$O_DC"; fi
  return 0
}
obf_s4() { echo "${O_S4:-0}"; }
obf_level_norm() {  # 1|eco → eco, 2|balanced → balanced, 3|strong → strong; иначе код 1
  case ${1,,} in 1|eco) echo eco ;; 2|balanced) echo balanced ;; 3|strong) echo strong ;; *) return 1 ;; esac
}
obf_yn() {  # yes|y|д|да → yes, иначе no
  case ${1,,} in yes|y|д|да) echo yes ;; *) echo no ;; esac
}

# ── IPv4-подсети ──
ip2int() { local a b c d; IFS=. read -r a b c d <<< "$1"; echo $(( (10#$a << 24) + (10#$b << 16) + (10#$c << 8) + 10#$d )); }
int2ip() { local n=$1; echo "$(( (n >> 24) & 255 )).$(( (n >> 16) & 255 )).$(( (n >> 8) & 255 )).$(( n & 255 ))"; }
cidr_parse() {  # cidr_parse CIDR [MINLEN MAXLEN] -> C_NET C_LAST (целые), C_LEN, C_STR (нормализованная запись)
  local o1 o2 o3 o4 len mask min=${2:-0} max=${3:-32}
  [[ ${1-} =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})/([0-9]{1,2})$ ]] || return 1
  o1=${BASH_REMATCH[1]}; o2=${BASH_REMATCH[2]}; o3=${BASH_REMATCH[3]}; o4=${BASH_REMATCH[4]}; len=$(( 10#${BASH_REMATCH[5]} ))
  [ $(( 10#$o1 )) -le 255 ] && [ $(( 10#$o2 )) -le 255 ] && [ $(( 10#$o3 )) -le 255 ] && [ $(( 10#$o4 )) -le 255 ] || return 1
  [ "$len" -ge "$min" ] && [ "$len" -le "$max" ] || return 1
  mask=$(( (0xffffffff << (32 - len)) & 0xffffffff ))
  C_NET=$(( $(ip2int "$o1.$o2.$o3.$o4") & mask )); C_LEN=$len
  C_LAST=$(( C_NET | (~mask & 0xffffffff) ))
  C_STR="$(int2ip "$C_NET")/$len"
}
cidr_overlap() {  # cidr_overlap A B — 0, если подсети пересекаются
  local n1 l1 n2 l2 l m
  cidr_parse "$1" || return 1; n1=$C_NET; l1=$C_LEN
  cidr_parse "$2" || return 1; n2=$C_NET; l2=$C_LEN
  l=$(( l1 < l2 ? l1 : l2 )); m=$(( (0xffffffff << (32 - l)) & 0xffffffff ))
  [ $(( n1 & m )) -eq $(( n2 & m )) ]
}
net_conflict() {  # net_conflict CIDR "список подсетей" — вывести первую пересекающуюся
  local a
  for a in $2; do
    if cidr_overlap "$1" "$a"; then echo "$a"; return 0; fi
  done
  return 1
}
SHARED_FUNCS="rnd hexbytes awg_ver_ok gen_obf obf_lines obf_s4 obf_level_norm obf_yn ip2int int2ip cidr_parse cidr_overlap net_conflict"

# ─────────────────────────────── локальные утилиты ───────────────────────────────
KEYGEN="wg genkey"
is_ipv4() { [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }
is_ipv6() { [[ $1 == *:* && $1 =~ ^[0-9A-Fa-f:]+$ ]]; }
is_port() { [[ $1 =~ ^[0-9]+$ ]] && (( $1 >= 1 && $1 <= 65535 )); }
valid_ifname() { [[ ${1-} =~ ^[A-Za-z0-9_=+.-]{1,15}$ ]]; }
is_key() { [[ ${1-} =~ ^[A-Za-z0-9+/]{43}=$ ]]; }
pubkey() { printf '%s' "$1" | wg pubkey; }

WORK=""
declare -A TARGET=() PORT=() INFO=() SUDO_MODE=()
is_local() { [[ ${TARGET[$1]-} == local ]]; }  # узел это машина, на которой запущен скрипт (без ssh)
node_desc() { if is_local "$1"; then printf 'локальный (машина запуска)'; else printf 'ssh %s (порт %s)' "${TARGET[$1]}" "${PORT[$1]}"; fi; }
declare -A N_IF4=() N_PUB4=() N_IF6=() N_IP6=() N_MTU4=() N_MTU6=()

cleanup() {
  local n
  if [[ -n $WORK && -d $WORK ]]; then
    for n in entry exit; do
      [[ -n ${TARGET[$n]-} ]] && ! is_local "$n" && ssh -O exit -o ControlPath="$WORK/cm-$n" "${TARGET[$n]}" >/dev/null 2>&1 || true
    done
    rm -rf "$WORK"
  fi
}

ssh_cmd() {  # ssh_cmd NODE [-t] команда...
  local n=$1; shift
  local t=()
  if [[ ${1-} == -t ]]; then t=(-t); shift; fi
  if is_local "$n"; then bash -c "$*"; return; fi  # ssh склеивает аргументы так же
  ssh -p "${PORT[$n]}" \
      -o ControlMaster=auto -o ControlPath="$WORK/cm-$n" -o ControlPersist=20m \
      -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=20 -o ConnectTimeout=15 \
      ${t[@]+"${t[@]}"} "${TARGET[$n]}" "$@"
}

run_root() {  # run_root NODE ЛОКАЛЬНЫЙ_СКРИПТ — выполнить на узле от root
  local n=$1 file=$2 remote pre cmd
  remote="/tmp/dawg-$(date +%s)-$RANDOM.sh"
  ssh_cmd "$n" "umask 077 && cat > '$remote'" < "$file"
  case ${SUDO_MODE[$n]} in
    root)     pre="" ;;
    nopasswd) pre="sudo -n" ;;
    *)        pre="sudo" ;;
  esac
  cmd="$pre bash '$remote'; rc=\$?; rm -f '$remote'; exit \$rc"
  if [[ ${SUDO_MODE[$n]} == passwd ]]; then ssh_cmd "$n" -t "$cmd"; else ssh_cmd "$n" "$cmd"; fi
}

root_cmd() {  # root_cmd NODE "команда"
  local n=$1 c=$2
  case ${SUDO_MODE[$n]} in
    root)     ssh_cmd "$n" "$c" ;;
    nopasswd) ssh_cmd "$n" "sudo -n sh -c '$c'" ;;
    *)        ssh_cmd "$n" -t "sudo sh -c '$c'" ;;
  esac
}

nfo() { printf '%s' "${INFO[$1.$2]-}"; }

reboot_node() {  # перезагрузить VPS и дождаться ssh
  local n=$1 old new i
  is_local "$n" && die "Перезагрузите этот VPS вручную и запустите скрипт заново (будут сгенерированы новые ключи)"
  old=$(ssh_cmd "$n" 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null || true)
  info "Перезагрузка ${TARGET[$n]}..."
  root_cmd "$n" "systemctl reboot" >/dev/null 2>&1 || true
  ssh -O exit -o ControlPath="$WORK/cm-$n" "${TARGET[$n]}" >/dev/null 2>&1 || true
  sleep 20
  for (( i = 0; i < 60; i++ )); do
    new=$(ssh_cmd "$n" 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null || true)
    if [[ -n $new && $new != "$old" ]]; then
      INFO["$n.KERNEL"]=$(ssh_cmd "$n" 'uname -r' 2>/dev/null || true)
      ok "${TARGET[$n]} снова доступен, ядро ${INFO[$n.KERNEL]}"
      sleep 5
      return 0
    fi
    ssh -O exit -o ControlPath="$WORK/cm-$n" "${TARGET[$n]}" >/dev/null 2>&1 || true
    sleep 10
  done
  die "${TARGET[$n]} не вернулся после перезагрузки за 10 минут. Файлы: $OUT — запустите установку заново"
}

deploy_node() {  # deploy_node NODE BUNDLE МЕТКА — код 10 от узла = нужна перезагрузка (не более одной)
  local n=$1 bundle=$2 label=$3 rc reboots=0
  while :; do
    rc=0
    run_root "$n" "$bundle" || rc=$?
    [[ $rc -eq 10 ]] || return "$rc"
    (( reboots == 0 )) || die "$label: модуль не загрузился и после перезагрузки"
    reboots=1
    warn "$label: для загрузки модуля AmneziaWG нужна перезагрузка VPS"
    is_local "$n" && die "$label: это машина запуска, перезагрузите её вручную и запустите скрипт заново (будут сгенерированы новые ключи)"
    confirm "Перезагрузить ${TARGET[$n]} сейчас и продолжить установку?" Y \
      || die "Перезагрузите VPS вручную и запустите скрипт заново (будут сгенерированы новые ключи)"
    reboot_node "$n"
  done
}

# ─────────────────────────────── опрос узлов ───────────────────────────────
check_local() {
  local c
  (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) )) || die "Нужен bash 4.4 или новее"
  for c in wg od awk tr mktemp tar; do
    command -v "$c" >/dev/null 2>&1 || die "Не найдена команда '$c' на машине запуска${c/wg/ (установите wireguard-tools)}"
  done
}

# Скрипт (sh, от root) для чтения состояния DoubleAWG на узле: PREV и список outway-интерфейсов.
# OUTWAYS="имя:номер:порт:ula ...", ula — первые 4 группы ULA /64 Канала из Address конфига.
outways_chk_sh() {
  cat <<'CHK'
D=/etc/amnezia/amneziawg
if [ -f "$D/dawg.env" ]; then echo PREV=v2; else echo PREV=none; fi
ow=""
ula() { sed -n 's/^Address[[:space:]]*=[[:space:]]*\([0-9A-Fa-f]*:[0-9A-Fa-f]*:[0-9A-Fa-f]*:[0-9A-Fa-f]*\):.*/\1/p' "$1" 2>/dev/null | head -n1 | tr 'A-F' 'a-f'; }
for f in "$D"/outway.d/*.env; do
  [ -f "$f" ] || continue
  n=${f##*/}; n=${n%.env}
  r=$( . "$f" 2>/dev/null; echo "${OUTWAY_NUM:-0}:${OUTWAY_PORT:-}" )
  ow="$ow$n:${r%%:*}:${r#*:}:$(ula "$D/$n.conf") "
done
if [ -f "$D/dawg.env" ]; then
  r=$( . "$D/dawg.env" 2>/dev/null; echo "${OUTWAY_IF:-}:${OUTWAY_PORT:-}" )
  n=${r%%:*}
  if [ -n "$n" ] && [ -f "$D/$n.conf" ] && [ ! -f "$D/outway.d/$n.env" ]; then
    ow="$ow$n:0:${r#*:}:$(ula "$D/$n.conf") "
  fi
fi
echo "OUTWAYS=${ow% }"
CHK
}

write_probe() {
  {
    cat <<'PROBE'
export LC_ALL=C
. /etc/os-release 2>/dev/null
echo "OS_ID=${ID:-unknown}"
echo "OS_VER=${VERSION_ID:-unknown}"
echo "OS_NAME=${PRETTY_NAME:-unknown}"
echo "KERNEL=$(uname -r)"
v=$(systemd-detect-virt 2>/dev/null); echo "VIRT=${v:-unknown}"
if [ "$(id -u)" -eq 0 ]; then s=root
elif sudo -n true 2>/dev/null; then s=nopasswd
elif command -v sudo >/dev/null 2>&1; then s=passwd
else s=none; fi
echo "SUDO=$s"
defdev() { ip "$1" route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}'; }
if4=$(defdev -4); echo "IF4=$if4"
if [ -n "$if4" ]; then
  echo "IP4=$(ip -4 -o addr show dev "$if4" scope global 2>/dev/null | awk '{split($4,a,"/"); print a[1]; exit}')"
  echo "MTU4=$(cat "/sys/class/net/$if4/mtu" 2>/dev/null)"
fi
if6=$(defdev -6); echo "IF6=$if6"
if [ -n "$if6" ]; then
  echo "IP6=$(ip -6 -o addr show dev "$if6" scope global 2>/dev/null | awk '!/temporary|deprecated|tentative/ {split($4,a,"/"); if (a[1] !~ /^f[cd]/) {print a[1]; exit}}')"
  echo "MTU6=$(cat "/sys/class/net/$if6/mtu" 2>/dev/null)"
fi
pub=$( { curl -4 -fsS --max-time 6 https://api.ipify.org || curl -4 -fsS --max-time 6 https://ifconfig.me/ip || wget -4 -qO- --timeout=6 https://api.ipify.org; } 2>/dev/null | head -c 64 | tr -d '\r\n')
echo "PUB4=$pub"
echo "MOD_VER=$(modinfo -F version amneziawg 2>/dev/null)"
echo "LINKS=$(ls /sys/class/net 2>/dev/null | tr '\n' ' ')"
echo "UDPPORTS=$(ss -Hlun 2>/dev/null | awk '{n = split($4, a, ":"); if (a[n] ~ /^[0-9]+$/) print a[n]}' | sort -un | tr '\n' ' ')"
echo "ROUTES4=$(ip -4 route show table main 2>/dev/null | awk '$1 != "default" { n = ""; d = "-"; for (i = 1; i <= NF; i++) { if (n == "" && $i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/) n = $i; if ($i == "dev") d = $(i + 1) } if (n != "") { if (n !~ /\//) n = n "/32"; print n "@" d } }' | tr '\n' ' ')"
h=$(apt-cache policy "linux-headers-$(uname -r)" 2>/dev/null | awk '/Candidate:/ {print $2}')
echo "HEADERS=${h:-none}"
if [ -f /var/run/reboot-required ]; then echo "REBOOT=yes"; else echo "REBOOT=no"; fi
read -r -d '' chk <<'__CHK__' || true
PROBE
    outways_chk_sh
    cat <<'PROBE'
__CHK__
case $s in
  root) p=$(sh -c "$chk") ;;
  nopasswd) p=$(sudo -n sh -c "$chk") ;;
  *) p="PREV=unknown" ;;
esac
printf '%s\n' "$p"
PROBE
  } > "$WORK/probe.sh"
}

probe_node() {
  local n=$1 out k v
  if is_local "$n"; then info "Опрос этого VPS (local)..."
  else info "Подключение к ${TARGET[$n]} (порт ${PORT[$n]})..."; fi
  ssh_cmd "$n" true || die "Не удалось подключиться по ssh к ${TARGET[$n]}"
  out=$(ssh_cmd "$n" 'bash -s' < "$WORK/probe.sh") || die "Не удалось опросить ${TARGET[$n]}"
  while IFS='=' read -r k v; do
    case $k in
      OS_ID|OS_VER|OS_NAME|KERNEL|VIRT|SUDO|IF4|IP4|MTU4|IF6|IP6|MTU6|PUB4|MOD_VER|LINKS|UDPPORTS|ROUTES4|HEADERS|REBOOT|PREV|OUTWAYS)
        INFO["$n.$k"]=$v ;;
    esac
  done <<< "$out"
}

check_node() {
  local n=$1 label=$2 virt os ver hdr
  virt=$(nfo "$n" VIRT); os=$(nfo "$n" OS_ID); ver=$(nfo "$n" OS_VER); hdr=$(nfo "$n" HEADERS)
  SUDO_MODE[$n]=$(nfo "$n" SUDO)
  case ${SUDO_MODE[$n]} in
    root|nopasswd) ;;
    passwd) warn "$label: sudo требует пароль — его спросят во время установки" ;;
    *) die "$label: пользователь не root и sudo недоступен" ;;
  esac
  case $virt in
    openvz|lxc|lxc-libvirt|systemd-nspawn|docker|podman|rkt|wsl|proot)
      die "$label: контейнерная виртуализация ($virt) — свой модуль ядра загрузить нельзя, kernel-mode невозможен" ;;
  esac
  if [[ $os != ubuntu || $ver != 24.04 ]]; then
    warn "$label: ОС '$(nfo "$n" OS_NAME)', скрипт рассчитан на Ubuntu 24.04"
    confirm "Продолжить на свой страх и риск?" N || exit 1
  fi
  if [[ $hdr == none || $hdr == "(none)" ]]; then
    warn "$label: для ядра $(nfo "$n" KERNEL) нет linux-headers — будет поставлено актуальное ядро и предложена перезагрузка."
  fi
  if [[ $(nfo "$n" REBOOT) == yes ]]; then
    warn "$label: система ждет перезагрузки (/var/run/reboot-required); при необходимости скрипт предложит перезагрузить VPS."
  fi
  # на VPS2 существующие outway-интерфейсы не удаляются: действие выбирает choose_exit_action
  if [[ $n == entry && $(nfo "$n" PREV) == v2 ]]; then
    warn "$label: найдена предыдущая установка DoubleAWG — она будет полностью удалена (вместе с клиентами)."
    confirm "Удалить и установить заново?" N || exit 1
  fi
}

fetch_prev_sudo() {  # fetch_prev_sudo NODE — состояние DoubleAWG через sudo с паролем (проба без пароля его не прочитала)
  local n=$1 out k v
  [[ $(nfo "$n" PREV) == unknown && ${SUDO_MODE[$n]-} == passwd ]] || return 0
  info "Чтение состояния DoubleAWG на ${TARGET[$n]} (потребуется пароль sudo; следующие строки служебные)..."
  outways_chk_sh > "$WORK/chk.sh"
  run_root "$n" "$WORK/chk.sh" 2>&1 | tr -d '\r' | tee "$WORK/chk.out" >&2 || true
  while IFS='=' read -r k v; do
    case $k in PREV|OUTWAYS) INFO["$n.$k"]=$v ;; esac
  done < "$WORK/chk.out"
}

confirm_node() {
  local n=$1 label=$2 if4 ip4 pub4 if6 ip6 ep4
  if4=$(nfo "$n" IF4); ip4=$(nfo "$n" IP4); pub4=$(nfo "$n" PUB4)
  if6=$(nfo "$n" IF6); ip6=$(nfo "$n" IP6)
  is_ipv4 "$pub4" || pub4=""
  ep4=${pub4:-$ip4}
  printf '\n%s%s — %s%s\n' "$C_B" "$label" "${TARGET[$n]}" "$C_0" >&2
  printf '  ОС / ядро / вирт.:    %s / %s / %s\n' "$(nfo "$n" OS_NAME)" "$(nfo "$n" KERNEL)" "$(nfo "$n" VIRT)" >&2
  printf '  Интерфейс IPv4:       %s\n' "${if4:-не найден}" >&2
  printf '  IPv4 на интерфейсе:   %s\n' "${ip4:-—}" >&2
  printf '  Публичный IPv4:       %s\n' "${pub4:-не определен}" >&2
  printf '  Интерфейс IPv6:       %s\n' "${if6:-нет маршрута IPv6 по умолчанию}" >&2
  printf '  Публичный IPv6:       %s\n' "${ip6:-—}" >&2
  if [[ -n $(nfo "$n" MOD_VER) ]]; then printf '  AmneziaWG (модуль):   %s\n' "$(nfo "$n" MOD_VER)" >&2; fi
  if [[ -n $pub4 && -n $ip4 && $pub4 != "$ip4" ]]; then
    warn "Адрес на интерфейсе ($ip4) отличается от публичного ($pub4) — VPS за NAT, будет использован публичный."
  fi
  if ! confirm "Данные верны?" Y; then
    ask if4 "  Внешний интерфейс IPv4" "$if4"
    ask ep4 "  Публичный IPv4" "$ep4"
    ask if6 "  Внешний интерфейс IPv6 (пусто — IPv6 нет)" "$if6"
    if [[ -n $if6 ]]; then ask ip6 "  Публичный IPv6" "$ip6"; else ip6=""; fi
  fi
  [[ -n $if4 ]] || die "$label: не задан внешний интерфейс IPv4"
  is_ipv4 "$ep4" || die "$label: некорректный IPv4 '$ep4'"
  [[ -z $ip6 ]] || is_ipv6 "$ip6" || die "$label: некорректный IPv6 '$ip6'"
  N_IF4[$n]=$if4; N_PUB4[$n]=$ep4; N_IF6[$n]=$if6; N_IP6[$n]=$ip6
  if [[ $if4 == "$(nfo "$n" IF4)" && -n $(nfo "$n" MTU4) ]]; then N_MTU4[$n]=$(nfo "$n" MTU4); else N_MTU4[$n]=1500; fi
  if [[ -n $if6 && $if6 == "$(nfo "$n" IF6)" && -n $(nfo "$n" MTU6) ]]; then N_MTU6[$n]=$(nfo "$n" MTU6); else N_MTU6[$n]=1500; fi
}

link_on_node() { [[ " $(nfo "$1" LINKS) " == *" $2 "* ]]; }

ask_obf() {  # ask_obf VAR_УРОВЕНЬ VAR_ШИФР ВЕРСИЯ_AWG УРОВЕНЬ_ПО_УМОЛЧАНИЮ ШИФР_ПО_УМОЛЧАНИЮ [отступ]
  local __lv=$1 __en=$2 __ver=$3 __a __n __d __pre=${6-}
  case $4 in eco) __d=1 ;; strong) __d=3 ;; *) __d=2 ;; esac
  while :; do
    ask __a "${__pre}Уровень обфускации: 1 — экономный, 2 — сбалансированный, 3 — усиленный" "$__d"
    __n=$(obf_level_norm "$__a") && break
    warn "Допустимо: 1, 2 или 3"
  done
  printf -v "$__lv" '%s' "$__n"
  printf -v "$__en" '%s' no
  case $__ver in
    3|3.1) if confirm "${__pre}Шифрование заголовков (HeaderProtectionKey; нужен клиент с его поддержкой)?" "$([[ $5 == yes ]] && echo Y || echo N)"; then printf -v "$__en" '%s' yes; fi ;;
  esac
}

ask_awg_version() {  # ask_awg_version VAR "вопрос" ПО_УМОЛЧАНИЮ
  local __v=$1 __a
  while :; do
    ask __a "$2" "$3"
    if awg_ver_ok "$__a"; then break; fi
    warn "Допустимо: 1, 1.5, 2, 3, 3.1"
  done
  case $__a in
    3|3.1) warn "AWG $__a: нужны свежие клиенты (AmneziaVPN 5.0.1.5+); многие роутеры и старые приложения поддерживают только до 2.0." ;;
  esac
  printf -v "$__v" '%s' "$__a"
}

# ═════════════ выходной узел: имеющиеся outway-интерфейсы и выбор действия ═════════════
# INFO[exit.OUTWAYS] = "имя:номер:порт:ula ..." (ula — первые 4 группы ULA /64 Канала, например fd3a:5b7c:9d01:1).
# Результат choose_exit_action: EXIT_ACTION (new|replace|add), OUTWAY_IF, OUTWAY_NUM, EXIT_OLD_PORT
# (порт заменяемого интерфейса, иначе пусто), EXIT_REPLACED (имя заменяемого, иначе пусто).
exit_outway_names() {  # имена найденных outway-интерфейсов, по одному в строке
  local e
  for e in $(nfo exit OUTWAYS); do printf '%s\n' "${e%%:*}"; done
}
exit_outway_get() {  # exit_outway_get ИМЯ num|port|ula — поле найденного outway-интерфейса (код 1, если его нет)
  local e nm num port ula
  for e in $(nfo exit OUTWAYS); do
    IFS=: read -r nm num port ula <<< "$e"
    [[ $nm == "$1" ]] || continue
    case $2 in num) echo "$num" ;; port) echo "$port" ;; ula) echo "$ula" ;; esac
    return 0
  done
  return 1
}
exit_outway_ulas() {  # ULA-префиксы найденных outway-интерфейсов (кроме $1 — заменяемого), через пробел
  local e nm num port ula out=""
  for e in $(nfo exit OUTWAYS); do
    IFS=: read -r nm num port ula <<< "$e"
    [[ $nm != "${1-}" && -n $ula ]] && out+="${ula,,} "
  done
  printf '%s' "$out"
}
free_outway_name() {  # первое свободное имя outway2, outway3, ... (нет ни в реестре, ни среди интерфейсов узла)
  local i nm
  for (( i = 2; i < 100; i++ )); do
    nm="outway$i"
    if ! exit_outway_get "$nm" num >/dev/null && ! link_on_node exit "$nm"; then echo "$nm"; return 0; fi
  done
  return 1
}
free_outway_num() {  # наименьший свободный номер интерфейса (0..99)
  local i e used=" "
  for e in $(nfo exit OUTWAYS); do e=${e#*:}; used+="${e%%:*} "; done
  for (( i = 0; i < 100; i++ )); do
    if [[ $used != *" $i "* ]]; then echo "$i"; return 0; fi
  done
  return 1
}
exit_ports_used() {  # занятые UDP-порты на VPS2: порты outway-интерфейсов и любые слушающие сокеты
  local e used
  used=$(nfo exit UDPPORTS)
  for e in $(nfo exit OUTWAYS); do e=${e#*:}; e=${e#*:}; used+=" ${e%%:*}"; done
  printf '%s' "$used"
}
free_udp_port() {  # free_udp_port "занятые порты через пробел" — случайный свободный порт 20000..60999
  local p used=" $1 "
  p=$(rnd 20000 60999)
  while [[ $used == *" $p "* ]]; do p=$(rnd 20000 60999); done
  echo "$p"
}
gen_ula() {  # gen_ula "занятые префиксы" — ULA_NET вида fdXX:XXXX:XXXX:1, не совпадающий с занятыми
  local b used=" ${1-} "
  while :; do
    b=$(hexbytes 5)
    ULA_NET="fd${b:0:2}:${b:2:4}:${b:6:4}:1"
    [[ $used != *" $ULA_NET "* ]] && break
  done
}

choose_exit_action() {
  local names=() nm i sel n act=${EXIT_ACTION-} want=${EXIT_OUTWAY-} def
  EXIT_OLD_PORT=""; EXIT_REPLACED=""
  mapfile -t names < <(exit_outway_names)
  if (( ${#names[@]} == 0 )); then
    case $act in
      ""|new) ;;
      *) warn "EXIT_ACTION=$act: на VPS2 нет outway-интерфейсов DoubleAWG — выполняется новая установка" ;;
    esac
    EXIT_ACTION=new; OUTWAY_NUM=0
    if [[ $(nfo exit PREV) == v2 ]]; then
      warn "На VPS2 есть файлы DoubleAWG без outway-интерфейсов — они будут перезаписаны."
    fi
    ask OUTWAY_IF "Выход из Канала на VPS2" "${want:-outway}"
    valid_ifname "$OUTWAY_IF" || die "Имя '$OUTWAY_IF': до 15 символов, латиница, цифры, _ = + . -"
    if link_on_node exit "$OUTWAY_IF"; then
      warn "На VPS2 уже есть интерфейс $OUTWAY_IF — он будет остановлен и перезаписан."
      confirm "Продолжить?" N || exit 1
    fi
    return 0
  fi

  printf '\n%sНа VPS2 уже есть outway-интерфейсы DoubleAWG:%s\n' "$C_B" "$C_0" >&2
  for nm in "${names[@]}"; do
    printf '  %-16s номер %s, UDP-порт %s\n' "$nm" "$(exit_outway_get "$nm" num)" "$(exit_outway_get "$nm" port)" >&2
  done
  case $act in
    "") ;;
    replace|add) ;;
    *) die "EXIT_ACTION: допустимо replace или add (на VPS2 уже есть outway-интерфейсы), получено '$act'" ;;
  esac
  if [[ -z $act ]]; then
    printf '  1) Заменить (перенастроить) найденный outway-интерфейс\n' >&2
    printf '  2) Добавить новый outway-интерфейс (для еще одного входного VPS1)\n' >&2
    while :; do
      ask sel "Что сделать?" "2"
      case $sel in 1) act=replace; break ;; 2) act=add; break ;; esac
      warn "Введите 1 или 2"
    done
  fi
  EXIT_ACTION=$act

  if [[ $act == replace ]]; then
    if [[ -n $want ]]; then
      exit_outway_get "$want" num >/dev/null || die "EXIT_OUTWAY: интерфейса '$want' нет среди outway на VPS2 (${names[*]})"
      sel=$want
    elif (( ${#names[@]} == 1 )); then
      sel=${names[0]}
    else
      for i in "${!names[@]}"; do
        nm=${names[i]}
        printf '  %d) %s (номер %s, порт %s)\n' "$(( i + 1 ))" "$nm" "$(exit_outway_get "$nm" num)" "$(exit_outway_get "$nm" port)" >&2
      done
      while :; do
        ask n "Какой интерфейс заменить (номер в списке)" "1"
        [[ $n =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#names[@]} )) && break
        warn "Введите число от 1 до ${#names[@]}"
      done
      sel=${names[n-1]}
    fi
    OUTWAY_IF=$sel; OUTWAY_NUM=$(exit_outway_get "$sel" num); EXIT_OLD_PORT=$(exit_outway_get "$sel" port); EXIT_REPLACED=$sel
    warn "Интерфейс $OUTWAY_IF (номер $OUTWAY_NUM, порт $EXIT_OLD_PORT) будет остановлен и создан заново с новыми ключами."
    warn "Входной VPS1, подключенный сейчас к нему, потеряет Канал, пока на нем не будет установлен новый (этим запуском или повторным)."
    confirm "Заменить $OUTWAY_IF?" N || exit 1
  else
    def=${want:-$(free_outway_name)}
    while :; do
      ask OUTWAY_IF "Имя нового outway-интерфейса на VPS2" "$def"
      if ! valid_ifname "$OUTWAY_IF"; then warn "Имя: до 15 символов, латиница, цифры, _ = + . -"
      elif exit_outway_get "$OUTWAY_IF" num >/dev/null; then warn "Интерфейс $OUTWAY_IF уже есть среди outway на VPS2"
      elif link_on_node exit "$OUTWAY_IF"; then warn "На VPS2 уже есть сетевой интерфейс $OUTWAY_IF"
      else break; fi
      [[ -z $want ]] || die "EXIT_OUTWAY: имя '$want' недопустимо или занято"
      def=$(free_outway_name)
    done
    OUTWAY_NUM=$(free_outway_num) || die "На VPS2 исчерпаны номера outway-интерфейсов (0..99)"
    info "Новый интерфейс: $OUTWAY_IF, номер $OUTWAY_NUM; существующие интерфейсы остаются без изменений."
  fi
}
# ═════════════════════════ скрипты, которые остаются на серверах ═════════════════════════
src_lib() {
  cat <<'LIB'
#!/bin/bash
# DoubleAWG: общие функции и параметры узла. Подключается остальными dawg-*.sh, сам не запускается.
D=${DAWG_DIR:-/etc/amnezia/amneziawg}
KEYGEN="awg genkey"
if [ -f "$D/dawg.env" ]; then . "$D/dawg.env"; fi
# Старая установка VPS2 (один outway) хранила параметры интерфейса прямо в dawg.env — запоминаем их
# отдельно: outway_load перезаписывает OUTWAY_* значениями выбранного интерфейса.
LEGACY_OUTWAY_IF=${OUTWAY_IF:-}; LEGACY_OUTWAY_PORT=${OUTWAY_PORT:-}; LEGACY_CHANNEL_AWG=${CHANNEL_AWG:-}
SHARED_IPT_IN=${IPT_IN:-iptables}
OBF_KEYS='Jc|Jmin|Jmax|S1|S2|S3|S4|H1|H2|H3|H4|I1|I2|I3|I4|I5|HeaderProtectionKey|ContentPaddingAddition|RandomTrailers|DisableCookies|RekeyAfterTime|RekeyTimeout|RejectAfterTime|KeepaliveTimeout|MaxHandshakeAttempts'

_clr() { if [ -t 2 ]; then printf '\033[%sm' "$1"; fi; }
log()  { printf '%s[%s]%s %s\n' "$(_clr '1;36')" "$(hostname)" "$(_clr 0)" "$*" >&2; }
warn() { printf '%s[%s] !%s %s\n' "$(_clr '1;33')" "$(hostname)" "$(_clr 0)" "$*" >&2; }
die()  { printf '%s[%s] ОШИБКА:%s %s\n' "$(_clr '1;31')" "$(hostname)" "$(_clr 0)" "$*" >&2; exit 1; }
need_root() { [ "$(id -u)" -eq 0 ] || die "нужны права root: sudo $0"; }
need_role() { [ "${DAWG_ROLE:-}" = "$1" ] || die "скрипт для узла '$1', а этот узел: '${DAWG_ROLE:-не настроен}'"; }
has_tty() { { true </dev/tty; } 2>/dev/null; }
ask() {
  local __v=$1 __p=$2 __d=${3-} __a=""
  if has_tty; then
    if [ -n "$__d" ]; then read -r -p "$__p [$__d]: " __a </dev/tty || true
    else read -r -p "$__p: " __a </dev/tty || true; fi
  fi
  [ -z "$__a" ] && __a=$__d
  printf -v "$__v" '%s' "$__a"
}
confirm() {
  local def=${2:-Y} a hint="[Y/n]"
  [ "$def" = N ] && hint="[y/N]"
  if ! has_tty; then [ "$def" = Y ]; return; fi
  while :; do
    read -r -p "$1 $hint: " a </dev/tty || a=""
    a=${a:-$def}
    case ${a,,} in y|yes|д|да) return 0 ;; n|no|н|нет) return 1 ;; esac
  done
}
valid_ifname() { [[ ${1-} =~ ^[A-Za-z0-9_=+.-]{1,15}$ ]]; }
link_exists() { ip link show "$1" >/dev/null 2>&1; }
link_up() { [ -n "$(ip link show "$1" up 2>/dev/null)" ]; }
port_busy() { ss -Hlun 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$1\$"; }
gates_all() {
  local f
  for f in "$D"/dawg-gates/*.env; do
    [ -e "$f" ] || continue
    f=${f##*/}; echo "${f%.env}"
  done
}
# Реестр outway-интерфейсов VPS2: по файлу $D/outway.d/<имя>.env на интерфейс (OUTWAY_IF, OUTWAY_NUM,
# OUTWAY_PORT, CHANNEL_AWG, IPT_IN). Старая установка (OUTWAY_IF в dawg.env, каталога outway.d нет) —
# интерфейс №0. Номер N задает метку 0x444e000N, таблицу 7100+N и приоритет правила 31000+N.
outway_list() {  # имена outway-интерфейсов (реестр, затем старая установка), по одному в строке
  local f n
  for f in "$D"/outway.d/*.env; do
    [ -e "$f" ] || continue
    n=${f##*/}; echo "${n%.env}"
  done
  if [ -n "$LEGACY_OUTWAY_IF" ] && [ ! -e "$D/outway.d/$LEGACY_OUTWAY_IF.env" ] && [ -f "$D/$LEGACY_OUTWAY_IF.conf" ]; then
    echo "$LEGACY_OUTWAY_IF"
  fi
}
outway_load() {  # outway_load ИМЯ — параметры интерфейса в OUTWAY_IF OUTWAY_NUM OUTWAY_PORT CHANNEL_AWG IPT_IN
  local n=${1-}
  valid_ifname "$n" || return 1
  OUTWAY_NUM=0; OUTWAY_PORT=""; CHANNEL_AWG=""; IPT_IN=$SHARED_IPT_IN
  if [ -f "$D/outway.d/$n.env" ]; then
    . "$D/outway.d/$n.env"
  elif [ "$n" = "$LEGACY_OUTWAY_IF" ]; then
    OUTWAY_PORT=$LEGACY_OUTWAY_PORT; CHANNEL_AWG=$LEGACY_CHANNEL_AWG
  else
    return 1
  fi
  OUTWAY_IF=$n
  case $OUTWAY_NUM in ''|*[!0-9]*) return 1 ;; esac
  OUTWAY_NUM=$(( 10#$OUTWAY_NUM ))
  [ "$OUTWAY_NUM" -le 99 ]
}
outway_default() {  # имя интерфейса №0 — для PostUp/PostDown старых конфигов, вызывающих хук без имени
  local n
  if [ -n "$LEGACY_OUTWAY_IF" ] && outway_load "$LEGACY_OUTWAY_IF"; then echo "$LEGACY_OUTWAY_IF"; return 0; fi
  for n in $(outway_list); do
    if outway_load "$n" && [ "$OUTWAY_NUM" -eq 0 ]; then echo "$n"; return 0; fi
  done
  return 1
}
ipt() {  # ipt add|del БИНАРЬ ТАБЛИЦА ЦЕПОЧКА правило...
  local op=$1 bin=$2 tbl=$3 chain=$4; shift 4
  case $op in
    add) "$bin" -w -t "$tbl" -C "$chain" "$@" 2>/dev/null || "$bin" -w -t "$tbl" -I "$chain" "$@" ;;
    del) while "$bin" -w -t "$tbl" -C "$chain" "$@" 2>/dev/null; do "$bin" -w -t "$tbl" -D "$chain" "$@"; done ;;
  esac
}
ufw_dawg_del() {  # ufw_dawg_del МЕТКА — удалить правила ufw, comment которых начинается с МЕТКИ
  command -v ufw >/dev/null 2>&1 || return 0
  local tag=$1 n l
  if ufw status 2>/dev/null | grep -q '^Status: active'; then
    while n=$(ufw status numbered 2>/dev/null | awk -F'[][]' -v t="# $tag" 'index($0, t) {gsub(/ /, "", $2); print $2; exit}'); [ -n "$n" ]; do
      ufw --force delete "$n" >/dev/null || break
    done
  else
    ufw show added 2>/dev/null | grep -F "'$tag" | while IFS= read -r l; do
      l=${l#ufw }; l=${l% comment *}
      eval "ufw delete $l" >/dev/null 2>&1 || true
    done || true   # grep без совпадений (pipefail) не должен прерывать вызывающий скрипт с set -e
  fi
}
ufw_dawg_add() {  # ufw_dawg_add МЕТКА "правило" ... — правила ufw (старые с той же меткой удаляются)
  local tag=$1 r; shift
  if ! command -v ufw >/dev/null 2>&1; then log "ufw не установлен — правила ufw пропущены"; return 0; fi
  ufw_dawg_del "$tag"
  for r in "$@"; do eval "ufw $r" >/dev/null || warn "ufw: не удалось добавить: $r"; done
  log "ufw: правила '${tag% }' добавлены"
}
awg_check_conf() {  # awg_check_conf CONF — принимают ли модуль и awg параметры конфига
  local f=$1 t="dawgchk$$" tmp rc=0
  t=${t:0:15}; tmp=$(mktemp)
  if ! awg-quick strip "$f" 2>/dev/null | grep -v '^ListenPort' > "$tmp"; then rm -f "$tmp"; return 1; fi
  if ! ip link add "$t" type amneziawg 2>/dev/null; then rm -f "$tmp"; warn "не удалось создать тестовый интерфейс amneziawg"; return 1; fi
  awg setconf "$t" "$tmp" 2>"$tmp.err" || rc=1
  ip link del "$t" 2>/dev/null || true
  if [ "$rc" -ne 0 ]; then cat "$tmp.err" >&2; fi
  rm -f "$tmp" "$tmp.err"
  return "$rc"
}
# rpf_relax ИНТЕРФЕЙС — выключить rp_filter на интерфейсе Канала.
# У интерфейса Канала нет IPv4-адреса, а через него идут чужие IPv4-источники (клиенты, ответы из
# интернета); ядро отбрасывает такие пакеты даже при rp_filter=2 ("Invalid cross-device link").
# Действующее значение = max(all, интерфейс), поэтому all опускается до 0, а остальным интерфейсам
# (и default — для будущих) выставляется не меньше прежнего all, чтобы их защита не ослабла.
rpf_protect() {  # опустить all до 0, сохранив действующий уровень на всех интерфейсах (кроме $1 и интерфейсов Канала)
  local base=${RPF_DIR:-/proc/sys/net/ipv4/conf} all f v skip
  all=$(cat "$base/all/rp_filter" 2>/dev/null || echo 0)
  [ "$all" != 0 ] || return 0
  # интерфейсы Канала (все outway на VPS2, inway на VPS1) должны остаться с rp_filter=0, иначе их трафик отбрасывается
  skip=" $(outway_list 2>/dev/null | tr '\n' ' ') ${INWAY_IF:-} ${1:-} "
  for f in "$base"/*/rp_filter; do
    case $f in "$base/all/rp_filter") continue ;; esac
    v=${f%/rp_filter}; v=${v##*/}
    case $skip in *" $v "*) continue ;; esac
    v=$(cat "$f" 2>/dev/null || echo 0)
    if [ "$v" -lt "$all" ]; then echo "$all" > "$f" 2>/dev/null || true; fi
  done
  echo 0 > "$base/all/rp_filter"
}
rpf_relax() {
  local base=${RPF_DIR:-/proc/sys/net/ipv4/conf}
  rpf_protect "$1"
  echo 0 > "$base/$1/rp_filter"
}
LIB
  declare -f $SHARED_FUNCS
}

src_entry_hooks() {
  cat <<'HOOKS'
#!/bin/bash
# DoubleAWG: правила входного узла (VPS1).
#   Из PostUp/PostDown:  channel-up | channel-down | gate-up <имя> | gate-down <имя>
#   Вручную:             split-up <имя> | split-down <имя> | split-status [<имя>] | split-update
set -u
. "${DAWG_DIR:-/etc/amnezia/amneziawg}/dawg-lib.sh"
RU_LIST="$D/dawg-ru.txt"            # российские IPv4-подсети (обновляется: split-update, таймер)
RU_EXTRA="$D/dawg-ru-extra.txt"     # свои подсети НАПРЯМУЮ (CIDR по строке)
RU_EXCLUDE="$D/dawg-ru-exclude.txt" # подсети всегда В КАНАЛ, даже российские
RU_SOURCES=(
  "delegated https://ftp.ripe.net/pub/stats/ripencc/delegated-ripencc-latest"
  "ripestat https://stat.ripe.net/data/country-resource-list/data.json?resource=RU&v4_format=prefix"
  "plain https://www.ipdeny.com/ipblocks/data/aggregated/ru-aggregated.zone"
)

gate_load() {
  [ -f "$D/dawg-gates/$1.env" ] || die "нет входного интерфейса '$1'"
  . "$D/dawg-gates/$1.env"
  TBL=$(( RT_BASE + GATE_NUM )); FLAG="/run/dawg-split.$GATE_NAME"
}
gate_fw() {
  local op=$1 G=$GATE_NAME
  # порядок важен: -I вставляет в начало, DROP добавляется первым и оказывается ниже ACCEPT
  ipt "$op" iptables filter FORWARD -i "$G" -j DROP
  ipt "$op" iptables filter FORWARD -i "$G" -o "$INWAY_IF" -j ACCEPT
  ipt "$op" iptables filter FORWARD -i "$INWAY_IF" -o "$G" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
  ipt "$op" iptables mangle FORWARD -o "$G" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
  ipt "$op" iptables filter INPUT -p udp --dport "$GATE_PORT" -j ACCEPT
}
gate_rules_del() {
  while ip -4 rule del pref 31000 iif "$GATE_NAME" to "$GATE_NET" lookup main 2>/dev/null; do :; done
  while ip -4 rule del pref 31001 iif "$GATE_NAME" lookup "$TBL" 2>/dev/null; do :; done
}
gate_rules_add() {
  gate_rules_del
  ip -4 rule add pref 31000 iif "$GATE_NAME" to "$GATE_NET" lookup main
  ip -4 rule add pref 31001 iif "$GATE_NAME" lookup "$TBL"
}
gate_table() {
  ip -4 route replace blackhole default metric 4096 table "$TBL"   # kill-switch
  if link_up "$INWAY_IF"; then ip -4 route replace default dev "$INWAY_IF" metric 10 table "$TBL"; fi
}

# ── split: в таблице интерфейса для российских подсетей ставится "throw" — поиск уходит в main ──
split_rules() {
  local op=$1
  ipt "$op" iptables nat    POSTROUTING -s "$GATE_NET" -o "$WAN_IF" -j MASQUERADE
  ipt "$op" iptables filter FORWARD -i "$WAN_IF" -o "$GATE_NAME" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
  ipt "$op" iptables filter FORWARD -i "$GATE_NAME" -o "$WAN_IF" -j ACCEPT
}
split_routes_del() {
  ip -4 route show table "$TBL" 2>/dev/null \
    | awk -v t="$TBL" '$1 == "throw" { print "route del throw " $2 " table " t }' \
    | ip -4 -force -batch - 2>/dev/null || true
}
split_off() { split_routes_del; split_rules del; rm -f "$FLAG"; }
split_on() {
  if [ ! -s "$RU_LIST" ]; then
    ru_fetch || { warn "списка RU нет — split на $GATE_NAME НЕ включен (весь трафик идет в Канал)"; return 0; }
  fi
  split_off
  sed -e 's/[[:space:]]//g' -e '/^$/d' -e "s|.*|route replace throw & table $TBL|" "$RU_LIST" \
    | ip -4 -force -batch - || warn "часть маршрутов split не добавилась"
  split_rules add
  touch "$FLAG"
  log "split на $GATE_NAME включен: напрямую $(ip -4 route show table "$TBL" | grep -c '^throw') подсетей"
}
ru_fetch() {
  local tmp src fmt url
  tmp=$(mktemp -d) || return 1
  for src in "${RU_SOURCES[@]}"; do
    fmt=${src%% *}; url=${src#* }
    curl -fsSL --retry 2 --max-time 120 "$url" -o "$tmp/raw" 2>/dev/null || { warn "не скачалось: $url"; continue; }
    if python3 - "$fmt" "$tmp/raw" "$RU_EXTRA" "$RU_EXCLUDE" > "$tmp/list" <<'PY'
import sys, json, ipaddress as ia
fmt, src, extra, excl = sys.argv[1:5]
def rng(a, b):
    return list(ia.summarize_address_range(ia.IPv4Address(a), ia.IPv4Address(b)))
def readlist(path):
    out = []
    try:
        for line in open(path, encoding="utf-8", errors="ignore"):
            line = line.split("#", 1)[0].strip()
            if line:
                out.append(ia.IPv4Network(line, strict=False))
    except FileNotFoundError:
        pass
    return out
nets = []
if fmt == "delegated":          # registry|CC|type|start|count|date|status
    for line in open(src, encoding="utf-8", errors="ignore"):
        p = line.strip().split("|")
        if len(p) >= 7 and p[1] == "RU" and p[2] == "ipv4" and p[6] in ("allocated", "assigned"):
            start = ia.IPv4Address(p[3])
            nets += rng(start, start + int(p[4]) - 1)
elif fmt == "ripestat":
    for r in json.load(open(src))["data"]["resources"]["ipv4"]:
        if "-" in r:
            a, b = r.split("-", 1); nets += rng(a.strip(), b.strip())
        else:
            nets.append(ia.IPv4Network(r, strict=False))
else:
    nets = readlist(src)
if len(nets) < 1000:
    sys.exit("слишком короткий список: %d" % len(nets))
nets = list(ia.collapse_addresses(nets + readlist(extra)))
for e in readlist(excl):
    res = []
    for n in nets:
        if n.subnet_of(e):
            continue
        if e.subnet_of(n):
            res += n.address_exclude(e)
        else:
            res.append(n)
    nets = res
for n in ia.collapse_addresses(nets):
    print(n)
PY
    then
      install -m 600 "$tmp/list" "$RU_LIST"
      log "список RU обновлен ($fmt): $(wc -l < "$RU_LIST") подсетей"
      rm -rf "$tmp"; return 0
    fi
    warn "не удалось разобрать $url"
  done
  rm -rf "$tmp"; return 1
}

cmd=${1:-}; arg=${2:-}
case $cmd in
  channel-up)
    rpf_relax "$INWAY_IF" || warn "не удалось выключить rp_filter на $INWAY_IF — ответы из Канала будут отбрасываться"
    ipt add iptables mangle FORWARD -o "$INWAY_IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
    for g in $(gates_all); do ( gate_load "$g"; ip -4 route replace default dev "$INWAY_IF" metric 10 table "$TBL" ); done ;;
  channel-down)
    ipt del iptables mangle FORWARD -o "$INWAY_IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
    for g in $(gates_all); do ( gate_load "$g"; ip -4 route del default dev "$INWAY_IF" metric 10 table "$TBL" 2>/dev/null || true ); done ;;
  gate-up)
    gate_load "$arg"; sysctl -qw net.ipv4.ip_forward=1
    split_off; gate_fw del; gate_fw add; gate_rules_add; gate_table ;;
  gate-down)
    gate_load "$arg"; split_off; gate_fw del; gate_rules_del
    ip -4 route flush table "$TBL" 2>/dev/null || true ;;
  split-up)   gate_load "$arg"; split_on ;;
  split-down) gate_load "$arg"; split_off; log "split на $GATE_NAME выключен" ;;
  split-update)
    ru_fetch || die "ни один источник списка RU не сработал"
    for g in $(gates_all); do ( gate_load "$g"; if [ -e "$FLAG" ]; then split_on; fi ); done ;;
  split-status)
    for g in ${arg:-$(gates_all)}; do
      ( gate_load "$g"
        if [ -e "$FLAG" ]; then echo "$g: split ВКЛЮЧЕН, напрямую $(ip -4 route show table "$TBL" | grep -c '^throw') подсетей"
        else echo "$g: split выключен (весь трафик в Канал)"; fi )
    done
    if [ -s "$RU_LIST" ]; then echo "список RU: $(wc -l < "$RU_LIST") подсетей, обновлен $(date -r "$RU_LIST" '+%F %T')"; fi ;;
  *) sed -n '2,5p' "$0" >&2; exit 1 ;;
esac
exit 0
HOOKS
}

src_exit_hooks() {
  cat <<'HOOKS'
#!/bin/bash
# DoubleAWG: правила выходного узла (VPS2) для ОДНОГО outway-интерфейса. Вызывается из PostUp/PostDown
# его конфига:
#   dawg-exit.sh channel-up|channel-down <интерфейс>
# Параметры интерфейса берутся из $D/outway.d/<интерфейс>.env (см. outway_load в dawg-lib.sh).
# Без имени интерфейса (конфиги старой установки) используется интерфейс №0.
#
# Подсети клиентов VPS2 не знает: соединения, пришедшие из Канала, помечаются (CONNMARK),
# по метке делается NAT, а ответы по метке возвращаются в Канал через свою таблицу маршрутизации.
# Поэтому на VPS1 можно добавлять входные интерфейсы с любыми подсетями, не меняя VPS2.
#
# Интерфейс с номером N (outway = 0): метка 0x444e000N (маска 0xffffffff — метки разных интерфейсов
# не пересекаются), таблица 7100+N (default dev <интерфейс>), приоритет ip rule 31000+N, свой UDP-порт.
# Все правила привязаны к интерфейсу/метке/порту, поэтому несколько интерфейсов не мешают друг другу.
set -u
. "${DAWG_DIR:-/etc/amnezia/amneziawg}/dawg-lib.sh"
ACT=${1:-}
case $ACT in
  channel-up|channel-down) ;;
  *) echo "usage: $0 channel-up|channel-down [<интерфейс>]" >&2; exit 1 ;;
esac
IFN=${2:-}
if [ -z "$IFN" ]; then IFN=$(outway_default) || IFN=""; fi
if [ -z "$IFN" ] || ! outway_load "$IFN"; then
  if [ "$ACT" = channel-down ]; then warn "нет состояния интерфейса '${2:-?}' ($D/outway.d) — правила не сняты"; exit 0; fi
  die "не найдено состояние интерфейса '${2:-?}' ($D/outway.d/<имя>.env)"
fi
[ -n "${WAN_IF:-}" ] || die "в $D/dawg.env не задан WAN_IF"
MARK=$(printf '0x%08x' $(( 0x444e0000 + OUTWAY_NUM )))/0xffffffff   # метка соединений из этого интерфейса
OLD_MARK=0x444e0000/0xffff0000   # метка старой установки (только №0): ее правила снимаются при перезапуске
TBL=$(( 7100 + OUTWAY_NUM ))     # таблица: default dev $OUTWAY_IF
PREF=$(( 31000 + OUTWAY_NUM ))   # приоритет ip rule
rules() {  # rules add|del МЕТКА
  local op=$1 mark=$2
  ipt "$op" iptables mangle PREROUTING -i "$OUTWAY_IF" -j CONNMARK --set-xmark "$mark"
  ipt "$op" iptables mangle PREROUTING -i "$WAN_IF" -m connmark --mark "$mark" -j MARK --set-xmark "$mark"
  # собственные пакеты VPS2 по этим соединениям (ICMP Time Exceeded для traceroute, ответы на ping
  # публичного IP через Канал) — тоже в Канал, иначе они уходят в eth0 и теряются
  ipt "$op" iptables mangle OUTPUT -m connmark --mark "$mark" -j MARK --set-xmark "$mark"
  ipt "$op" iptables nat    POSTROUTING -o "$WAN_IF" -m connmark --mark "$mark" -j MASQUERADE
  ipt "$op" iptables filter FORWARD -i "$OUTWAY_IF" -o "$WAN_IF" -j ACCEPT
  ipt "$op" iptables filter FORWARD -i "$WAN_IF" -o "$OUTWAY_IF" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
  ipt "$op" iptables mangle FORWARD -o "$OUTWAY_IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
  if [ -n "$OUTWAY_PORT" ]; then ipt "$op" "$IPT_IN" filter INPUT -p udp --dport "$OUTWAY_PORT" -j ACCEPT; fi
}
rules_old_del() {  # правила старой установки с маской 0xffff0000 совпали бы с метками остальных интерфейсов
  if [ "$OUTWAY_NUM" -eq 0 ]; then rules del "$OLD_MARK"; fi
  return 0
}
route_del() {  # только свой приоритет и своя таблица
  while ip -4 rule del pref "$PREF" lookup "$TBL" 2>/dev/null; do :; done
  ip -4 route flush table "$TBL" 2>/dev/null || true
}
case $ACT in
  channel-up)
    sysctl -qw net.ipv4.ip_forward=1
    rpf_relax "$OUTWAY_IF" || warn "не удалось выключить rp_filter на $OUTWAY_IF — трафик клиентов будет отбрасываться"
    rules_old_del; rules del "$MARK"; rules add "$MARK"
    route_del
    ip -4 route replace default dev "$OUTWAY_IF" table "$TBL"
    ip -4 rule add pref "$PREF" fwmark "$MARK" lookup "$TBL" ;;
  channel-down) rules_old_del; rules del "$MARK"; route_del ;;
esac
exit 0
HOOKS
}
src_gate_add() {
  cat <<'GADD'
#!/bin/bash
# DoubleAWG: добавить входной интерфейс клиентов (VPS1).
#   dawg-gate-add.sh                 — интерактивно
#   dawg-gate-add.sh --awg 2 --mode listen --port 40002 --split yes --yes
# Параметры: --awg 1|1.5|2|3|3.1  --mode listen|connect  --net A.B.C.D/N  --port N  --num N
#            --dns "..."  --split yes|no  --i1 yes|no  --yes (без вопросов, значения по умолчанию)
#            --level 1|2|3 (eco|balanced|strong: экономный, сбалансированный, усиленный)  --enc yes|no (шифрование заголовков, AWG 3/3.1)
#   listen  — клиенты подключаются к серверу (у клиента Endpoint сервера)
#   connect — сервер подключается к клиентам (у клиента ListenPort, у сервера Endpoint клиента)
#   --net   — подсеть клиентов (/8../30), не пересекающаяся с другими; адрес сервера — первый в подсети.
#   --mtu   — MTU интерфейса и его клиентов (по умолчанию 1280 — надежно и для мобильных сетей).
# Имя интерфейса: <префикс><номер>.
# Приватный ключ можно передать в переменной GATE_PRIV, иначе генерируется (awg genkey).
set -Eeuo pipefail
. "${DAWG_DIR:-/etc/amnezia/amneziawg}/dawg-lib.sh"
need_root; need_role entry

AWGV=""; MODE=""; PORT=""; NUM=""; DNS=""; SPLIT=""; USE_I1=""; LEVEL=""; ENC=""; NET=""; MTU=""; YES=no
while [ $# -gt 0 ]; do
  case $1 in
    --awg)   AWGV=${2-};   shift 2 ;;
    --net)   NET=${2-};    shift 2 ;;
    --mtu)   MTU=${2-};    shift 2 ;;
    --mode)  MODE=${2-};   shift 2 ;;
    --port)  PORT=${2-};   shift 2 ;;
    --num)   NUM=${2-};    shift 2 ;;
    --dns)   DNS=${2-};    shift 2 ;;
    --split) SPLIT=${2-};  shift 2 ;;
    --i1)    USE_I1=${2-}; shift 2 ;;
    --level) LEVEL=${2-};  shift 2 ;;
    --enc)   ENC=${2-};    shift 2 ;;
    --yes|-y) YES=yes; shift ;;
    -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
    *) die "неизвестный параметр: $1 (см. --help)" ;;
  esac
done

used_nums=" "; used_ports=" "; used_nets=""
for g in $(gates_all); do
  used_nums+="$(. "$D/dawg-gates/$g.env"; echo "$GATE_NUM") "
  used_ports+="$(. "$D/dawg-gates/$g.env"; echo "$GATE_PORT") "
  used_nets+="$(. "$D/dawg-gates/$g.env"; echo "$GATE_NET") "
done
# подсети, уже известные системе (интерфейсы, маршруты), — чтобы не пересечься
sys_nets=$(ip -4 route show table main 2>/dev/null | awk '$1 != "default" { for (i = 1; i <= NF; i++) if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/) { n = $i; if (n !~ /\//) n = n "/32"; print n; break } }' | tr '\n' ' ' || true)
if [ -z "$NUM" ]; then
  for i in $(seq 1 254); do [[ $used_nums == *" $i "* ]] || { NUM=$i; break; }; done
fi
{ [[ $NUM =~ ^[0-9]+$ ]] && [ "$NUM" -ge 1 ] && [ "$NUM" -le 254 ]; } || die "номер интерфейса: 1..254"
[[ $used_nums != *" $NUM "* ]] || die "номер $NUM уже занят"
NAME="${GATE_PREFIX}${NUM}"
valid_ifname "$NAME" || die "недопустимое имя интерфейса: $NAME"
[ "$NAME" != "$INWAY_IF" ] || die "имя $NAME совпадает с интерфейсом Канала"
! link_exists "$NAME" || die "интерфейс $NAME уже существует"
[ ! -e "$D/$NAME.conf" ] || die "уже есть $D/$NAME.conf"

rand_port() {
  local p
  while :; do
    p=$(rnd 20000 60999)
    port_busy "$p" || [[ $used_ports == *" $p "* ]] || { echo "$p"; return 0; }
  done
}
opt() {  # opt VAR "вопрос" ПО_УМОЛЧАНИЮ — спросить, если значение не задано параметром
  local __v=$1
  [ -n "${!__v}" ] && return 0
  if [ "$YES" = yes ]; then printf -v "$__v" '%s' "$3"; else ask "$__v" "$2" "$3"; fi
}
default_net() {  # первая свободная 10.8.X.0/24, начиная с номера интерфейса
  local x n
  for (( x = NUM; x < NUM + 254; x++ )); do
    n="10.8.$(( (x - 1) % 254 + 1 )).0/24"
    net_conflict "$n" "$used_nets $sys_nets" >/dev/null || { echo "$n"; return 0; }
  done
  echo "10.8.$NUM.0/24"
}
[ "$YES" = yes ] || log "Новый входной интерфейс: $NAME"
opt NET    "  Подсеть клиентов (A.B.C.D/N)" "$(default_net)"
cidr_parse "$NET" 8 30 || die "подсеть '$NET': ожидается A.B.C.D/N, N от 8 до 30"
if [ "$C_STR" != "$NET" ]; then warn "подсеть $NET приведена к $C_STR"; NET=$C_STR; fi
GIP=$(int2ip $(( C_NET + 1 ))); NLEN=$C_LEN
if c=$(net_conflict "$NET" "$used_nets"); then die "подсеть $NET пересекается с подсетью другого входного интерфейса ($c)"; fi
if c=$(net_conflict "$NET" "$sys_nets"); then die "подсеть $NET пересекается с маршрутом на сервере ($c)"; fi
opt AWGV   "  Версия AmneziaWG (1, 1.5, 2, 3, 3.1)" "$CHANNEL_AWG"
awg_ver_ok "$AWGV" || die "версия AWG: 1, 1.5, 2, 3 или 3.1"
opt MODE   "  Режим: 1 — клиенты подключаются к серверу (listen); 2 — сервер подключается к клиентам (connect)" 1
case $MODE in 1|listen) MODE=listen ;; 2|connect) MODE=connect ;; *) die "режим: 1 (listen) или 2 (connect)" ;; esac
opt PORT   "  UDP-порт интерфейса" "$(rand_port)"
{ [[ $PORT =~ ^[0-9]+$ ]] && [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ]; } || die "некорректный порт: $PORT"
! port_busy "$PORT" || die "порт $PORT/udp уже занят"
[[ $used_ports != *" $PORT "* ]] || die "порт $PORT уже у другого входного интерфейса"
opt DNS    "  DNS для клиентов" "$DEFAULT_DNS"
opt SPLIT  "  Split: российские IP напрямую, остальное в Канал (yes/no)" yes
case ${SPLIT,,} in yes|y|д|да) SPLIT=yes ;; no|n|н|нет) SPLIT=no ;; *) die "split: yes или no" ;; esac
opt USE_I1 "  I1 — имитация QUIC Initial перед рукопожатием (yes/no)" "$DEFAULT_I1"
USE_I1=$(obf_yn "$USE_I1")
opt LEVEL  "  Уровень обфускации: 1 — экономный, 2 — сбалансированный, 3 — усиленный" "$(case ${DEFAULT_LEVEL:-balanced} in eco) echo 1 ;; strong) echo 3 ;; *) echo 2 ;; esac)"
LEVEL=$(obf_level_norm "$LEVEL") || die "уровень: 1 (eco), 2 (balanced) или 3 (strong)"
case $AWGV in
  3|3.1) opt ENC "  Шифрование заголовков (yes/no)" "${DEFAULT_ENC:-no}"; ENC=$(obf_yn "$ENC") ;;
  *) ENC=no ;;
esac

gen_obf "$AWGV" "$USE_I1" "$LEVEL" "$ENC"
MTU=${MTU:-1280}
{ [[ $MTU =~ ^[0-9]+$ ]] && [ "$MTU" -ge 1280 ]; } || die "MTU: число не меньше 1280"
if [ "$MTU" -gt "$INWAY_MTU" ]; then warn "MTU $MTU больше MTU Канала ($INWAY_MTU) — уменьшено до $INWAY_MTU"; MTU=$INWAY_MTU; fi
PRIV=${GATE_PRIV:-$(awg genkey)}
[[ $PRIV =~ ^[A-Za-z0-9+/]{43}=$ ]] || die "некорректный приватный ключ"
if [ "$MODE" = listen ]; then MT="listen: клиенты подключаются к ${PUB4}:${PORT}"; else MT="connect: сервер подключается к клиентам"; fi
if [ "$SPLIT" = yes ]; then c=""; else c="#"; fi

umask 077
install -d -m 700 "$D/dawg-gates" "$D/clients"
{
  echo "# DoubleAWG / AmneziaWG $AWGV — входной интерфейс $NAME ($MT)"
  echo "[Interface]"
  echo "PrivateKey = $PRIV"
  echo "Address = $GIP/$NLEN"
  echo "ListenPort = $PORT"
  echo "MTU = $MTU"
  obf_lines
  echo "PostUp = $D/dawg-entry.sh gate-up $NAME"
  echo "PostDown = $D/dawg-entry.sh gate-down $NAME"
  echo "#"
  echo "# ── Split ───────────────────────────────────────────────────────────────────"
  echo "# Трафик к российским IP — напрямую с этого VPS, остальное — в Канал."
  echo "# Включить/выключить: раскомментировать/закомментировать ДВЕ строки ниже, затем"
  echo "#   systemctl restart awg-quick@$NAME"
  echo "# Без перезапуска: $D/dawg-entry.sh split-up|split-down|split-status $NAME"
  echo "${c}PostUp = $D/dawg-entry.sh split-up $NAME"
  echo "${c}PostDown = $D/dawg-entry.sh split-down $NAME"
  echo "#"
  echo "# Клиенты: $D/dawg-client-add.sh $NAME <имя>   |   $D/dawg-client-del.sh $NAME <имя>"
} > "$D/$NAME.conf"
printf '%s=%q\n' GATE_NAME "$NAME" GATE_NUM "$NUM" GATE_AWG "$AWGV" GATE_MODE "$MODE" GATE_PORT "$PORT" \
  GATE_NET "$NET" GATE_IP "$GIP" GATE_MTU "$MTU" GATE_DNS "$DNS" \
  GATE_LEVEL "$LEVEL" GATE_ENC "$ENC" GATE_I1 "$USE_I1" > "$D/dawg-gates/$NAME.env"

if ! awg_check_conf "$D/$NAME.conf"; then
  mv -f "$D/$NAME.conf" "$D/$NAME.conf.rejected"; rm -f "$D/dawg-gates/$NAME.env"
  die "AmneziaWG на сервере не принял конфиг версии $AWGV (сохранен как $D/$NAME.conf.rejected)"
fi
ufw_dawg_add "DoubleAWG $NAME " \
  "allow $PORT/udp comment 'DoubleAWG $NAME port'" \
  "route allow in on $NAME out on $INWAY_IF comment 'DoubleAWG $NAME channel'" \
  "route allow in on $NAME out on $WAN_IF comment 'DoubleAWG $NAME split'"
systemctl enable -q "awg-quick@$NAME"
if ! systemctl restart "awg-quick@$NAME"; then
  journalctl -u "awg-quick@$NAME" -n 30 --no-pager || true
  die "не удалось поднять $NAME"
fi
log "Входной интерфейс $NAME: AWG $AWGV, $MODE, порт $PORT/udp, сеть $NET, split=$SPLIT"
log "Добавить клиента: $D/dawg-client-add.sh $NAME <имя>"
GADD
}

src_gate_del() {
  cat <<'GDEL'
#!/bin/bash
# DoubleAWG: удалить входной интерфейс клиентов вместе с его клиентами (VPS1).
#   dawg-gate-del.sh <интерфейс> [--yes]
set -Eeuo pipefail
. "${DAWG_DIR:-/etc/amnezia/amneziawg}/dawg-lib.sh"
need_root; need_role entry
G=${1-}; YES=${2-}
if [ -z "$G" ]; then sed -n '2,3p' "$0"; echo "Входные интерфейсы: $(gates_all | tr '\n' ' ')"; exit 1; fi
[ -f "$D/dawg-gates/$G.env" ] || die "нет входного интерфейса $G (есть: $(gates_all | tr '\n' ' '))"
n=$(grep -c '^# client: ' "$D/$G.conf" 2>/dev/null || true)
if [ "$YES" != --yes ]; then confirm "Удалить входной интерфейс $G и его клиентов (${n:-0})?" N || exit 0; fi
systemctl disable --now "awg-quick@$G" 2>/dev/null || true
if link_exists "$G"; then awg-quick down "$G" 2>/dev/null || ip link del "$G" 2>/dev/null || true; fi
"$D/dawg-entry.sh" gate-down "$G" 2>/dev/null || true   # на случай, если PostDown не отработал
ufw_dawg_del "DoubleAWG $G "
rm -f "$D/$G.conf" "$D/$G.conf".bak-* "$D/$G.conf.rejected" "/run/dawg-split.$G"
rm -rf "${D:?}/clients/$G"
rm -f "$D/dawg-gates/$G.env"
systemctl reset-failed "awg-quick@$G" 2>/dev/null || true
log "Входной интерфейс $G удален"
GDEL
}

src_obf_regen() {
  cat <<'OREG'
#!/bin/bash
# DoubleAWG: перегенерировать параметры обфускации входного интерфейса (VPS1) и всех его клиентов.
#   dawg-obf-regen.sh <интерфейс> [--level 1|2|3] [--enc yes|no] [--i1 yes|no] [--yes]
#   --level — уровень: 1 экономный (eco), 2 сбалансированный (balanced), 3 усиленный (strong)
#   --enc   — шифрование заголовков (HeaderProtectionKey), только для AWG 3 и 3.1
#   Не указанные параметры берутся из текущих настроек интерфейса (dawg-gates/<интерфейс>.env).
# Конфиги клиентов в clients/<интерфейс>/*.conf обновляются — их нужно выдать клиентам заново
# (старые конфиги перестанут работать). Ключи, адреса, Endpoint и список клиентов не меняются.
set -Eeuo pipefail
. "${DAWG_DIR:-/etc/amnezia/amneziawg}/dawg-lib.sh"
need_root; need_role entry
if [ $# -lt 1 ]; then sed -n '2,9p' "$0"; echo "Входные интерфейсы: $(gates_all | tr '\n' ' ')"; exit 1; fi
G=$1; shift
LEVEL=""; ENC=""; USE_I1=""; YES=no
while [ $# -gt 0 ]; do
  case $1 in
    --level) LEVEL=${2-}; shift 2 ;;
    --enc)   ENC=${2-};   shift 2 ;;
    --i1)    USE_I1=${2-}; shift 2 ;;
    --yes|-y) YES=yes; shift ;;
    *) die "неизвестный параметр: $1" ;;
  esac
done
[ -f "$D/dawg-gates/$G.env" ] || die "нет входного интерфейса $G (есть: $(gates_all | tr '\n' ' '))"
CONF="$D/$G.conf"
[ -f "$CONF" ] || die "нет конфига $CONF"
GATE_LEVEL=""; GATE_ENC=""; GATE_I1=""
. "$D/dawg-gates/$G.env"
[ -n "$LEVEL" ] || LEVEL=${GATE_LEVEL:-${DEFAULT_LEVEL:-balanced}}
[ -n "$ENC" ] || ENC=${GATE_ENC:-${DEFAULT_ENC:-no}}
[ -n "$USE_I1" ] || USE_I1=${GATE_I1:-${DEFAULT_I1:-yes}}
LEVEL=$(obf_level_norm "$LEVEL") || die "уровень: 1 (eco), 2 (balanced) или 3 (strong)"
ENC=$(obf_yn "$ENC"); USE_I1=$(obf_yn "$USE_I1")
case $GATE_AWG in 3|3.1) ;; *) if [ "$ENC" = yes ]; then warn "шифрование заголовков есть только в AWG 3/3.1 (у $G версия $GATE_AWG) — отключено"; fi; ENC=no ;; esac
if [ "$YES" != yes ]; then
  confirm "Перегенерировать обфускацию $G (AWG $GATE_AWG, уровень $LEVEL, шифрование заголовков $ENC)? Все клиенты потеряют связь до замены конфигов" N || exit 1
fi

gen_obf "$GATE_AWG" "$USE_I1" "$LEVEL" "$ENC"
NEW=$(obf_lines)

# Заменяет блок параметров обфускации в файле: первая obf-строка -> новый блок, остальные удаляются.
regen_file() {
  NEW="$NEW" awk -v keys="^($OBF_KEYS)[ \t]*=" '
    $0 ~ keys { if (!done) { print ENVIRON["NEW"]; done = 1 } ; next }
    { print }
    END { exit done ? 0 : 3 }' "$1"
}

umask 077
TD=$(mktemp -d); TMP="$TD/rgn.conf"; trap 'rm -rf "$TD"' EXIT   # короткое имя: awg-quick берет из него имя интерфейса
regen_file "$CONF" > "$TMP" || die "в $CONF не найдены параметры обфускации"
awg_check_conf "$TMP" || die "AmneziaWG на сервере не принял новые параметры (версия $GATE_AWG, уровень $LEVEL); конфиг не изменен"

STAMP=$(date +%s)
cp -a "$CONF" "$CONF.bak-$STAMP"
cat "$TMP" > "$CONF"
n=0
for f in "$D/clients/$G"/*.conf; do
  [ -f "$f" ] || continue
  regen_file "$f" > "$TMP" || { warn "в $f нет параметров обфускации — пропущен"; continue; }
  cp -a "$f" "$f.bak-$STAMP"
  cat "$TMP" > "$f"
  n=$(( n + 1 ))
done
sed -i -E '/^GATE_(LEVEL|ENC|I1)=/d' "$D/dawg-gates/$G.env"
printf '%s=%q\n' GATE_LEVEL "$LEVEL" GATE_ENC "$ENC" GATE_I1 "$USE_I1" >> "$D/dawg-gates/$G.env"

if link_exists "$G"; then
  systemctl restart "awg-quick@$G" || warn "не удалось перезапустить awg-quick@$G"
fi
log "Обфускация $G обновлена: AWG $GATE_AWG, уровень $LEVEL, шифрование заголовков $ENC; клиентских конфигов: $n"
log "Выдайте клиентам новые конфиги из $D/clients/$G/ (резервные копии старых: *.bak-$STAMP)"
OREG
}

src_client_add() {
  cat <<'CADD'
#!/bin/bash
# DoubleAWG: добавить клиента входного интерфейса (VPS1).
#   dawg-client-add.sh <интерфейс> <имя клиента> [--endpoint host:port] [--dns "..."] [--quiet]
#   --endpoint — для интерфейса в режиме connect: адрес и порт, на которых слушает клиент.
# Конфиг клиента сохраняется в /etc/amnezia/amneziawg/clients/<интерфейс>/<имя>.conf и выводится на экран.
# Ключи можно передать в CLIENT_PRIV / CLIENT_PSK, иначе генерируются (awg).
set -Eeuo pipefail
. "${DAWG_DIR:-/etc/amnezia/amneziawg}/dawg-lib.sh"
need_root; need_role entry
if [ $# -lt 2 ]; then sed -n '2,6p' "$0"; echo "Входные интерфейсы: $(gates_all | tr '\n' ' ')"; exit 1; fi
G=$1; CN=$2; shift 2
EP=""; DNS=""; QUIET=no
while [ $# -gt 0 ]; do
  case $1 in
    --endpoint) EP=${2-}; shift 2 ;;
    --dns) DNS=${2-}; shift 2 ;;
    --quiet) QUIET=yes; shift ;;
    *) die "неизвестный параметр: $1" ;;
  esac
done
[ -f "$D/dawg-gates/$G.env" ] || die "нет входного интерфейса $G (есть: $(gates_all | tr '\n' ' '))"
. "$D/dawg-gates/$G.env"
CONF="$D/$G.conf"
[[ $CN =~ ^[A-Za-z0-9_.-]{1,32}$ ]] || die "имя клиента: латиница, цифры, _ . - (до 32 символов)"
! grep -qxF "# client: $CN" "$CONF" || die "клиент $CN уже есть на $G"
CLPORT=""
if [ "$GATE_MODE" = connect ]; then
  [ -n "$EP" ] || ask EP "Адрес клиента host:port (сервер будет подключаться к нему)" ""
  [[ $EP =~ ^.+:[0-9]{1,5}$ ]] || die "для режима connect нужен --endpoint host:port"
  CLPORT=${EP##*:}
fi
[ -n "$DNS" ] || DNS=$GATE_DNS

cidr_parse "$GATE_NET" || die "в $D/dawg-gates/$G.env некорректная подсеть: $GATE_NET"
used=" $(sed -n 's/^AllowedIPs[[:space:]]*=[[:space:]]*\([0-9.]*\)\/32.*/\1/p' "$CONF" | tr '\n' ' ') $GATE_IP "
CIP=""
for (( n = C_NET + 1; n < C_LAST; n++ )); do
  a=$(int2ip "$n")
  [[ $used == *" $a "* ]] || { CIP=$a; break; }
done
[ -n "$CIP" ] || die "в подсети $GATE_NET нет свободных адресов"

PRIV=${CLIENT_PRIV:-$(awg genkey)}
PUB=$(printf '%s' "$PRIV" | awg pubkey)
PSK=${CLIENT_PSK:-$(awg genpsk)}
GPUB=$(sed -n 's/^PrivateKey[[:space:]]*=[[:space:]]*//p' "$CONF" | head -n1 | awg pubkey)
OBF=$(grep -E "^($OBF_KEYS)[[:space:]]*=" "$CONF" || true)

umask 077
{
  echo
  echo "[Peer]"
  echo "# client: $CN"
  echo "PublicKey = $PUB"
  echo "PresharedKey = $PSK"
  echo "AllowedIPs = $CIP/32"
  # Endpoint и PersistentKeepalive — всегда в конфиге: активны в режиме connect, иначе закомментированы
  # (чтобы сменить направление: раскомментировать/закомментировать и systemctl restart awg-quick@$G)
  if [ "$GATE_MODE" = connect ]; then
    echo "Endpoint = $EP"
    echo "PersistentKeepalive = 25"
  else
    echo "#Endpoint = host:port клиента"
    echo "#PersistentKeepalive = 25"
  fi
} >> "$CONF"

install -d -m 700 "$D/clients/$G"
OUTF="$D/clients/$G/$CN.conf"
{
  if [ "$GATE_MODE" = listen ]; then
    echo "# DoubleAWG / AmneziaWG $GATE_AWG — клиент '$CN' интерфейса $G (подключается к ${PUB4}:${GATE_PORT})"
  else
    echo "# DoubleAWG / AmneziaWG $GATE_AWG — клиент '$CN' интерфейса $G (сервер подключается к клиенту на $EP)"
  fi
  echo "[Interface]"
  echo "PrivateKey = $PRIV"
  echo "Address = $CIP/32"
  echo "DNS = $DNS"
  echo "MTU = $GATE_MTU"
  if [ -n "$CLPORT" ]; then echo "ListenPort = $CLPORT"; fi
  echo "$OBF"
  echo
  echo "[Peer]"
  echo "PublicKey = $GPUB"
  echo "PresharedKey = $PSK"
  if [ "$GATE_MODE" = listen ]; then echo "Endpoint = ${PUB4}:${GATE_PORT}"; fi
  echo "AllowedIPs = 0.0.0.0/0, ::/0"
  if [ "$GATE_MODE" = listen ]; then echo "PersistentKeepalive = 25"; fi
} > "$OUTF"

if link_exists "$G"; then
  awg syncconf "$G" <(awg-quick strip "$G") || warn "не удалось применить на лету — выполните: systemctl restart awg-quick@$G"
fi
log "Клиент $CN добавлен на $G (адрес $CIP), конфиг: $OUTF"
if [ "$QUIET" != yes ]; then
  cat "$OUTF"
  if command -v qrencode >/dev/null 2>&1 && [ -t 1 ]; then qrencode -t ansiutf8 < "$OUTF" || true; fi
fi
CADD
}

src_client_qr() {
  cat <<'CQR'
#!/bin/bash
# DoubleAWG: напечатать QR-код конфига клиента псевдографикой (VPS1).
#   dawg-client-qr.sh <интерфейс> <имя клиента>   |   dawg-client-qr.sh --list [<интерфейс>]
# Берется /etc/amnezia/amneziawg/clients/<интерфейс>/<имя>.conf. Нужен qrencode (при отсутствии ставится через apt).
set -Eeuo pipefail
. "${DAWG_DIR:-/etc/amnezia/amneziawg}/dawg-lib.sh"
need_root; need_role entry
if [ "${1-}" = --list ]; then
  for g in ${2:-$(gates_all)}; do
    for f in "$D/clients/$g"/*.conf; do [ -f "$f" ] && echo "$g $(basename "$f" .conf)"; done
  done
  exit 0
fi
if [ $# -lt 2 ]; then sed -n '2,4p' "$0"; echo "Входные интерфейсы: $(gates_all | tr '\n' ' ')"; exit 1; fi
G=$1; CN=$2
[[ $G =~ ^[A-Za-z0-9_.-]+$ && $CN =~ ^[A-Za-z0-9_.-]{1,32}$ ]] || die "некорректное имя интерфейса или клиента"
F="$D/clients/$G/$CN.conf"
[ -f "$F" ] || die "нет конфига $F (клиенты: $D/dawg-client-qr.sh --list)"
if ! command -v qrencode >/dev/null 2>&1; then
  log "Установка qrencode"
  DEBIAN_FRONTEND=noninteractive apt-get -y -q install qrencode >/dev/null || die "не удалось установить qrencode"
fi
qrencode -t ansiutf8 -m 2 < "$F" || die "конфиг слишком велик для одного QR-кода — передайте файл $F"
log "QR-код клиента $CN ($G); сканируйте приложением AmneziaWG"
CQR
}

src_client_del() {
  cat <<'CDEL'
#!/bin/bash
# DoubleAWG: удалить клиента входного интерфейса (VPS1).
#   dawg-client-del.sh <интерфейс> <имя клиента>
set -Eeuo pipefail
. "${DAWG_DIR:-/etc/amnezia/amneziawg}/dawg-lib.sh"
need_root; need_role entry
if [ $# -lt 2 ]; then sed -n '2,3p' "$0"; exit 1; fi
G=$1; CN=$2
CONF="$D/$G.conf"
[ -f "$D/dawg-gates/$G.env" ] || die "нет входного интерфейса $G"
grep -qxF "# client: $CN" "$CONF" || die "на $G нет клиента $CN (есть: $(sed -n 's/^# client: //p' "$CONF" | tr '\n' ' '))"
umask 077
awk -v n="# client: $CN" '
  function flush() { if (!drop) printf "%s", buf; buf = ""; drop = 0 }
  /^\[(Peer|Interface)\]/ { flush() }
  { buf = buf $0 "\n"; if ($0 == n) drop = 1 }
  END { flush() }' "$CONF" > "$CONF.tmp"
mv -f "$CONF.tmp" "$CONF"
if link_exists "$G"; then awg syncconf "$G" <(awg-quick strip "$G") || warn "выполните: systemctl restart awg-quick@$G"; fi
rm -f "$D/clients/$G/$CN.conf"
log "Клиент $CN удален с $G"
CDEL
}

src_channel_del() {
  cat <<'CHDEL'
#!/bin/bash
# DoubleAWG: удалить Канал с этого узла.
#   VPS1: интерфейс Канала, все входные интерфейсы и клиентов, таймер списка RU.
#   VPS2: один outway-интерфейс (если указано имя) или все; без имени удаляются все.
# Правила iptables/ip rule снимаются, правила ufw с пометкой DoubleAWG удаляются.
#   dawg-channel-del.sh [<outway>] [--yes] [--purge]   (--purge — удалить и пакеты AmneziaWG, модуль, PPA)
# Общие файлы (скрипты, dawg.env, sysctl) и пакеты удаляются, только когда на VPS2 не остается
# ни одного outway-интерфейса. Параметр --keep-shared (для установщика) оставляет общие файлы всегда.
set -Eeuo pipefail
. "${DAWG_DIR:-/etc/amnezia/amneziawg}/dawg-lib.sh"
need_root
YES=no; PURGE=no; KEEP=no; NAME=""
for a in "$@"; do
  case $a in
    --yes|-y) YES=yes ;;
    --purge) PURGE=yes ;;
    --keep-shared) KEEP=yes ;;
    -h|--help) sed -n '2,8p' "$0"; exit 0 ;;
    -*) die "неизвестный параметр: $a" ;;
    *) [ -z "$NAME" ] || die "лишний параметр: $a"; NAME=$a ;;
  esac
done
[ -n "${DAWG_ROLE:-}" ] || die "не найден $D/dawg.env — DoubleAWG на этом узле не установлен"
outway_remove() {  # outway_remove ИМЯ — остановить и удалить один outway-интерфейс (конфиг, реестр, правила)
  local n=$1
  systemctl disable --now "awg-quick@$n" 2>/dev/null || true
  if link_exists "$n"; then awg-quick down "$n" 2>/dev/null || ip link del "$n" 2>/dev/null || true; fi
  "$D/dawg-exit.sh" channel-down "$n" 2>/dev/null || true   # на случай, когда PostDown не отработал
  ufw_dawg_del "DoubleAWG $n "
  rm -f "$D/$n.conf" "$D/$n.conf".bak-* "$D/outway.d/$n.env" "$D/outway.d/$n.env".bak-*
  systemctl reset-failed "awg-quick@$n" 2>/dev/null || true
}
if [ "$DAWG_ROLE" = entry ]; then
  [ -z "$NAME" ] || die "имя интерфейса принимает только скрипт выходного узла (VPS2)"
  what="Канал ($INWAY_IF) и входные интерфейсы: $(gates_all | tr '\n' ' ')"
else
  ALL=$(outway_list | tr '\n' ' ')
  if [ -n "$NAME" ]; then
    case " $ALL " in *" $NAME "*) ;; *) die "outway-интерфейс '$NAME' не найден (есть: ${ALL:-нет})" ;; esac
    SEL=$NAME
  else
    SEL=${ALL% }
  fi
  what="outway-интерфейсы: ${SEL:-нет}"
fi
if [ "$YES" != yes ]; then confirm "Удалить с этого узла: $what?" N || exit 0; fi

if [ "$DAWG_ROLE" = entry ]; then
  for g in $(gates_all); do "$D/dawg-gate-del.sh" "$g" --yes || warn "не удалось удалить $g"; done
  systemctl disable --now "awg-quick@$INWAY_IF" 2>/dev/null || true
  if link_exists "$INWAY_IF"; then awg-quick down "$INWAY_IF" 2>/dev/null || ip link del "$INWAY_IF" 2>/dev/null || true; fi
  "$D/dawg-entry.sh" channel-down 2>/dev/null || true
  systemctl disable --now dawg-ru-update.timer 2>/dev/null || true
  rm -f /etc/systemd/system/dawg-ru-update.service /etc/systemd/system/dawg-ru-update.timer
  systemctl daemon-reload
  rm -f "$D/$INWAY_IF.conf" "$D/$INWAY_IF.conf".bak-* "$D"/dawg-ru*.txt /run/dawg-split.*
  rm -rf "${D:?}/dawg-gates" "${D:?}/clients"
  systemctl reset-failed "awg-quick@$INWAY_IF" 2>/dev/null || true
else
  for n in $SEL; do
    log "Удаление outway-интерфейса $n"
    outway_remove "$n"
  done
  REST=$(outway_list | tr '\n' ' ')
  if [ -n "${REST// /}" ]; then
    log "На узле остаются outway-интерфейсы: $REST— общие файлы DoubleAWG сохранены"
    [ "$PURGE" != yes ] || warn "--purge пропущен: пакеты AmneziaWG нужны оставшимся интерфейсам"
    exit 0
  fi
  rmdir "$D/outway.d" 2>/dev/null || rm -rf "${D:?}/outway.d"
fi
if [ "$KEEP" = yes ]; then log "Интерфейс удален, общие файлы DoubleAWG сохранены (--keep-shared)"; exit 0; fi
rm -f /etc/sysctl.d/99-doubleawg.conf
sysctl -qw "net.ipv4.conf.all.rp_filter=$(cat /proc/sys/net/ipv4/conf/default/rp_filter 2>/dev/null || echo 2)" || true
ufw_dawg_del "DoubleAWG"
rm -f "$D"/dawg-*.sh "$D"/dawg-*.sh.bak-* "$D/dawg.env" "$D/dawg.env".bak-*
if [ "$PURGE" = yes ]; then
  log "Удаление пакетов AmneziaWG"
  modprobe -r amneziawg 2>/dev/null || warn "модуль занят другими интерфейсами — выгрузится после перезагрузки"
  apt-get -y -q purge amneziawg amneziawg-tools || true
  add-apt-repository -y --remove ppa:amnezia/ppa || true
fi
log "DoubleAWG удален с узла. net.ipv4.ip_forward остается включенным до перезагрузки."
CHDEL
}
# ═════════════════════════ установочные части для узлов ═════════════════════════
emit_head() {
  cat <<'HEAD'
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive LC_ALL=C
D=/etc/amnezia/amneziawg
H=$(hostname)
log()  { printf '\033[1;36m[%s]\033[0m %s\n' "$H" "$*"; }
warn() { printf '\033[1;33m[%s] !\033[0m %s\n' "$H" "$*"; }
die()  { printf '\033[1;31m[%s] ОШИБКА:\033[0m %s\n' "$H" "$*" >&2; exit 1; }
need_reboot() { warn "$*"; warn "ТРЕБУЕТСЯ ПЕРЕЗАГРУЗКА"; exit 10; }   # код 10: локальный скрипт перезагрузит VPS
start_iface() {
  log "Запуск awg-quick@$1"
  systemctl daemon-reload
  systemctl enable -q "awg-quick@$1"
  if ! systemctl restart "awg-quick@$1"; then journalctl -u "awg-quick@$1" -n 40 --no-pager || true; die "не удалось поднять $1"; fi
}
APT="apt-get -y -q -o DPkg::Lock::Timeout=600"
. /etc/os-release
[ "${ID:-}" = ubuntu ] || die "ожидается Ubuntu, обнаружено: ${PRETTY_NAME:-?}"
HEAD
}

emit_stop_ifaces() {  # остановить уже существующие интерфейсы из $IFACES (имя занято чужим интерфейсом)
  cat <<'STOP'
for i in $IFACES; do
  if ip link show "$i" >/dev/null 2>&1; then
    log "Останавливаю существующий интерфейс $i"
    systemctl disable --now "awg-quick@$i" 2>/dev/null || true
    if ip link show "$i" >/dev/null 2>&1; then awg-quick down "$i" 2>/dev/null || ip link del "$i" 2>/dev/null || true; fi
  fi
done
STOP
}

emit_cleanup() {  # входной узел: предыдущая установка удаляется целиком (выходной узел — emit_exit_prepare)
  cat <<'CLEAN'
# ── предыдущие установки ──
if [ -f "$D/dawg.env" ] && [ -x "$D/dawg-channel-del.sh" ]; then
  log "Удаление предыдущей установки DoubleAWG"
  "$D/dawg-channel-del.sh" --yes || warn "предыдущая установка удалена не полностью"
fi
CLEAN
  emit_stop_ifaces
}

emit_exit_prepare() {  # выходной узел: перенос старой установки в реестр, замена/добавление интерфейса
  cat <<'PREP'
# ── выходной узел: имеющиеся outway-интерфейсы (чужие интерфейсы не трогаем) ──
install -d -m 700 "$D/outway.d"
# старая установка (один outway) хранила параметры интерфейса в dawg.env — переносим в реестр как интерфейс №0
MIGRATED=$( set +u
  if [ -f "$D/dawg.env" ]; then
    . "$D/dawg.env"
    if [ "${DAWG_ROLE:-}" = exit ] && [ -n "${OUTWAY_IF:-}" ] && [ -f "$D/$OUTWAY_IF.conf" ] && [ ! -e "$D/outway.d/$OUTWAY_IF.env" ]; then
      { echo "# DoubleAWG: outway-интерфейс (перенесено из dawg.env старой установки)"
        printf '%s=%q\n' OUTWAY_IF "$OUTWAY_IF" OUTWAY_NUM 0 OUTWAY_PORT "${OUTWAY_PORT:-}" \
          CHANNEL_AWG "${CHANNEL_AWG:-}" IPT_IN "${IPT_IN:-iptables}"
      } > "$D/outway.d/$OUTWAY_IF.env"
      chmod 600 "$D/outway.d/$OUTWAY_IF.env"
      echo "$OUTWAY_IF"
    fi
  fi )
if [ -n "$MIGRATED" ]; then
  log "Интерфейс $MIGRATED старой установки перенесен в реестр $D/outway.d (номер 0)"
  # правила старой установки (метка с маской 0xffff0000) пересекались бы с новыми интерфейсами — обновляем их
  if [ "$MIGRATED" != "$OUTWAY_IF" ] || [ "$EXIT_ACTION" != replace ]; then
    if ip link show "$MIGRATED" >/dev/null 2>&1; then "$D/dawg-exit.sh" channel-up "$MIGRATED" || warn "не удалось обновить правила $MIGRATED"; fi
  fi
fi
case $EXIT_ACTION in
  replace)
    if [ -e "$D/outway.d/$OUTWAY_IF.env" ]; then
      log "Замена outway-интерфейса $OUTWAY_IF: удаляю только его (остальные интерфейсы не затрагиваются)"
      "$D/dawg-channel-del.sh" "$OUTWAY_IF" --yes --keep-shared || warn "старый интерфейс $OUTWAY_IF удален не полностью"
    fi ;;
  add)
    if ip link show "$OUTWAY_IF" >/dev/null 2>&1 || [ -e "$D/outway.d/$OUTWAY_IF.env" ] || [ -e "$D/$OUTWAY_IF.conf" ]; then
      die "интерфейс $OUTWAY_IF уже существует на этом узле — выберите другое имя"
    fi ;;
esac
PREP
  emit_stop_ifaces
  cat <<'PREP'
if ss -Hlun 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$OUTWAY_PORT\$"; then
  die "UDP-порт $OUTWAY_PORT уже занят на этом узле — запустите установку заново и выберите другой порт"
fi
PREP
}

emit_install() {
  cat <<'INSTALL'
# ── установка AmneziaWG ──
log "Обновление списка пакетов"
$APT update
KREL=$(uname -r)
FLAVOUR=${KREL#*-*-}
PKGS="software-properties-common python3 python3-launchpadlib gnupg2 iptables curl dkms"
if apt-cache show "linux-headers-$FLAVOUR" >/dev/null 2>&1; then PKGS="$PKGS linux-headers-$FLAVOUR"; fi
KERNEL_SWITCH=0
if apt-cache show "linux-headers-$KREL" >/dev/null 2>&1; then
  PKGS="$PKGS linux-headers-$KREL"
else
  apt-cache show "linux-$FLAVOUR" >/dev/null 2>&1 \
    || die "для ядра $KREL нет linux-headers и мета-пакета linux-$FLAVOUR — ядро не из репозитория Ubuntu"
  warn "для работающего ядра $KREL нет linux-headers — ставлю актуальное ядро linux-$FLAVOUR"
  PKGS="$PKGS linux-$FLAVOUR"
  KERNEL_SWITCH=1
fi
log "Установка зависимостей"
# shellcheck disable=SC2086
$APT install $PKGS
if ! grep -rqs 'amnezia/ppa' /etc/apt/sources.list.d/; then
  log "Подключение PPA amnezia/ppa"
  add-apt-repository -y ppa:amnezia/ppa
fi
$APT update
log "Установка/обновление AmneziaWG (DKMS kernel module + tools)"
$APT install amneziawg amneziawg-tools
NEWEST=$(ls -1 /lib/modules | sort -V | tail -n1)
if [ "$KERNEL_SWITCH" = 1 ] || ! modinfo amneziawg >/dev/null 2>&1; then
  if [ "$NEWEST" != "$KREL" ] && modinfo -k "$NEWEST" amneziawg >/dev/null 2>&1; then
    need_reboot "модуль собран для ядра $NEWEST, а работает $KREL"
  fi
  die "модуль amneziawg не собран (см. 'dkms status' и /var/lib/dkms/amneziawg/*/build/make.log)"
fi
avail=$(modinfo -F version amneziawg 2>/dev/null || true)
loaded=$(cat /sys/module/amneziawg/version 2>/dev/null || true)
if [ -n "$loaded" ] && [ "$loaded" != "$avail" ]; then
  if [ -z "$(awg show interfaces 2>/dev/null)" ] && modprobe -r amneziawg 2>/dev/null; then
    log "Модуль обновлен в памяти: $loaded -> $avail"
  else
    need_reboot "в памяти старый модуль $loaded (установлен $avail), выгрузить его без перезагрузки нельзя"
  fi
fi
if ! modprobe amneziawg 2>/tmp/dawg-modprobe.err; then
  if grep -qiE 'key was rejected|required key not available|lockdown' /tmp/dawg-modprobe.err \
     || dmesg 2>/dev/null | tail -n 50 | grep -qiE 'lockdown|module verification failed'; then
    die "ядро отклонило неподписанный модуль (Secure Boot). Отключите Secure Boot в панели VPS или зарегистрируйте ключ DKMS через mokutil"
  fi
  die "не удалось загрузить модуль amneziawg: $(cat /tmp/dawg-modprobe.err)"
fi
if [ "$NEWEST" != "$KREL" ] && ! modinfo -k "$NEWEST" amneziawg >/dev/null 2>&1; then
  warn "установлено ядро $NEWEST, но модуль под него не собран — после перезагрузки VPN не поднимется (см. 'dkms status')"
fi
command -v awg-quick >/dev/null || die "не найден awg-quick (amneziawg-tools)"
log "AmneziaWG: модуль $(modinfo -F version amneziawg), $(awg --version 2>/dev/null | head -n1)"
INSTALL
}

emit_file() {  # emit_file УДАЛЕННЫЙ_ПУТЬ РЕЖИМ ЛОКАЛЬНЫЙ_ФАЙЛ
  local path=$1 mode=$2 src=$3
  printf 'install -d -m 700 %q\n' "$(dirname "$path")"
  printf 'if [ -f %q ]; then cp -a %q %q.bak-$(date +%%Y%%m%%d-%%H%%M%%S); fi\n' "$path" "$path" "$path"
  printf "cat > %q <<'__DAWG_EOF__'\n" "$path"
  cat "$src"
  printf '__DAWG_EOF__\nchmod %s %q\n' "$mode" "$path"
}

emit_after_files() {  # общее после записи файлов: lib, проверка конфига Канала, sysctl
  cat <<'AFTER'
. "$D/dawg-lib.sh"
CH_IF=${INWAY_IF:-${OUTWAY_IF:-}}
log "Проверка конфига Канала $CH_IF (AWG $CHANNEL_AWG)"
awg_check_conf "$D/$CH_IF.conf" || die "AmneziaWG на сервере не принял конфиг Канала версии $CHANNEL_AWG"
# rp_filter: all=0 (на интерфейсах Канала нет IPv4-адреса), остальные интерфейсы сохраняют свой уровень
rpf_protect
printf '%s\n' "# DoubleAWG: форвардинг; rp_filter выключается только на интерфейсах Канала (см. dawg-lib.sh rpf_relax)," \
  "# поэтому общий all = 0, а уровень проверки задается на каждом интерфейсе (default — для новых)" \
  "net.ipv4.ip_forward = 1" "net.ipv4.conf.all.rp_filter = 0" > /etc/sysctl.d/99-doubleawg.conf
sysctl -q -p /etc/sysctl.d/99-doubleawg.conf
AFTER
}

# ═════════════════════════ генерация локальных файлов ═════════════════════════
# measure_pmtu — измерить MTU пути VPS1 -> VPS2 (ping с запретом фрагментации, двоичный поиск) в PMTU.
# Размер пакета проверяется в обе стороны (echo-ответ той же длины). Если ICMP закрыт — PMTU пуст,
# и MTU Канала считается только по MTU внешних интерфейсов. Выбор у пользователя: «измерить и
# применить» или стандартный MTU. CHANNEL_PMTU=<число> в окружении задает значение
# вручную (без вопросов), CHANNEL_PMTU=no отключает измерение (без вопросов).
measure_pmtu() {
  local fam addr lo hi out
  PMTU=""
  case ${PMTU_ENV-} in
    no) return 0 ;;
    ''|*[!0-9]*) ;;
    *) PMTU=$PMTU_ENV; ok "MTU пути VPS1 -> VPS2 задан вручную: $PMTU"; return 0 ;;
  esac
  if [[ $TRANSPORT == 6 ]]; then
    fam=6; addr=${N_IP6[exit]}; lo=1280; hi=${N_MTU6[entry]}; (( hi <= N_MTU6[exit] )) || hi=${N_MTU6[exit]}
  else
    fam=4; addr=${N_PUB4[exit]}; lo=576;  hi=${N_MTU4[entry]}; (( hi <= N_MTU4[exit] )) || hi=${N_MTU4[exit]}
  fi
  confirm "Измерить MTU пути VPS1 -> VPS2 и применить к Каналу (ping с запретом фрагментации, до ~20 с)? Нет — стандартный MTU по интерфейсам" Y || return 0
  info "Измерение MTU пути VPS1 -> VPS2 ($addr, IPv$fam)..."
  out=$(ssh_cmd entry "bash -s -- $fam '$addr' $lo $hi" 2>/dev/null <<'PMTU' || true
fam=$1; addr=$2; lo=$3; hi=$4
if [ "$fam" = 6 ]; then hdr=48; else hdr=28; fi
probe() { ping -"$fam" -M do -s $(( $1 - hdr )) -c 2 -W 1 -q "$addr" >/dev/null 2>&1; }
if probe "$hi"; then echo "$hi"; exit 0; fi
probe "$lo" || exit 1
while [ $(( hi - lo )) -gt 1 ]; do
  mid=$(( (lo + hi) / 2 ))
  if probe "$mid"; then lo=$mid; else hi=$mid; fi
done
echo "$lo"
PMTU
)
  if [[ $out =~ ^[0-9]+$ ]]; then
    PMTU=$out
    ok "MTU пути VPS1 -> VPS2: $PMTU (MTU интерфейсов: $hi)"
  else
    warn "MTU пути измерить не удалось (ICMP закрыт?) — MTU Канала считается по MTU интерфейсов"
  fi
}

gen_all() {
  OUTWAY_PRIV=$(wg genkey); OUTWAY_PUB=$(pubkey "$OUTWAY_PRIV")
  INWAY_PRIV=$(wg genkey);  INWAY_PUB=$(pubkey "$INWAY_PRIV")
  PSK_CH=$(wg genpsk)
  local k i
  for k in OUTWAY_PRIV OUTWAY_PUB INWAY_PRIV INWAY_PUB PSK_CH; do is_key "${!k}" || die "wg сгенерировал некорректный ключ ($k)"; done
  for (( i = 1; i <= NG; i++ )); do
    G_PRIV[i]=$(wg genkey); G_PUB[i]=$(pubkey "${G_PRIV[i]}")
    C_PRIV[i]=$(wg genkey); C_PUB[i]=$(pubkey "${C_PRIV[i]}"); C_PSK[i]=$(wg genpsk)
    for k in "${G_PRIV[i]}" "${G_PUB[i]}" "${C_PRIV[i]}" "${C_PUB[i]}" "${C_PSK[i]}"; do is_key "$k" || die "wg сгенерировал некорректный ключ"; done
  done

  gen_obf "$CH_AWG" "$USE_I1" "$CH_LEVEL" "$CH_ENC"
  # у каждого Канала своя ULA /64; она не должна совпадать с ULA других outway-интерфейсов этого VPS2
  gen_ula "$(exit_outway_ulas "$EXIT_REPLACED")"
  OUTWAY_IP6="${ULA_NET}::1"; INWAY_IP6="${ULA_NET}::2"
  local m1 m2 s4; s4=$(obf_s4)
  if [[ $TRANSPORT == 6 ]]; then
    CH_ENDPOINT="[${N_IP6[exit]}]:${OUTWAY_PORT}"
    m1=${N_MTU6[entry]}; m2=${N_MTU6[exit]}; OVERHEAD=80
  else
    CH_ENDPOINT="${N_PUB4[exit]}:${OUTWAY_PORT}"
    m1=${N_MTU4[entry]}; m2=${N_MTU4[exit]}; OVERHEAD=60
  fi
  WAN_MTU=$(( m1 < m2 ? m1 : m2 ))
  if [[ -n ${PMTU-} ]] && (( PMTU < WAN_MTU )); then
    info "MTU пути ($PMTU) меньше MTU интерфейсов ($WAN_MTU) — используется $PMTU"
    WAN_MTU=$PMTU
  fi
  CH_MTU=$(( (WAN_MTU - OVERHEAD - s4) / 8 * 8 ))
  (( CH_MTU >= 1280 )) || warn "MTU Канала получился $CH_MTU (< 1280) — проверьте MTU внешних интерфейсов"
}

write_local_files() {
  local de="$OUT/servers/entry" dx="$OUT/servers/exit"
  mkdir -p "$de" "$dx/outway.d"

  # ── VPS2 ──
  {
    echo "# DoubleAWG / AmneziaWG $CH_AWG — выход из Канала (VPS2 ${TARGET[exit]}, outway №$OUTWAY_NUM)"
    echo "[Interface]"
    echo "PrivateKey = $OUTWAY_PRIV"
    echo "Address = ${OUTWAY_IP6}/64"
    echo "ListenPort = $OUTWAY_PORT"
    echo "MTU = $CH_MTU"
    echo "Table = off"
    obf_lines
    echo "PostUp = $AWG_DIR/dawg-exit.sh channel-up $OUTWAY_IF"
    echo "PostDown = $AWG_DIR/dawg-exit.sh channel-down $OUTWAY_IF"
    echo
    echo "[Peer]"
    echo "# $INWAY_IF @ VPS1 (${TARGET[entry]})"
    echo "PublicKey = $INWAY_PUB"
    echo "PresharedKey = $PSK_CH"
    echo "AllowedIPs = ${INWAY_IP6}/128, 0.0.0.0/0"
  } > "$dx/$OUTWAY_IF.conf"
  local ipt_in; [[ $TRANSPORT == 6 ]] && ipt_in=ip6tables || ipt_in=iptables
  {
    echo "# DoubleAWG: общие параметры выходного узла (deploy-doubleawg.sh v$SCRIPT_VERSION, $(date '+%F %T'))"
    echo "# Параметры каждого outway-интерфейса — в outway.d/<имя>.env"
    printf '%s=%q\n' DAWG_ROLE exit WAN_IF "${N_IF4[exit]}" IPT_IN "$ipt_in"
  } > "$dx/dawg.env"
  {
    echo "# DoubleAWG: outway-интерфейс $OUTWAY_IF (номер $OUTWAY_NUM: метка 0x$(printf '%08x' $(( 0x444e0000 + OUTWAY_NUM ))), таблица $(( 7100 + OUTWAY_NUM )), приоритет $(( 31000 + OUTWAY_NUM )))"
    printf '%s=%q\n' OUTWAY_IF "$OUTWAY_IF" OUTWAY_NUM "$OUTWAY_NUM" OUTWAY_PORT "$OUTWAY_PORT" \
      CHANNEL_AWG "$CH_AWG" IPT_IN "$ipt_in"
  } > "$dx/outway.d/$OUTWAY_IF.env"
  src_lib         > "$dx/dawg-lib.sh"
  src_exit_hooks  > "$dx/dawg-exit.sh"
  src_channel_del > "$dx/dawg-channel-del.sh"

  # ── VPS1 ──
  {
    echo "# DoubleAWG / AmneziaWG $CH_AWG — вход в Канал (VPS1 ${TARGET[entry]})"
    echo "[Interface]"
    echo "PrivateKey = $INWAY_PRIV"
    echo "Address = ${INWAY_IP6}/64"
    echo "MTU = $CH_MTU"
    echo "Table = off"
    obf_lines
    echo "PostUp = $AWG_DIR/dawg-entry.sh channel-up"
    echo "PostDown = $AWG_DIR/dawg-entry.sh channel-down"
    echo
    echo "[Peer]"
    echo "# $OUTWAY_IF @ VPS2 (${TARGET[exit]})"
    echo "PublicKey = $OUTWAY_PUB"
    echo "PresharedKey = $PSK_CH"
    echo "Endpoint = $CH_ENDPOINT"
    echo "AllowedIPs = 0.0.0.0/0, ${OUTWAY_IP6}/128"
    echo "PersistentKeepalive = 25"
  } > "$de/$INWAY_IF.conf"
  {
    echo "# DoubleAWG: параметры входного узла (deploy-doubleawg.sh v$SCRIPT_VERSION, $(date '+%F %T'))"
    printf '%s=%q\n' DAWG_ROLE entry INWAY_IF "$INWAY_IF" WAN_IF "${N_IF4[entry]}" PUB4 "${N_PUB4[entry]}" \
      CHANNEL_AWG "$CH_AWG" INWAY_MTU "$CH_MTU" GATE_PREFIX "$GATE_PREFIX" \
      RT_BASE "$RT_BASE" PEER6 "$OUTWAY_IP6" DEFAULT_DNS "$CLIENT_DNS" DEFAULT_I1 "$USE_I1" DEFAULT_LEVEL "$CH_LEVEL" DEFAULT_ENC "$CH_ENC"
  } > "$de/dawg.env"
  src_lib         > "$de/dawg-lib.sh"
  src_entry_hooks > "$de/dawg-entry.sh"
  src_gate_add    > "$de/dawg-gate-add.sh"
  src_gate_del    > "$de/dawg-gate-del.sh"
  src_obf_regen   > "$de/dawg-obf-regen.sh"
  src_client_add  > "$de/dawg-client-add.sh"
  src_client_del  > "$de/dawg-client-del.sh"
  src_client_qr   > "$de/dawg-client-qr.sh"
  src_channel_del > "$de/dawg-channel-del.sh"
  find "$de" "$dx" -type f -exec chmod 600 {} +
  chmod 700 "$de"/*.sh "$dx"/*.sh "$dx/outway.d"
}

build_bundles() {
  local i
  # ── VPS2 ──
  {
    echo '#!/bin/bash'
    printf 'IFACES=%q\nEXIT_ACTION=%q\nOUTWAY_IF=%q\nOUTWAY_NUM=%q\nOUTWAY_PORT=%q\nCHANNEL_AWG=%q\n' \
      "$OUTWAY_IF" "$EXIT_ACTION" "$OUTWAY_IF" "$OUTWAY_NUM" "$OUTWAY_PORT" "$CH_AWG"
    emit_head
    # общие файлы пишутся первыми: ими пользуется замена интерфейса (dawg-channel-del.sh <имя>) и работающие интерфейсы
    emit_file "$AWG_DIR/dawg-lib.sh"         700 "$OUT/servers/exit/dawg-lib.sh"
    emit_file "$AWG_DIR/dawg-exit.sh"        700 "$OUT/servers/exit/dawg-exit.sh"
    emit_file "$AWG_DIR/dawg-channel-del.sh" 700 "$OUT/servers/exit/dawg-channel-del.sh"
    emit_exit_prepare
    emit_install
    emit_file "$AWG_DIR/dawg.env"                  600 "$OUT/servers/exit/dawg.env"
    emit_file "$AWG_DIR/outway.d/$OUTWAY_IF.env"   600 "$OUT/servers/exit/outway.d/$OUTWAY_IF.env"
    emit_file "$AWG_DIR/$OUTWAY_IF.conf"           600 "$OUT/servers/exit/$OUTWAY_IF.conf"
    emit_after_files
    cat <<'X'
. "$D/outway.d/$OUTWAY_IF.env"   # IPT_IN этого интерфейса (в dawg.env — общее значение)
ufw_dawg_add "DoubleAWG $OUTWAY_IF " \
  "allow $OUTWAY_PORT/udp comment 'DoubleAWG $OUTWAY_IF port'" \
  "route allow in on $OUTWAY_IF out on $WAN_IF comment 'DoubleAWG $OUTWAY_IF internet'"
if [ "$IPT_IN" = ip6tables ] && command -v ufw >/dev/null 2>&1 && ! grep -qs '^IPV6=yes' /etc/default/ufw; then
  warn "в /etc/default/ufw IPV6 не yes — правило ufw для IPv6-транспорта не применится (поставьте IPV6=yes и ufw reload)"
fi
start_iface "$OUTWAY_IF"
awg show "$OUTWAY_IF" | sed 's/^/    /'
log "Выходной узел готов: $OUTWAY_IF (номер $OUTWAY_NUM, UDP-порт $OUTWAY_PORT); все outway: $(outway_list | tr '\n' ' ')"
X
  } > "$WORK/bundle-exit.sh"

  # ── VPS1 ──
  {
    echo '#!/bin/bash'
    local ifs="$INWAY_IF" confs=""
    for (( i = 1; i <= NG; i++ )); do ifs+=" ${GATE_PREFIX}$i"; confs+=" ${GATE_PREFIX}$i.conf"; done
    printf 'IFACES=%q\nRUNID=%q\nGATE_CONFS=%q\n' "$ifs" "$RUNID" "${confs# }"
    emit_head; emit_cleanup; emit_install
    local f
    for f in dawg-lib.sh dawg-entry.sh dawg-gate-add.sh dawg-gate-del.sh dawg-obf-regen.sh dawg-client-add.sh dawg-client-del.sh dawg-client-qr.sh dawg-channel-del.sh; do
      emit_file "$AWG_DIR/$f" 700 "$OUT/servers/entry/$f"
    done
    emit_file "$AWG_DIR/dawg.env"        600 "$OUT/servers/entry/dawg.env"
    emit_file "$AWG_DIR/$INWAY_IF.conf"  600 "$OUT/servers/entry/$INWAY_IF.conf"
    emit_after_files
    cat <<'X'
log "Split: файлы списков и таймер обновления"
if [ ! -e "$D/dawg-ru-extra.txt" ]; then
  printf '%s\n' "# Свои IPv4-подсети, которые идут НАПРЯМУЮ (как российские). Одна CIDR в строке." \
                "# После правки: $D/dawg-entry.sh split-update" > "$D/dawg-ru-extra.txt"
fi
if [ ! -e "$D/dawg-ru-exclude.txt" ]; then
  printf '%s\n' "# IPv4-подсети, которые всегда идут В КАНАЛ, даже если они российские. Одна CIDR в строке." \
                "# После правки: $D/dawg-entry.sh split-update" > "$D/dawg-ru-exclude.txt"
fi
chmod 600 "$D/dawg-ru-extra.txt" "$D/dawg-ru-exclude.txt"
cat > /etc/systemd/system/dawg-ru-update.service <<UNIT
[Unit]
Description=DoubleAWG: update list of Russian IPv4 networks for split routing
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=$D/dawg-entry.sh split-update
UNIT
cat > /etc/systemd/system/dawg-ru-update.timer <<'UNIT'
[Unit]
Description=DoubleAWG: weekly update of Russian IPv4 networks

[Timer]
OnCalendar=weekly
RandomizedDelaySec=6h
Persistent=true

[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable -q --now dawg-ru-update.timer
log "Загрузка списка российских подсетей"
"$D/dawg-entry.sh" split-update || warn "список не загрузился — повторите позже: $D/dawg-entry.sh split-update"

start_iface "$INWAY_IF"
log "Проверка Канала $INWAY_IF -> $PEER6"
ping -6 -c 3 -W 2 -I "$INWAY_IF" "$PEER6" >/dev/null 2>&1 || true
hs=0
for _ in $(seq 1 20); do
  hs=$(awg show "$INWAY_IF" latest-handshakes 2>/dev/null | awk '{print $2; exit}')
  [ "${hs:-0}" -gt 0 ] 2>/dev/null && break
  sleep 1
done
CH_OK=0
if [ "${hs:-0}" -gt 0 ] 2>/dev/null && ping -6 -c 3 -W 2 -I "$INWAY_IF" "$PEER6" >/dev/null 2>&1; then
  CH_OK=1; log "Канал работает (рукопожатие есть, ping6 $PEER6 проходит)"
else
  warn "Канал не поднялся: нет рукопожатия или ping6 не проходит"
fi
X
    for (( i = 1; i <= NG; i++ )); do
      printf 'log %q\n' "Входной интерфейс ${GATE_PREFIX}$i"
      printf 'GATE_PRIV=%q "$D/dawg-gate-add.sh" --num %q --awg %q --mode %q --net %q --port %q --split %q --i1 %q --level %q --enc %q --dns %q --yes\n' \
        "${G_PRIV[i]}" "$i" "${G_AWG[i]}" "${G_MODE[i]}" "${G_NET[i]}" "${G_PORT[i]}" "${G_SPLIT[i]}" "$USE_I1" \
        "${G_LEVEL[i]}" "${G_ENC[i]}" "$CLIENT_DNS"
      if [[ ${G_MODE[i]} == connect ]]; then
        printf 'CLIENT_PRIV=%q CLIENT_PSK=%q "$D/dawg-client-add.sh" %q %q --endpoint %q --quiet\n' \
          "${C_PRIV[i]}" "${C_PSK[i]}" "${GATE_PREFIX}$i" "${G_CLIENT[i]}" "${G_CEP[i]}"
      else
        printf 'CLIENT_PRIV=%q CLIENT_PSK=%q "$D/dawg-client-add.sh" %q %q --quiet\n' \
          "${C_PRIV[i]}" "${C_PSK[i]}" "${GATE_PREFIX}$i" "${G_CLIENT[i]}"
      fi
    done
    cat <<'X'
"$D/dawg-entry.sh" split-status | sed 's/^/    /' || true
awg show | sed 's/^/    /'
OUTTAR="/tmp/dawg-out-$RUNID.tar.gz"
# shellcheck disable=SC2086
( cd "$D" && tar -czf "$OUTTAR" clients $GATE_CONFS )
chmod 600 "$OUTTAR"
chown "${SUDO_USER:-$(id -un)}" "$OUTTAR" 2>/dev/null || true
log "Входной узел готов"
[ "$CH_OK" = 1 ] || exit 3
X
  } > "$WORK/bundle-entry.sh"
}

fetch_entry_files() {
  local tgz="$WORK/out.tgz" x="$WORK/x" i g f
  if ! ssh_cmd entry "cat '/tmp/dawg-out-$RUNID.tar.gz' && rm -f '/tmp/dawg-out-$RUNID.tar.gz'" > "$tgz"; then
    warn "Не удалось забрать конфиги с VPS1 — они остались на сервере в $AWG_DIR/clients/"
    return 0
  fi
  mkdir -p "$x"; tar -xzf "$tgz" -C "$x" || { warn "Архив с VPS1 поврежден"; return 0; }
  for (( i = 1; i <= NG; i++ )); do
    g="${GATE_PREFIX}$i"
    if [[ -f $x/$g.conf ]]; then install -m 600 "$x/$g.conf" "$OUT/servers/entry/$g.conf"; fi
    f="$x/clients/$g/${G_CLIENT[i]}.conf"
    if [[ -f $f ]]; then install -m 600 "$f" "$OUT/$g-${G_CLIENT[i]}.conf"; fi
  done
}

obf_from_conf() {  # строки обфускации из конфига
  grep -E '^(Jc|Jmin|Jmax|S[1-4]|H[1-4]|I[1-5]|HeaderProtectionKey|ContentPaddingAddition|RandomTrailers|DisableCookies|RekeyAfterTime|RekeyTimeout|RejectAfterTime|KeepaliveTimeout|MaxHandshakeAttempts)[[:space:]]*=' "$1" 2>/dev/null || true
}

write_result() {
  local f="$OUT/doubleawg-result.txt" tr i g gc cc
  if [[ $TRANSPORT == 6 ]]; then tr="IPv6"; else tr="IPv4"; fi
  {
    echo "######################################################################"
    echo "#  DoubleAWG на AmneziaWG — результат развертывания"
    echo "#  Дата: $(date '+%Y-%m-%d %H:%M:%S %z')   скрипт v$SCRIPT_VERSION"
    echo "#  ВНИМАНИЕ: файл содержит приватные ключи. Храните его в безопасном месте."
    echo "######################################################################"
    echo
    echo "=== СХЕМА ==="
    echo "Клиенты --IPv4--> VPS1 [${GATE_PREFIX}1..${GATE_PREFIX}$NG | $INWAY_IF] --$tr--> VPS2 [$OUTWAY_IF] --IPv4/NAT--> Интернет"
    echo
    echo "=== УЗЛЫ ==="
    echo "[VPS1 вход]  $(node_desc entry); $(nfo entry OS_NAME), ядро $(nfo entry KERNEL)"
    echo "[VPS1 вход]  WAN ${N_IF4[entry]} ${N_PUB4[entry]}; IPv6 ${N_IF6[entry]:-—} ${N_IP6[entry]:-—}"
    echo "[VPS2 выход] $(node_desc exit); $(nfo exit OS_NAME), ядро $(nfo exit KERNEL)"
    echo "[VPS2 выход] WAN ${N_IF4[exit]} ${N_PUB4[exit]}; IPv6 ${N_IF6[exit]:-—} ${N_IP6[exit]:-—}"
    case $EXIT_ACTION in
      new)     echo "[VPS2 выход] outway-интерфейс: $OUTWAY_IF (номер $OUTWAY_NUM, UDP-порт $OUTWAY_PORT) — новая установка" ;;
      replace) echo "[VPS2 выход] outway-интерфейс: $OUTWAY_IF (номер $OUTWAY_NUM, UDP-порт $OUTWAY_PORT) — ЗАМЕНЕН (старый удален)" ;;
      add)     echo "[VPS2 выход] outway-интерфейс: $OUTWAY_IF (номер $OUTWAY_NUM, UDP-порт $OUTWAY_PORT) — ДОБАВЛЕН к существующим" ;;
    esac
    if [[ -n $(nfo exit OUTWAYS) ]]; then
      echo "[VPS2 выход] outway-интерфейсы, найденные до установки (имя:номер:порт:ULA): $(nfo exit OUTWAYS)"
    fi
    echo
    echo "=== КАНАЛ (AmneziaWG $CH_AWG) ==="
    echo "[$OUTWAY_IF @ VPS2]  номер $OUTWAY_NUM, адрес ${OUTWAY_IP6}/64, UDP-порт $OUTWAY_PORT, MTU $CH_MTU"
    echo "[$INWAY_IF @ VPS1]   адрес ${INWAY_IP6}/64, Endpoint $CH_ENDPOINT, MTU $CH_MTU"
    echo "Транспорт между VPS: $tr; адреса внутри Канала: IPv6 ULA ${ULA_NET}::/64"
    echo "VPS2 не знает подсетей клиентов: соединения из Канала помечаются (CONNMARK $(printf '0x%08x' $(( 0x444e0000 + OUTWAY_NUM )))/0xffffffff), NAT и возврат — по метке"
    echo "(таблица маршрутизации $(( 7100 + OUTWAY_NUM )), приоритет ip rule $(( 31000 + OUTWAY_NUM )); у каждого outway-интерфейса свои метка, таблица и порт)."
    echo "[$OUTWAY_IF] PrivateKey   = $OUTWAY_PRIV"
    echo "[$OUTWAY_IF] PublicKey    = $OUTWAY_PUB"
    echo "[$INWAY_IF]  PrivateKey   = $INWAY_PRIV"
    echo "[$INWAY_IF]  PublicKey    = $INWAY_PUB"
    echo "[$INWAY_IF<->$OUTWAY_IF] PresharedKey = $PSK_CH"
    echo "--- Обфускация Канала (одинаковая на $INWAY_IF и $OUTWAY_IF) ---"
    obf_lines | sed "s/^/[obf $INWAY_IF\/$OUTWAY_IF] /"
    echo
    echo "=== ВХОДНЫЕ ИНТЕРФЕЙСЫ (VPS1) ==="
    for (( i = 1; i <= NG; i++ )); do
      g="${GATE_PREFIX}$i"; gc="$OUT/servers/entry/$g.conf"; cc="$OUT/$g-${G_CLIENT[i]}.conf"
      echo "--- $g: AmneziaWG ${G_AWG[i]}, режим ${G_MODE[i]}, UDP-порт ${G_PORT[i]}, сеть ${G_NET[i]}, MTU 1280, split ${G_SPLIT[i]} ---"
      if [[ ${G_MODE[i]} == listen ]]; then
        echo "    клиенты подключаются к ${N_PUB4[entry]}:${G_PORT[i]}"
      else
        echo "    сервер подключается к клиентам (у клиента ListenPort, у сервера Endpoint клиента)"
      fi
      echo "[$g] PrivateKey = ${G_PRIV[i]}"
      echo "[$g] PublicKey  = ${G_PUB[i]}"
      if [[ -f $gc ]]; then
        obf_from_conf "$gc" | sed "s/^/[obf $g] /"
      else
        echo "[obf $g] (конфиг не получен с сервера — см. $AWG_DIR/$g.conf на VPS1)"
      fi
      echo "[${G_CLIENT[i]}@$g] PrivateKey   = ${C_PRIV[i]}"
      echo "[${G_CLIENT[i]}@$g] PublicKey    = ${C_PUB[i]}"
      echo "[${G_CLIENT[i]}@$g] PresharedKey = ${C_PSK[i]}"
      if [[ ${G_MODE[i]} == connect ]]; then echo "[${G_CLIENT[i]}@$g] Endpoint клиента (сервер подключается) = ${G_CEP[i]}"; fi
      if [[ -f $cc ]]; then echo "[${G_CLIENT[i]}@$g] конфиг: $cc"; fi
    done
    echo
    echo "=== СКРИПТЫ НА СЕРВЕРАХ ($AWG_DIR, запуск через sudo) ==="
    echo "VPS1  dawg-gate-add.sh                         — добавить входной интерфейс (интерактивно или --help)"
    echo "VPS1  dawg-gate-del.sh <интерфейс>             — удалить входной интерфейс и его клиентов"
      echo "VPS1  dawg-obf-regen.sh <интерфейс> [--level 1|2|3] [--enc yes|no] — перегенерировать обфускацию интерфейса и его клиентов (клиентам выдать конфиги заново)"
    echo "VPS1  dawg-client-add.sh <интерфейс> <имя>     — добавить клиента (конфиг в clients/<интерфейс>/<имя>.conf)"
    echo "      (для режима connect: --endpoint host:port — где слушает клиент)"
    echo "VPS1  dawg-client-del.sh <интерфейс> <имя>     — удалить клиента"
    echo "VPS1  dawg-client-qr.sh <интерфейс> <имя>      — напечатать QR-код клиента (--list — список клиентов)"
    echo "VPS1  dawg-entry.sh split-up|split-down|split-status <интерфейс>, split-update"
    echo "VPS1  dawg-channel-del.sh [--purge]            — удалить Канал, все входные интерфейсы, таймер"
    echo "VPS2  dawg-channel-del.sh [<outway>] [--purge] — удалить один outway-интерфейс (без имени — все); пакеты — только когда не осталось ни одного"
    echo "VPS2  dawg-exit.sh channel-up|channel-down <outway> — правила интерфейса (вызывается из PostUp/PostDown его конфига)"
    echo "VPS2  состояние интерфейсов: $AWG_DIR/outway.d/<имя>.env (имя, номер, порт, версия AWG)"
    echo "      Ключи новых интерфейсов и клиентов генерирует сервер (awg genkey)."
    echo
    echo "=== SPLIT (VPS1) ==="
    echo "Трафик к российским IPv4 — напрямую через ${N_IF4[entry]} (${N_PUB4[entry]}), остальное — в Канал."
    echo "Включается отдельно для каждого входного интерфейса строками в его .conf:"
    echo "  PostUp = $AWG_DIR/dawg-entry.sh split-up <интерфейс>"
    echo "  PostDown = $AWG_DIR/dawg-entry.sh split-down <интерфейс>"
    echo "  и systemctl restart awg-quick@<интерфейс>"
    echo "Список RU: $AWG_DIR/dawg-ru.txt (таймер dawg-ru-update.timer раз в неделю)"
    echo "Свои напрямую: dawg-ru-extra.txt; всегда в Канал: dawg-ru-exclude.txt; затем split-update"
    echo
    echo "=== FIREWALL ==="
    echo "iptables — в PostUp/PostDown (dawg-entry.sh, dawg-exit.sh); ufw (если установлен) — правила с пометкой 'DoubleAWG <интерфейс>'."
    echo "Внешний firewall провайдера не настраивается: откройте UDP $OUTWAY_PORT на VPS2 и порты входных интерфейсов на VPS1."
    echo
    echo "=== ВЕРСИИ AmneziaWG ==="
    echo "1 — Jc/Jmin/Jmax, S1-S2, H1-H4 одиночными значениями; 1.5 — + I1; 2 — + S3-S4, H1-H4 диапазонами;"
    echo "3 — + HeaderProtectionKey, ContentPaddingAddition (S1-S4 >= 12, H1-H4 = 1..4); 3.1 — + RandomTrailers, DisableCookies."
    echo "Параметры обфускации (кроме Jc/Jmin/Jmax/I1) должны совпадать у сервера и клиента."
  } > "$f"
  chmod 600 "$f"
  RESULT_FILE=$f
}

# ═════════════════════════════════ основной сценарий ═════════════════════════════════
main() {
  printf '\n%sDoubleAWG на AmneziaWG (kernel-mode) — развертывание v%s%s\n\n' "$C_B" "$SCRIPT_VERSION" "$C_0" >&2
  check_local
  WORK=$(mktemp -d "${TMPDIR:-/tmp}/dawg.XXXXXX"); chmod 700 "$WORK"
  trap cleanup EXIT
  trap 'die "Прервано"' INT TERM
  umask 077

  # ── 1. Доступ по ssh ──
  # Вместо user@host можно указать local: узел это машина запуска (скрипт запущен на одном из двух VPS).
  local e x ep=22 xp=22
  ask e  "SSH входного VPS1 (user@host или local)"  "${ENTRY_SSH-}"
  [[ $e == local ]] || ask ep "  SSH-порт" "${ENTRY_SSH_PORT:-22}"
  ask x  "SSH выходного VPS2 (user@host или local)" "${EXIT_SSH-}"
  [[ $x == local ]] || ask xp "  SSH-порт" "${EXIT_SSH_PORT:-22}"
  [[ $e == local || $e =~ ^[^@[:space:]]+@[^@[:space:]]+$ ]] || die "Ожидается формат user@host или local: '$e'"
  [[ $x == local || $x =~ ^[^@[:space:]]+@[^@[:space:]]+$ ]] || die "Ожидается формат user@host или local: '$x'"
  [[ $e != local || $x != local ]] || die "local можно указать только для одного из двух VPS"
  { is_port "$ep" && is_port "$xp"; } || die "Некорректный SSH-порт"
  [[ $e == local || $x == local || "${e#*@}:$ep" != "${x#*@}:$xp" ]] || die "Вход и выход должны быть разными серверами"
  TARGET[entry]=$e; PORT[entry]=$ep
  TARGET[exit]=$x;  PORT[exit]=$xp
  if [[ $e != local || $x != local ]]; then
    command -v ssh >/dev/null 2>&1 || die "Не найдена команда 'ssh' на машине запуска"
  fi
  if is_local entry || is_local exit; then
    warn "Узел local: установка пойдет на эту машину ($(id -un)@$(hostname)), нужны root или sudo. Перезагрузку при необходимости придется сделать вручную."
  fi

  # ── 2. Опрос узлов ──
  write_probe
  probe_node entry
  probe_node exit
  fetch_prev_sudo exit
  check_node entry "VPS1"
  check_node exit  "VPS2"
  confirm_node entry "ВХОДНОЙ VPS1"
  confirm_node exit  "ВЫХОДНОЙ VPS2"
  [[ ${N_PUB4[entry]} != "${N_PUB4[exit]}" ]] || die "У входа и выхода одинаковый публичный IPv4"

  # ── 3. Транспорт между VPS ──
  # Адреса внутри Канала всегда IPv6 ULA; выбирается только протокол внешних пакетов между VPS.
  # IPv4-транспорт легче на 20 байт заголовка (MTU Канала больше), IPv6 нужен, когда IPv4 между VPS блокируют.
  local v6_ok=0 v6_why=""
  if [[ -z ${N_IP6[exit]} ]]; then v6_why="у VPS2 нет публичного IPv6"
  elif [[ -z ${N_IF6[entry]} ]]; then v6_why="у VPS1 нет маршрута IPv6 по умолчанию"
  else
    info "Проверка IPv6-связности VPS1 -> VPS2 (${N_IP6[exit]})..."
    v6_ok=1
    if ssh_cmd entry "ping -6 -c 2 -W 3 '${N_IP6[exit]}' >/dev/null 2>&1"; then v6_why="ping6 проходит"
    else v6_why="адреса есть, но ping6 не прошел (ICMP может быть закрыт)"; fi
  fi
  info "Транспорт между VPS:"
  printf '  IPv4: доступен (%s -> %s), заголовок 20 байт\n' "${N_PUB4[entry]}" "${N_PUB4[exit]}" >&2
  if (( v6_ok )); then printf '  IPv6: доступен (%s), заголовок 40 байт; %s\n' "${N_IP6[exit]}" "$v6_why" >&2
  else printf '  IPv6: недоступен — %s\n' "$v6_why" >&2; fi
  local want=${CHANNEL_TRANSPORT-auto} def=4
  (( v6_ok )) && def=6
  [[ $want == 4 || $want == 6 || $want == auto ]] || die "CHANNEL_TRANSPORT: ожидается 4, 6 или auto"
  if [[ $want == auto ]]; then
    want=$def
    if [[ -z ${CHANNEL_TRANSPORT-} ]]; then
      while :; do
        ask want "Протокол транспорта между VPS (4/6)" "$def"
        [[ $want == 4 || $want == 6 ]] && break
        warn "Введите 4 или 6"
      done
    fi
  fi
  if [[ $want == 6 ]] && ! (( v6_ok )); then die "IPv6-транспорт недоступен: $v6_why"; fi
  TRANSPORT=$want
  ok "Транспорт между VPS: IPv$TRANSPORT"

  PMTU_ENV=${CHANNEL_PMTU-}
  measure_pmtu

  # ── 4. Имена интерфейсов ──
  printf '\n%sИмена интерфейсов%s\n' "$C_B" "$C_0" >&2
  choose_exit_action   # EXIT_ACTION (new|replace|add), OUTWAY_IF, OUTWAY_NUM, EXIT_OLD_PORT, EXIT_REPLACED
  ask INWAY_IF    "Вход в Канал на VPS1"                       "inway"
  ask GATE_PREFIX "Префикс входных интерфейсов клиентов (VPS1)" "gate"
  valid_ifname "$INWAY_IF"  || die "Имя '$INWAY_IF': до 15 символов, латиница, цифры, _ = + . -"
  [[ $GATE_PREFIX =~ ^[A-Za-z_][A-Za-z0-9_=+.-]{0,11}$ ]] || die "Префикс '$GATE_PREFIX': до 12 символов, начинается с буквы"
  [[ ! $INWAY_IF =~ ^${GATE_PREFIX//./\\.}[0-9]+$ ]] || die "Имя '$INWAY_IF' пересекается с именами входных интерфейсов ${GATE_PREFIX}N"
  if link_on_node entry "$INWAY_IF" && [[ $(nfo entry PREV) != v2 ]]; then
    warn "На VPS1 уже есть интерфейс $INWAY_IF — он будет остановлен и перезаписан."
    confirm "Продолжить?" N || exit 1
  fi

  # ── 5. Параметры Канала ──
  printf '\n%sКанал%s\n' "$C_B" "$C_0" >&2
  ask_awg_version CH_AWG "Версия AmneziaWG для Канала (1, 1.5, 2, 3, 3.1)" "2"
  local def_port=${EXIT_OLD_PORT:-$(free_udp_port "$(exit_ports_used)")}   # при замене старый порт сохраняется
  while :; do
    ask OUTWAY_PORT "UDP-порт $OUTWAY_IF на VPS2" "$def_port"
    is_port "$OUTWAY_PORT" || die "Некорректный UDP-порт"
    if [[ $OUTWAY_PORT != "${EXIT_OLD_PORT-}" && " $(exit_ports_used) " == *" $OUTWAY_PORT "* ]]; then
      warn "UDP-порт $OUTWAY_PORT уже занят на VPS2 (другой outway-интерфейс или служба) — выберите другой"
      def_port=$(free_udp_port "$(exit_ports_used)")
      continue
    fi
    break
  done
  ask CLIENT_DNS "DNS для клиентов" "1.1.1.1, 1.0.0.1"
  USE_I1=no
  if confirm "Добавлять I1 (имитация QUIC Initial перед рукопожатием; для версий 1.5+)?" Y; then USE_I1=yes; fi
  ask_obf CH_LEVEL CH_ENC "$CH_AWG" balanced no

  # ── 6. Входные интерфейсы ──
  declare -ga G_AWG=() G_MODE=() G_PORT=() G_NET=() G_SPLIT=() G_CLIENT=() G_CEP=() G_LEVEL=() G_ENC=() G_PRIV=() G_PUB=() C_PRIV=() C_PUB=() C_PSK=()
  NG=0
  local used=" $OUTWAY_PORT " p name r sys_nets="" new_nets="" net c x
  # маршруты VPS1, кроме тех, что исчезнут при установке (интерфейсы, которые будут пересозданы или удалены)
  for r in $(nfo entry ROUTES4); do
    case ${r#*@} in
      "$INWAY_IF"|"$GATE_PREFIX"[0-9]*) continue ;;
    esac
    sys_nets+="${r%@*} "
  done
  while :; do
    NG=$(( NG + 1 ))
    name="${GATE_PREFIX}$NG"
    valid_ifname "$name" || die "Имя '$name' недопустимо"
    printf '\n%sВходной интерфейс %s%s\n' "$C_B" "$name" "$C_0" >&2
    net=""
    for (( x = NG; x < NG + 254; x++ )); do
      c="10.8.$(( (x - 1) % 254 + 1 )).0/24"
      net_conflict "$c" "$new_nets $sys_nets" >/dev/null || { net=$c; break; }
    done
    while :; do
      ask "G_NET[$NG]" "  Подсеть клиентов (A.B.C.D/N)" "$net"
      if ! cidr_parse "${G_NET[NG]}" 8 30; then warn "Ожидается A.B.C.D/N, N от 8 до 30"; continue; fi
      if [[ $C_STR != "${G_NET[NG]}" ]]; then warn "Подсеть приведена к $C_STR"; G_NET[NG]=$C_STR; fi
      if c=$(net_conflict "${G_NET[NG]}" "$new_nets"); then warn "Пересекается с подсетью другого входного интерфейса ($c)"; continue; fi
      if c=$(net_conflict "${G_NET[NG]}" "$sys_nets"); then
        warn "Пересекается с маршрутом на VPS1 ($c) — установка на сервере будет остановлена."
        continue
      fi
      break
    done
    new_nets+="${G_NET[NG]} "
    if link_on_node entry "$name" && [[ $(nfo entry PREV) != v2 ]]; then
      warn "На VPS1 уже есть интерфейс $name — он будет остановлен и перезаписан."
    fi
    ask_awg_version "G_AWG[$NG]" "  Версия AmneziaWG (1, 1.5, 2, 3, 3.1)" "$CH_AWG"
    ask_obf "G_LEVEL[$NG]" "G_ENC[$NG]" "${G_AWG[NG]}" "$CH_LEVEL" "$CH_ENC" "  "
    while :; do
      ask "G_MODE[$NG]" "  Режим: 1 — клиенты подключаются к серверу (listen); 2 — сервер подключается к клиенту (connect)" "1"
      case ${G_MODE[NG]} in 1|listen) G_MODE[NG]=listen; break ;; 2|connect) G_MODE[NG]=connect; break ;; esac
      warn "Допустимо: 1 или 2"
    done
    p=$(rnd 20000 60999); while [[ $used == *" $p "* ]]; do p=$(rnd 20000 60999); done
    ask "G_PORT[$NG]" "  UDP-порт $name" "$p"
    is_port "${G_PORT[NG]}" || die "Некорректный UDP-порт"
    [[ $used != *" ${G_PORT[NG]} "* ]] || die "Порт ${G_PORT[NG]} уже используется"
    used+="${G_PORT[NG]} "
    G_SPLIT[NG]=no
    if confirm "  Split: российские IP напрямую с VPS1, остальное в Канал?" Y; then G_SPLIT[NG]=yes; fi
    ask "G_CLIENT[$NG]" "  Имя первого клиента" "client1"
    [[ ${G_CLIENT[NG]} =~ ^[A-Za-z0-9_.-]{1,32}$ ]] || die "Имя клиента: латиница, цифры, _ . -"
    G_CEP[NG]=""
    if [[ ${G_MODE[NG]} == connect ]]; then
      ask "G_CEP[$NG]" "  Адрес клиента host:port (белый IP/DNS-имя и порт, на котором он слушает)" ""
      [[ ${G_CEP[NG]} =~ ^.+:[0-9]{1,5}$ ]] || die "Ожидается host:port"
      warn "  Клиент должен принимать входящий UDP на ${G_CEP[NG]##*:} (firewall/проброс порта на его стороне)."
    fi
    confirm "Добавить еще один входной интерфейс?" N || break
  done

  # ── 7. Генерация ──
  RUNID="$(date +%s)$RANDOM"
  gen_all
  OUT=${OUT_DIR:-"$PWD/doubleawg-$(date +%Y%m%d-%H%M%S)"}
  mkdir -p "$OUT"; chmod 700 "$OUT"
  write_local_files
  write_result
  build_bundles
  ok "Ключи, параметры и конфиги сохранены: $OUT"

  local trs i; [[ $TRANSPORT == 6 ]] && trs="IPv6" || trs="IPv4"
  printf '\n%sИтог%s\n' "$C_B" "$C_0" >&2
  printf '  Канал: %s (VPS1) -> %s (VPS2) %s, AWG %s, транспорт %s, MTU %s\n' "$INWAY_IF" "$OUTWAY_IF" "$CH_ENDPOINT" "$CH_AWG" "$trs" "$CH_MTU" >&2
  case $EXIT_ACTION in
    new)     printf '  VPS2: новый outway-интерфейс %s (номер %s, порт %s)\n' "$OUTWAY_IF" "$OUTWAY_NUM" "$OUTWAY_PORT" >&2 ;;
    replace) printf '  VPS2: ЗАМЕНА outway-интерфейса %s (номер %s, порт %s); остальные интерфейсы не затрагиваются\n' "$OUTWAY_IF" "$OUTWAY_NUM" "$OUTWAY_PORT" >&2 ;;
    add)     printf '  VPS2: ДОБАВЛЕНИЕ outway-интерфейса %s (номер %s, порт %s); существующие (%s) не затрагиваются\n' \
               "$OUTWAY_IF" "$OUTWAY_NUM" "$OUTWAY_PORT" "$(exit_outway_names | tr '\n' ' ' | sed 's/ $//')" >&2 ;;
  esac
  printf '  Выход в интернет: %s через %s (NAT)\n' "${N_PUB4[exit]}" "${N_IF4[exit]}" >&2
  for (( i = 1; i <= NG; i++ )); do
    printf '  %s: AWG %s, %s, обфускация %s%s, порт %s, сеть %s, split %s, клиент %s%s\n' "${GATE_PREFIX}$i" "${G_AWG[i]}" "${G_MODE[i]}" \
      "${G_LEVEL[i]}" "$([[ ${G_ENC[i]} == yes ]] && echo '+шифр.заголовков')" \
      "${G_PORT[i]}" "${G_NET[i]}" "${G_SPLIT[i]}" "${G_CLIENT[i]}" "${G_CEP[i]:+ (${G_CEP[i]})}" >&2
  done
  echo >&2
  confirm "Установить AmneziaWG и применить конфигурацию на обоих VPS?" Y || { warn "Отменено. Файлы остались в $OUT"; exit 0; }

  # ── 8. Развертывание: сначала выход, затем вход ──
  info "Развертывание VPS2 ${TARGET[exit]}"
  deploy_node exit "$WORK/bundle-exit.sh" "VPS2" || die "Ошибка на VPS2. Файлы: $OUT"
  ok "VPS2 настроен"

  info "Развертывание VPS1 ${TARGET[entry]}"
  local rc=0
  deploy_node entry "$WORK/bundle-entry.sh" "VPS1" || rc=$?
  case $rc in
    0|3) fetch_entry_files ;;
  esac
  write_result
  case $rc in
    0) ok "VPS1 настроен, Канал работает: $INWAY_IF -> $OUTWAY_IF (VPS2, номер $OUTWAY_NUM, UDP-порт $OUTWAY_PORT)" ;;
    3) warn "VPS1 настроен, но Канал $INWAY_IF -> $OUTWAY_IF (номер $OUTWAY_NUM) не поднялся. Проверьте firewall провайдера (UDP $OUTWAY_PORT на $CH_ENDPOINT) и 'sudo awg show' на обоих узлах." ;;
    *) die "Ошибка на VPS1 (код $rc). Файлы: $OUT" ;;
  esac

  # ── 9. Итог ──
  printf '\n%sГотово.%s\n' "$C_G" "$C_0" >&2
  printf '  Результат (ключи, параметры): %s\n' "$RESULT_FILE" >&2
  for (( i = 1; i <= NG; i++ )); do
    printf '  Клиент %-24s %s\n' "${G_CLIENT[i]}@${GATE_PREFIX}$i:" "$OUT/${GATE_PREFIX}$i-${G_CLIENT[i]}.conf" >&2
  done
  printf '  Управление на VPS1: sudo %s/dawg-client-add.sh <интерфейс> <имя>, dawg-gate-add.sh и др. (см. файл результата)\n' "$AWG_DIR" >&2
}

if [[ -z ${BASH_SOURCE[0]-} || ${BASH_SOURCE[0]} == "$0" ]]; then   # пусто — запуск через curl | bash
  main "$@"
fi

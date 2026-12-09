#!/bin/bash
# Проверки deploy-doubleawg.sh без серверов (запуск: bash double-awg/tests/run.sh [число повторов gen_obf]):
#   1. bash -n для скрипта и для всех генерируемых серверных скриптов;
#   2. gen_obf/obf_lines: ограничения протокола для всех версий, уровней и флагов;
#   3. IP-арифметика и разбор значений;
#   4. серверные dawg-client-add.sh и dawg-obf-regen.sh на подставных awg/ip (без root и ядра).
set -u
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../deploy-doubleawg.sh"
RUNS=${1:-6}
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
FAILS=0; CHECKS=0

# shellcheck disable=SC1090
. "$SCRIPT" || { echo "не удалось подключить $SCRIPT"; exit 1; }
set +eE; trap - ERR   # скрипт включает set -e и ловушку ERR; тестам они мешают
KEYGEN='echo TESTHPK0123456789012345678901234567890123='

fail() { FAILS=$(( FAILS + 1 )); printf 'FAIL: %s\n' "$*" >&2; }
check() {  # check "описание" команда... — истина, если команда успешна
  local d=$1; shift
  CHECKS=$(( CHECKS + 1 ))
  "$@" >/dev/null 2>&1 || fail "$d"
}
eq() {  # eq "описание" ожидаемое фактическое
  CHECKS=$(( CHECKS + 1 ))
  [[ $2 == "$3" ]] || fail "$1: ожидалось '$2', получено '$3'"
}
has()  { [[ $2 == *"$1"* ]]; }   # has подстрока строка

# ───────── 1. синтаксис ─────────
check "SCRIPT_VERSION определена (номер тега, N-коммитов-gхэш или dev)" bash -c '[[ $1 =~ ^(dev|[0-9]+(\.[0-9]+)?(-[0-9]+-g[0-9a-f]+)?)$ ]]' _ "$SCRIPT_VERSION"
check "bash -n deploy-doubleawg.sh" bash -n "$SCRIPT"
for f in src_lib src_entry_hooks src_exit_hooks src_gate_add src_gate_del src_obf_regen \
         src_client_add src_client_del src_client_qr src_channel_del; do
  "$f" > "$TMP/$f.sh" 2>/dev/null
  check "$f выдает непустой скрипт" test -s "$TMP/$f.sh"
  check "bash -n для $f" bash -n "$TMP/$f.sh"
done
for fn in rnd gen_obf obf_lines obf_s4 obf_level_norm obf_yn cidr_parse net_conflict; do
  check "в dawg-lib.sh есть функция $fn" grep -qE "^$fn ?\(\)" "$TMP/src_lib.sh"
done

# ───────── 2. gen_obf ─────────
valid_keys='Jc Jmin Jmax S1 S2 S3 S4 H1 H2 H3 H4 I1 I2 I3 I4 I5 ContentPaddingAddition HeaderProtectionKey RekeyAfterTime RekeyTimeout RejectAfterTime KeepaliveTimeout MaxHandshakeAttempts RandomTrailers DisableCookies'
declare -A JC_RANGE=([eco]="2 3" [balanced]="4 6" [strong]="8 10")
declare -A NI=([eco]=1 [balanced]=3 [strong]=5)

check_obf() {  # check_obf ВЕРСИЯ I1 УРОВЕНЬ ENC
  local ver=$1 i1=$2 lvl=$3 enc=$4 tag="v$1/i1=$2/$3/enc=$4" out k v n eff_enc=$4
  case $ver in 3|3.1) ;; *) eff_enc=no ;; esac
  gen_obf "$ver" "$i1" "$lvl" "$enc"
  out=$(obf_lines)
  declare -A P=()
  while IFS= read -r line; do
    [[ -z $line ]] && continue
    k=${line%% = *}; v=${line#* = }
    [[ " $valid_keys " == *" $k "* ]] || fail "$tag: неизвестный ключ '$k'"
    [[ -z ${P[$k]+x} ]] || fail "$tag: ключ $k повторяется"
    P[$k]=$v
  done <<< "$out"
  CHECKS=$(( CHECKS + 1 ))

  read -r lo hi <<< "${JC_RANGE[$lvl]}"
  (( P[Jc] >= lo && P[Jc] <= hi )) || fail "$tag: Jc=${P[Jc]} вне $lo..$hi"
  (( P[Jmin] < P[Jmax] && P[Jmax] <= 1250 )) || fail "$tag: Jmin=${P[Jmin]} Jmax=${P[Jmax]}"
  (( P[S1] + 148 != P[S2] + 92 )) || fail "$tag: S1+148 == S2+92"

  if [[ $ver == 1 || $ver == 1.5 ]]; then
    [[ -z ${P[S3]-} && -z ${P[S4]-} ]] || fail "$tag: S3/S4 не должно быть"
    for k in H1 H2 H3 H4; do [[ ${P[$k]} =~ ^[0-9]+$ ]] || fail "$tag: $k должно быть числом (${P[$k]})"; done
  else
    [[ -n ${P[S3]-} && -n ${P[S4]-} ]] || fail "$tag: нет S3/S4"
    (( P[S3] + 64 != P[S1] + 148 && P[S3] + 64 != P[S2] + 92 )) || fail "$tag: S3 совпал с S1/S2"
    if [[ $ver == 2 ]]; then (( P[S4] >= 4 && P[S4] <= 16 )) || fail "$tag: S4=${P[S4]} вне 4..16"
    else (( P[S4] >= 12 && P[S4] <= 32 )) || fail "$tag: S4=${P[S4]} вне 12..32"; fi
  fi

  if [[ $eff_enc == yes ]]; then
    eq "$tag: H1..H4 при шифровании" "1 2 3 4" "${P[H1]} ${P[H2]} ${P[H3]} ${P[H4]}"
    [[ -n ${P[HeaderProtectionKey]-} ]] || fail "$tag: нет HeaderProtectionKey"
  else
    [[ -z ${P[HeaderProtectionKey]-} ]] || fail "$tag: HeaderProtectionKey без шифрования"
    if [[ $ver != 1 && $ver != 1.5 ]]; then
      local -a a=() b=(); local i j
      for i in 1 2 3 4; do
        [[ ${P[H$i]} =~ ^([0-9]+)-([0-9]+)$ ]] || { fail "$tag: H$i не диапазон (${P[H$i]})"; continue; }
        a[i]=${BASH_REMATCH[1]}; b[i]=${BASH_REMATCH[2]}
        (( a[i] < b[i] && a[i] >= 5 && b[i] <= 2147483647 )) || fail "$tag: H$i=${P[H$i]} некорректен"
      done
      for i in 1 2 3; do for j in $(( i + 1 )) 4; do
        (( j > i )) && [[ -n ${a[i]-} && -n ${a[j]-} ]] && { (( b[i] < a[j] || b[j] < a[i] )) || fail "$tag: H$i и H$j пересекаются"; }
      done; done
    else
      local -a h=("${P[H1]}" "${P[H2]}" "${P[H3]}" "${P[H4]}"); local q
      q=$(printf '%s\n' "${h[@]}" | sort -u | wc -l)
      eq "$tag: H1..H4 различны" 4 "$q"
    fi
  fi

  n=0; for k in I1 I2 I3 I4 I5; do [[ -n ${P[$k]-} ]] && n=$(( n + 1 )); done
  if [[ $ver == 1 || $i1 == no ]]; then eq "$tag: число I-пакетов" 0 "$n"; else eq "$tag: число I-пакетов" "${NI[$lvl]}" "$n"; fi

  case $ver in
    3|3.1) [[ ${P[ContentPaddingAddition]-} =~ ^[0-9]+-[0-9]+$ ]] || fail "$tag: ContentPaddingAddition (${P[ContentPaddingAddition]-})" ;;
    *)     [[ -z ${P[ContentPaddingAddition]-} ]] || fail "$tag: ContentPaddingAddition вне 3/3.1" ;;
  esac
  if [[ $ver == 3.1 ]]; then
    for k in RekeyAfterTime RekeyTimeout RejectAfterTime KeepaliveTimeout MaxHandshakeAttempts; do
      [[ ${P[$k]-} =~ ^([0-9]+)-([0-9]+)$ ]] && (( BASH_REMATCH[1] < BASH_REMATCH[2] )) || fail "$tag: $k (${P[$k]-})"
    done
    eq "$tag: RandomTrailers/DisableCookies" "on on" "${P[RandomTrailers]-} ${P[DisableCookies]-}"
  else
    for k in RekeyAfterTime RandomTrailers DisableCookies; do [[ -z ${P[$k]-} ]] || fail "$tag: $k вне 3.1"; done
  fi
  # obf_s4 соответствует S4 (0, если параметра нет)
  eq "$tag: obf_s4" "${P[S4]:-0}" "$(obf_s4)"
}

for ver in 1 1.5 2 3 3.1; do for lvl in eco balanced strong; do for enc in no yes; do for i1 in yes no; do
  for (( r = 0; r < RUNS; r++ )); do check_obf "$ver" "$i1" "$lvl" "$enc"; done
done; done; done; done

# ───────── 3. вспомогательные функции ─────────
eq "obf_level_norm 1" eco "$(obf_level_norm 1)"
eq "obf_level_norm Balanced" balanced "$(obf_level_norm Balanced)"
eq "obf_level_norm 3" strong "$(obf_level_norm 3)"
check "obf_level_norm отвергает 4" bash -c '. "$1"; ! obf_level_norm 4' _ "$SCRIPT"
eq "obf_yn да" yes "$(obf_yn да)"
eq "obf_yn 0" no "$(obf_yn 0)"
check "awg_ver_ok 3.1" awg_ver_ok 3.1
check "awg_ver_ok отвергает 4" bash -c '. "$1"; ! awg_ver_ok 4' _ "$SCRIPT"
eq "ip2int/int2ip" 10.8.1.1 "$(int2ip "$(ip2int 10.8.1.1)")"
check "cidr_parse 10.8.1.5/24" cidr_parse 10.8.1.5/24
cidr_parse 10.8.1.5/24; eq "cidr_parse нормализует" 10.8.1.0/24 "$C_STR"
check "cidr_parse отвергает мусор" bash -c '. "$1"; ! cidr_parse bad' _ "$SCRIPT"
eq "net_conflict находит пересечение" 10.8.0.0/16 "$(net_conflict 10.8.1.0/24 '192.168.0.0/24 10.8.0.0/16')"
check "net_conflict без пересечения" bash -c '. "$1"; ! net_conflict 10.9.0.0/24 "10.8.0.0/16" >/dev/null' _ "$SCRIPT"

# ───────── 4. серверные скрипты на подставных awg/ip ─────────
BIN="$TMP/bin"; mkdir -p "$BIN"
printf '#!/bin/sh\necho 0\n' > "$BIN/id"
printf '#!/bin/sh\ncase "$1" in genkey) echo AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA= ;; genpsk) echo BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB= ;; pubkey) cat >/dev/null; echo CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC= ;; *) exit 0 ;; esac\n' > "$BIN/awg"
printf '#!/bin/sh\ncase "$1" in strip) cat "$2" ;; *) exit 0 ;; esac\n' > "$BIN/awg-quick"
printf '#!/bin/sh\n[ "$1 $2" = "link show" ] && exit 1\nexit 0\n' > "$BIN/ip"   # link_exists -> нет, остальное успешно
printf '#!/bin/sh\nexit 0\n' > "$BIN/systemctl"
chmod +x "$BIN"/*
SRV="$TMP/srv"; mkdir -p "$SRV/dawg-gates" "$SRV/clients"
cp "$TMP/src_lib.sh" "$SRV/dawg-lib.sh"
cp "$TMP/src_client_add.sh" "$SRV/dawg-client-add.sh"; cp "$TMP/src_obf_regen.sh" "$SRV/dawg-obf-regen.sh"
{ echo 'DAWG_ROLE=entry'; echo 'PUB4=203.0.113.10'; echo 'DEFAULT_DNS=1.1.1.1'; echo 'DEFAULT_I1=yes'; } > "$SRV/dawg.env"
GATES="gate1 gate2"
for g in $GATES; do
  case $g in gate1) mode=listen ;; *) mode=connect ;; esac
  printf '%s=%q\n' GATE_NAME $g GATE_AWG 3.1 GATE_MODE $mode GATE_PORT 40001 GATE_NET 10.8.1.0/24 GATE_IP 10.8.1.1 GATE_MTU 1280 GATE_DNS 1.1.1.1 > "$SRV/dawg-gates/$g.env"
  gen_obf 2 yes balanced no
  { echo '[Interface]'; echo 'PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA='; echo 'Address = 10.8.1.1/24'
    echo 'ListenPort = 40001'; echo 'MTU = 1280'; obf_lines; echo 'PostUp = /bin/true'; } > "$SRV/$g.conf"
done
run_srv() { ( cd "$TMP" && PATH="$BIN:$PATH" DAWG_DIR="$SRV" bash "$@" ) 2>&1; }

# client-add: listen — Endpoint/Keepalive закомментированы на сервере, есть у клиента
run_srv "$SRV/dawg-client-add.sh" gate1 phone --quiet >/dev/null
srvconf=$(<"$SRV/gate1.conf"); cli=$(<"$SRV/clients/gate1/phone.conf")
check "client-add listen: '#Endpoint' в конфиге сервера" has '#Endpoint = ' "$srvconf"
check "client-add listen: '#PersistentKeepalive' в конфиге сервера" has '#PersistentKeepalive = 25' "$srvconf"
check "client-add listen: Endpoint у клиента" has 'Endpoint = 203.0.113.10:40001' "$cli"
check "client-add listen: у клиента нет ListenPort" bash -c '! grep -q "^ListenPort" "$0"' "$SRV/clients/gate1/phone.conf"
check "client-add: obf-блок клиента = серверному" bash -c '
  a=$(grep -E "^(Jc|Jmin|Jmax|S[1-4]|H[1-4]|I[1-5])[[:space:]]*=" "$0" | sort); b=$(grep -E "^(Jc|Jmin|Jmax|S[1-4]|H[1-4]|I[1-5])[[:space:]]*=" "$1" | sort); [ -n "$a" ] && [ "$a" = "$b" ]' "$SRV/gate1.conf" "$SRV/clients/gate1/phone.conf"

# client-add: connect — Endpoint/Keepalive активны на сервере
run_srv "$SRV/dawg-client-add.sh" gate2 router --endpoint home.example.net:51820 --quiet >/dev/null
srvconf=$(<"$SRV/gate2.conf"); cli=$(<"$SRV/clients/gate2/router.conf")
check "client-add connect: Endpoint в конфиге сервера" has $'\nEndpoint = home.example.net:51820' "$srvconf"
check "client-add connect: PersistentKeepalive в конфиге сервера" has $'\nPersistentKeepalive = 25' "$srvconf"
check "client-add connect: у клиента ListenPort 51820" has 'ListenPort = 51820' "$cli"
check "client-add connect: у клиента нет Endpoint" bash -c '! grep -q "^Endpoint" "$0"' "$SRV/clients/gate2/router.conf"

# obf-regen: блок заменяется, остальное сохраняется, клиенты обновляются
before_pk=$(grep '^PrivateKey' "$SRV/gate1.conf")
out=$(run_srv "$SRV/dawg-obf-regen.sh" gate1 --level 3 --enc yes --yes); rc=$?
eq "obf-regen завершился успешно" 0 "$rc"
[[ $rc -eq 0 ]] || printf '%s\n' "$out" >&2
srvconf=$(<"$SRV/gate1.conf"); cli=$(<"$SRV/clients/gate1/phone.conf")
check "obf-regen: HeaderProtectionKey на сервере" has 'HeaderProtectionKey = ' "$srvconf"
check "obf-regen: HeaderProtectionKey у клиента" has 'HeaderProtectionKey = ' "$cli"
check "obf-regen: I5 у клиента (уровень 3)" has 'I5 = ' "$cli"
check "obf-regen: RekeyAfterTime (3.1)" has 'RekeyAfterTime = ' "$srvconf"
eq "obf-regen: PrivateKey не изменился" "$before_pk" "$(grep '^PrivateKey' "$SRV/gate1.conf")"
check "obf-regen: PostUp сохранен" has 'PostUp = /bin/true' "$srvconf"
check "obf-regen: [Peer] клиента сохранен" has '# client: phone' "$srvconf"
check "obf-regen: Jc не дублируется" bash -c '[ "$(grep -c "^Jc " "$0")" = 1 ]' "$SRV/gate1.conf"
check "obf-regen: резервная копия конфига" bash -c 'ls "$0"/gate1.conf.bak-* >/dev/null' "$SRV"
check "obf-regen: резервная копия клиента" bash -c 'ls "$0"/clients/gate1/phone.conf.bak-* >/dev/null' "$SRV"
check "obf-regen: GATE_LEVEL=strong в env" grep -q '^GATE_LEVEL=strong' "$SRV/dawg-gates/gate1.env"
check "obf-regen: GATE_ENC=yes в env" grep -q '^GATE_ENC=yes' "$SRV/dawg-gates/gate1.env"
check "obf-regen: отвергает неверный уровень" bash -c '! PATH="$1:$PATH" DAWG_DIR="$2" bash "$2/dawg-obf-regen.sh" gate1 --level 9 --yes >/dev/null 2>&1' _ "$BIN" "$SRV"

printf '\nПроверок: %d, ошибок: %d\n' "$CHECKS" "$FAILS"
[[ $FAILS -eq 0 ]]

#!/usr/bin/env bash
# Установка s3-boost: свой обход через XDRIVE и бакет S3 (Linux, systemd, amd64 или arm64).
#
#   bash install.sh                 установить или обновить; при первой установке спросит адрес
#                                   бакета и ключи, затем выдаст ссылку подписки и QR-код
#   bash install.sh --reconfigure   спросить бакет заново (ключи сервера и пользователи сохраняются)
#   bash install.sh --uninstall     удалить службу и файлы (настройки и пользователи остаются)
#
# Вместо вопросов можно передать переменные окружения: S3_URL (адрес бакета), S3_ACCESS_KEY,
# S3_SECRET_KEY; при необходимости S3_ENDPOINT, S3_BUCKET, S3_REGION, S3_PATH_STYLE,
# XDRIVE_FOLDER (по умолчанию имя сервера) и FIRST_USER (по умолчанию случайный идентификатор)
# Сборка берётся из релиза репозитория (для приватного нужен GITHUB_TOKEN)
# или из файла: S3BOOST_BINARY=/путь/xray-v26.11.9-s3boost-linux-amd64
set -euo pipefail

REPO=${S3BOOST_REPO:-MarselNet86/s3-boost}
RELEASE=${S3BOOST_RELEASE:-latest}
XRAY_VERSION=${S3BOOST_XRAY_VERSION:-v26.11.9}
PREFIX=/opt/s3-boost
CONF_DIR=/etc/s3-boost
CONF=$CONF_DIR/s3-boost.env
BIN=/usr/local/bin/s3-boost
UNIT=/etc/systemd/system/s3-boost.service
HERE=$(cd "$(dirname "${BASH_SOURCE[0]:-.}")" 2>/dev/null && pwd || echo .)

say() { printf '\033[1m%s\033[0m\n' "$*"; }
warn() { printf '\033[33m%s\033[0m\n' "$*" >&2; }
die() { printf '\033[31mОшибка: %s\033[0m\n' "$*" >&2; exit 1; }

have_tty() { [ -t 0 ] || { [ -r /dev/tty ] && : </dev/tty; } 2>/dev/null; }

# ask VAR "вопрос" [по умолчанию] [secret]: значение из окружения, иначе вопрос
ask() {
	local var=$1 prompt=$2 def=${3:-} secret=${4:-} value=${!1:-}
	if [ -z "$value" ]; then
		have_tty || { [ -n "$def" ] && value=$def; } || die "нет значения $var и нет терминала, чтобы спросить"
		if [ -z "$value" ]; then
			if [ -n "$secret" ]; then
				read -r -s -p "$prompt: " value </dev/tty
				echo
			else
				read -r -p "$prompt${def:+ [$def]}: " value </dev/tty
			fi
			value=${value:-$def}
		fi
	fi
	[ -n "$value" ] || die "$var не может быть пустым"
	printf -v "$var" '%s' "$value"
}

arch() {
	case "$(uname -m)" in
		x86_64 | amd64) echo amd64 ;;
		aarch64 | arm64) echo arm64 ;;
		*) die "архитектура $(uname -m) не поддерживается, нужны amd64 или arm64" ;;
	esac
}

# fetch NAME OUT: файл из релиза репозитория
fetch() {
	local name=$1 out=$2 api url
	if [ -n "${GITHUB_TOKEN:-}" ]; then
		if [ "$RELEASE" = latest ]; then
			api="https://api.github.com/repos/$REPO/releases/latest"
		else
			api="https://api.github.com/repos/$REPO/releases/tags/$RELEASE"
		fi
		url=$(curl -fsSL -H "Authorization: Bearer $GITHUB_TOKEN" -H "Accept: application/vnd.github+json" "$api" |
			tr ',' '\n' | awk -v n="$name" '
				/"url": *"[^"]*\/releases\/assets\/[0-9]+"/ { u = $0; sub(/^.*"url": *"/, "", u); sub(/".*/, "", u) }
				/"name": *"/ { v = $0; sub(/^.*"name": *"/, "", v); sub(/".*/, "", v); if (v == n && u != "" && !found) { print u; found = 1 } }') ||
			die "не удалось прочитать релиз $RELEASE репозитория $REPO"
		[ -n "$url" ] || die "в релизе $RELEASE нет файла $name"
		curl -fsSL -H "Authorization: Bearer $GITHUB_TOKEN" -H "Accept: application/octet-stream" -o "$out" "$url" ||
			die "не удалось скачать $name"
	else
		if [ "$RELEASE" = latest ]; then
			url="https://github.com/$REPO/releases/latest/download/$name"
		else
			url="https://github.com/$REPO/releases/download/$RELEASE/$name"
		fi
		curl -fsSL -o "$out" "$url" ||
			die "не удалось скачать $url (если релиз только что вышел, его сборки ещё могут собираться: повторите через 15 минут)"
	fi
}

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }

install_files() {
	local tmp a name want got ver
	tmp=$(mktemp -d)
	a=$(arch)
	name="xray-$XRAY_VERSION-s3boost-linux-$a"
	if [ -n "${S3BOOST_BINARY:-}" ]; then
		[ -r "$S3BOOST_BINARY" ] || die "нет файла $S3BOOST_BINARY"
		cp "$S3BOOST_BINARY" "$tmp/xray"
		say "Сборка из файла $S3BOOST_BINARY"
	else
		say "Скачиваю $name ($REPO, релиз $RELEASE)"
		fetch "$name" "$tmp/xray"
		fetch "SHA256SUMS-$XRAY_VERSION" "$tmp/sums"
		want=$(awk -v n="$name" '$2 == n { print $1 }' "$tmp/sums")
		got=$(sha256 "$tmp/xray")
		[ -n "$want" ] && [ "$want" = "$got" ] || die "контрольная сумма $name не совпала"
		say "Контрольная сумма совпала"
	fi
	chmod 755 "$tmp/xray"
	# вывод сначала целиком в переменную: grep -q в конвейере под pipefail обрывает xray (SIGPIPE)
	ver=$("$tmp/xray" version 2>&1) || die "сборка не запускается: ${ver%%$'\n'*}"
	case "$ver" in *s3boost*) ;; *) die "это не сборка s3-boost: ${ver%%$'\n'*}" ;; esac

	if [ -r "$HERE/../agent/s3-boost" ]; then
		cp "$HERE/../agent/s3-boost" "$tmp/s3-boost"
	else
		fetch s3-boost "$tmp/s3-boost"
	fi
	bash -n "$tmp/s3-boost" || die "скрипт s3-boost повреждён"

	mkdir -p "$PREFIX"
	install -m 755 "$tmp/xray" "$PREFIX/xray.new" && mv -f "$PREFIX/xray.new" "$PREFIX/xray"
	install -m 755 "$tmp/s3-boost" "$BIN"
	rm -rf "$tmp"
	ver=$("$PREFIX/xray" version 2>&1) || true
	say "Установлено: ${ver%%$'\n'*}"
}

quote() { local s=${2//\'/\'\\\'\'}; printf "%s='%s'\n" "$1" "$s"; }

# parse_s3_url АДРЕС: S3_ENDPOINT и S3_BUCKET из адреса бакета. Понимает https://бакет.хранилище
# (так адрес показывает консоль VK) и https://хранилище/бакет, с https:// и без
parse_s3_url() {
	local u=${1//[[:space:]]/} scheme=https host first
	u=${u%/}
	case "$u" in
		http://*) scheme=http u=${u#http://} ;;
		https://*) u=${u#https://} ;;
	esac
	host=${u%%/*}
	S3_BUCKET=""
	[ "$host" = "$u" ] || S3_BUCKET=${u#*/} S3_BUCKET=${S3_BUCKET%%/*}
	first=${host%%.*}
	if [ -z "$S3_BUCKET" ] && [ "$first" != "$host" ]; then
		case "$first" in
			s3 | s3-* | hb | storage | obs | minio) ;; # это само хранилище, бакета в адресе нет
			*) S3_BUCKET=$first host=${host#*.} ;;
		esac
	fi
	S3_ENDPOINT="$scheme://$host"
}

# guess_region ХОСТ: регион для подписи запросов по адресу хранилища
guess_region() {
	local r
	case "$1" in
		hb.*.vkcloud-storage.ru) r=${1#hb.} && echo "${r%%.*}" ;;
		*vkcloud-storage.ru | *bizmrg.com) echo ru-msk ;;
		*storage.yandexcloud.net) echo ru-central1 ;;
		s3.*.amazonaws.com | s3.*.storage.selcloud.ru) r=${1#s3.} && echo "${r%%.*}" ;;
		*) echo us-east-1 ;;
	esac
}

# ask_s3 ПОПЫТКА: адрес бакета и ключи; со второй попытки спрашивает и регион
ask_s3() {
	if [ -z "${S3_ENDPOINT:-}" ] || [ -z "${S3_BUCKET:-}" ]; then
		ask S3_URL "Адрес бакета, например https://мой-бакет.hb.ru-msk.vkcloud-storage.ru"
		parse_s3_url "$S3_URL"
		[ -n "$S3_BUCKET" ] || ask S3_BUCKET "Имя бакета"
	fi
	ask S3_ACCESS_KEY "Access key" "" secret
	ask S3_SECRET_KEY "Secret key" "" secret
	if [ "$1" -gt 1 ]; then
		ask S3_REGION "Регион хранилища" "$(guess_region "${S3_ENDPOINT#*://}")"
	fi
	S3_REGION=${S3_REGION:-$(guess_region "${S3_ENDPOINT#*://}")}
	S3_PATH_STYLE=${S3_PATH_STYLE:-true}
	XDRIVE_FOLDER=${XDRIVE_FOLDER:-$(hostname -s 2>/dev/null || echo xdrive)}
	say "Бакет $S3_BUCKET на ${S3_ENDPOINT#*://}, регион $S3_REGION, папка $XDRIVE_FOLDER"
}

# configure 0|1: 0 оставляет готовые настройки, 1 спрашивает бакет заново
configure() {
	local reconfigure=$1
	mkdir -p "$CONF_DIR" && chmod 700 "$CONF_DIR"
	if [ -r "$CONF" ]; then
		# shellcheck disable=SC1090
		. "$CONF"
		if [ "$reconfigure" = 0 ]; then
			say "Настройки уже есть в $CONF, оставляю их (заново: --reconfigure)"
			return 1
		fi
		unset S3_ENDPOINT S3_REGION S3_BUCKET S3_ACCESS_KEY S3_SECRET_KEY S3_PATH_STYLE XDRIVE_FOLDER
	fi

	if [ "${XDRIVE_SERVICE:-s3}" = local ]; then
		# для проверок без бакета: XDRIVE через папку на диске
		ask XDRIVE_FOLDER "Папка XDRIVE на диске"
	else
		say "Бакет S3 для XDRIVE. Ключи вводятся здесь и остаются только на этом сервере."
		ask_s3 1
	fi
	write_conf
}

write_conf() {
	local dec enc
	if [ -z "${XDRIVE_DECRYPTION:-}" ]; then
		# пара ключей VLESS Encryption из одного запуска vlessenc
		read -r dec enc < <("$PREFIX/xray" vlessenc | awk -F'"' '/"decryption"/ && !d { d = $4 } /"encryption"/ && !e { e = $4 } END { print d, e }')
		[ -n "$dec" ] && [ -n "$enc" ] || die "не удалось создать ключи VLESS Encryption"
		XDRIVE_DECRYPTION=$dec
		XDRIVE_ENCRYPTION=$enc
	fi

	local tmp
	tmp=$(mktemp "$CONF_DIR/.s3-boost.env.XXXXXX")
	{
		echo "# s3-boost: настройки сервера. Здесь ключи бакета, держите файл закрытым."
		quote XDRIVE_SERVICE "${XDRIVE_SERVICE:-s3}"
		quote S3_ENDPOINT "${S3_ENDPOINT:-}"
		quote S3_REGION "${S3_REGION:-}"
		quote S3_BUCKET "${S3_BUCKET:-}"
		quote S3_PATH_STYLE "${S3_PATH_STYLE:-true}"
		quote S3_ACCESS_KEY "${S3_ACCESS_KEY:-}"
		quote S3_SECRET_KEY "${S3_SECRET_KEY:-}"
		quote XDRIVE_FOLDER "${XDRIVE_FOLDER:-}"
		echo "# ключи VLESS Encryption сервера; encryption попадает в конфиги пользователей"
		quote XDRIVE_DECRYPTION "$XDRIVE_DECRYPTION"
		quote XDRIVE_ENCRYPTION "$XDRIVE_ENCRYPTION"
		echo "# подписка пользователя публичным объектом в бакете: auto или false"
		quote SUB_PUBLISH "${SUB_PUBLISH:-auto}"
		echo "# скорость и память сервера, см. INSTALL.md; без них работают значения по умолчанию:"
		echo "# XDRIVE_SEGMENT_BYTES=1048576"
		echo "# XDRIVE_CONCURRENCY=16"
		echo "# XRAY_XDRIVE_WINDOW_BYTES=33554432"
	} >"$tmp"
	chmod 600 "$tmp"
	mv -f "$tmp" "$CONF"
	say "Настройки записаны в $CONF"
}

bucket_ok() {
	say "Проверяю бакет: запись, чтение, удаление"
	S3BOOST_CONF=$CONF S3BOOST_XRAY=$PREFIX/xray "$BIN" check
}

# check_bucket 0|1: 1 — настройки только что введены, и при ошибке их можно ввести заново
check_bucket() {
	local fresh=$1 try=1
	until bucket_ok; do
		if [ "$fresh" != 1 ] || [ "${XDRIVE_SERVICE:-s3}" = local ] || [ "$try" -ge 3 ] || ! have_tty; then
			bucket_failed
			return
		fi
		try=$((try + 1))
		warn "Бакет не прошёл проверку. Введите адрес и ключи ещё раз; регион был $S3_REGION."
		unset S3_URL S3_ENDPOINT S3_BUCKET S3_ACCESS_KEY S3_SECRET_KEY S3_REGION
		ask_s3 "$try"
		write_conf
	done
}

bucket_failed() {
	[ "${S3BOOST_SKIP_CHECK:-0}" = 1 ] && { warn "Проверка не прошла, продолжаю (S3BOOST_SKIP_CHECK=1)"; return; }
	if have_tty; then
		local yes
		read -r -p "Бакет не прошёл проверку. Всё равно продолжить? [y/N] " yes </dev/tty
		case "$yes" in y | Y | д | Д) return ;; esac
	fi
	die "бакет не прошёл проверку; исправьте настройки: bash install.sh --reconfigure"
}

install_qrencode() {
	command -v qrencode >/dev/null && return
	say "Ставлю qrencode, чтобы показывать QR-код подписки"
	if command -v apt-get >/dev/null; then
		# на свежем VPS нет списка пакетов, а при загрузке его часто держит unattended-upgrades
		local apt=(apt-get -y -qq -o DPkg::Lock::Timeout=120)
		export DEBIAN_FRONTEND=noninteractive
		"${apt[@]}" install qrencode >/dev/null 2>&1 ||
			{ "${apt[@]}" update >/dev/null 2>&1 && "${apt[@]}" install qrencode >/dev/null 2>&1; } || true
	elif command -v dnf >/dev/null; then
		dnf install -y -q qrencode >/dev/null 2>&1 || true
	elif command -v yum >/dev/null; then
		yum install -y -q qrencode >/dev/null 2>&1 || true
	fi
	command -v qrencode >/dev/null ||
		warn "qrencode не поставился, QR-кода не будет (ссылка будет). Поставить вручную: apt-get update && apt-get install -y qrencode"
}

install_unit() {
	cat >"$UNIT" <<'EOF'
[Unit]
Description=s3-boost: XDRIVE over S3
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/local/bin/s3-boost run
Restart=always
RestartSec=5
RuntimeDirectory=s3-boost
RuntimeDirectoryMode=0700
Environment=GOMEMLIMIT=600MiB GOGC=50
MemoryMax=800M
CPUQuota=90%
TimeoutStopSec=10
NoNewPrivileges=yes
ProtectSystem=full
ProtectHome=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF
	systemctl daemon-reload
	systemctl enable s3-boost >/dev/null 2>&1
	systemctl restart s3-boost
}

uninstall() {
	systemctl disable --now s3-boost 2>/dev/null || true
	rm -f "$UNIT" "$BIN"
	rm -rf "$PREFIX"
	systemctl daemon-reload
	say "s3-boost удалён. Настройки, ключи и пользователи остались в $CONF_DIR, удалить: rm -rf $CONF_DIR"
}

usage() {
	cat <<'EOF'
Установка s3-boost (под root):
  install.sh                 установить или обновить; при первой установке спросит адрес
                             бакета и ключи, затем выдаст ссылку и QR-код
  install.sh --reconfigure   ввести адрес бакета и ключи заново
  install.sh --uninstall     удалить службу (настройки и пользователи остаются в /etc/s3-boost)
EOF
}

main() {
	local reconfigure=0 fresh=0
	case "${1:-}" in
		--uninstall) [ "$(id -u)" = 0 ] || die "нужен root"; uninstall; return ;;
		--reconfigure) reconfigure=1 ;;
		'') ;;
		*) usage; exit 2 ;;
	esac
	[ "$(id -u)" = 0 ] || die "нужен root"
	for c in curl awk systemctl install timeout od; do
		command -v "$c" >/dev/null || die "нет команды $c"
	done

	install_files
	configure "$reconfigure" && fresh=1
	check_bucket "$fresh"
	install_qrencode
	install_unit
	for _ in 1 2 3 4 5 6 7 8 9 10; do
		[ -S /run/s3-boost/api.sock ] && break
		sleep 1
	done
	systemctl is-active --quiet s3-boost || die "служба s3-boost не запустилась: journalctl -u s3-boost -n 30"
	say "Сервер запущен"

	if grep -q . "$CONF_DIR/users" 2>/dev/null; then
		# новая версия или новый бакет: конфиги пользователей пересобираются, ссылки те же
		say "Обновляю конфиги и подписки пользователей"
		"$BIN" user refresh
	elif [ "$fresh" = 1 ]; then
		"$BIN" user add ${FIRST_USER:+"$FIRST_USER"}
		say "Добавьте подписку в Happ: + → по ссылке или по QR-коду. Ещё пользователи: s3-boost user add"
	fi
	cat <<EOF

Пользователи:  s3-boost user add [ИМЯ] | user del ИМЯ | user list | user show ИМЯ
Состояние:     s3-boost status        Журнал: journalctl -u s3-boost -f
EOF
}

# запуск файлом или через curl | bash; при source только объявляет функции
if [ -z "${BASH_SOURCE[0]:-}" ] || [ "${BASH_SOURCE[0]}" = "$0" ]; then
	main "$@"
fi

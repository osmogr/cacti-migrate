#!/usr/bin/env bash
#
# cacti-migrate.sh - move an Ubuntu-packaged Cacti install to the latest
# upstream source release.
#
#   check     Preflight only. Changes nothing.
#   migrate   Back up, deploy the source release, move data, upgrade the DB,
#             repoint cron and Apache. Rolls itself back if a step fails.
#   rollback  Return to the packaged install (only before "cleanup").
#   cleanup   Purge the old Ubuntu packages without losing the database,
#             logs or the edited config files. Run once you are satisfied.
#
# Run "cacti-migrate.sh --help" for options.

set -Eeuo pipefail
shopt -s inherit_errexit nullglob
umask 022
export LC_ALL=C.UTF-8
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# --------------------------------------------------------------------------
# Defaults (override with options)
# --------------------------------------------------------------------------
INSTALL_DIR=/var/www/html/cacti
RRA_DIR=           # empty = plain directory inside INSTALL_DIR
BACKUP_ROOT=/var/backups/cacti-migration
TARGET_VERSION=
TARBALL=
TARBALL_SHA256=
SPINE_MODE=auto
ASSUME_YES=0
UPGRADE_PLUGINS=0
POLLER_WAIT=900     # seconds to wait for a running poller/spine; override with --poller-wait

readonly CACTI_REPO=https://github.com/Cacti/cacti
readonly SPINE_REPO=https://github.com/Cacti/spine
readonly PLUGIN_REPO_BASE=https://github.com/Cacti/plugin_
readonly SPINE_PREFIX=/usr/local/spine
readonly WEB_USER=www-data
readonly WEB_GROUP=www-data
readonly MIN_PHP=8.1.0

# Ubuntu package layout
readonly PKG_BASE=/usr/share/cacti
readonly PKG_SITE=/usr/share/cacti/site
readonly PKG_VAR=/var/lib/cacti
readonly PKG_LOG=/var/log/cacti
readonly PKG_CONFIG=/etc/cacti/debian.php
readonly DBC_CONFIG=/etc/dbconfig-common/cacti.conf
readonly APACHE_CONF=/etc/apache2/conf-available/cacti.conf
readonly CRON_FILE=/etc/cron.d/cacti
readonly LOGROTATE_FILE=/etc/logrotate.d/cacti
# Named so that it loads after cacti.conf and wins
readonly MAINT_CONF=/etc/apache2/conf-enabled/zz-cacti-migration.conf

# Runtime state
BACKUP_DIR=
LOG_FILE=/dev/null
WORK_DIR=
CUTOVER=0          # poller/web are paused; a failure must restore service
RRA_SRC=           # where the packaged install keeps its RRD files
RRA_IN_PLACE=0     # new install shares RRA_SRC; nothing is copied
DB_TOUCHED=0       # database was modified; a failure must restore the dump
DEPLOYED=0         # INSTALL_DIR was created by this run
CLEANUP_ACTIVE=0   # package purge in progress; a failure must put files back
WARNINGS=()

# --------------------------------------------------------------------------
# Output helpers. Command output goes to the log file, not the terminal.
# --------------------------------------------------------------------------
say()  { printf '%s\n' "$*"; printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$LOG_FILE"; }
step() { say ""; say "==> $*"; }
info() { say "    $*"; }
warn() { say "    WARNING: $*"; WARNINGS+=("$*"); }
die()  { say "ERROR: $*" >&2; exit 1; }

# Run a command with its output sent to the log
run() {
	printf '%s + %s\n' "$(date '+%F %T')" "$*" >>"$LOG_FILE"
	# fd 9 is the lock; do not leak it into daemons that get restarted
	"$@" >>"$LOG_FILE" 2>&1 </dev/null 9>&-
}

confirm() {
	[ "$ASSUME_YES" -eq 1 ] && return 0
	[ -t 0 ] || die "No terminal to confirm on. Re-run with --yes."
	local reply
	read -r -p "$1 [y/N] " reply
	[[ $reply =~ ^[Yy]([Ee][Ss])?$ ]] || die "Aborted by user. Nothing further was changed."
}

usage() {
	cat <<EOF
Usage: sudo $0 [check|migrate|rollback|cleanup] [options]

Options:
  --install-dir DIR   Where to put the source install (default: $INSTALL_DIR)
  --rra-dir DIR       Keep RRD files here and symlink <install-dir>/rra to it.
                      If they are already there, they are used in place;
                      otherwise they are copied there (DIR must be empty).
                      Default: if the packaged rra directory is a link to
                      other storage, such as /opt/cacti-rrd, keep using that
                      storage in place. If not, copy to <install-dir>/rra.
                      Pass <install-dir>/rra to copy linked files back in.
  --backup-root DIR   Where backups go (default: $BACKUP_ROOT)
  --version X.Y.Z     Install this release instead of the newest one
  --tarball FILE      Use a local Cacti release tarball instead of GitHub
  --tarball-sha256 H  Verify --tarball against this SHA-256 sum before using it
  --spine MODE        auto  = build spine if cacti-spine is installed (default)
                      build = always build it
                      skip  = never build it
  --poller-wait SECS  How long to wait for a running poller/spine to finish
                      before giving up (default: $POLLER_WAIT)
  --upgrade-plugins   Also upgrade installed plugins (thold, monitor, etc.)
                      to their latest tagged release from Cacti's own GitHub
                      org. Unrecognized or custom plugins are left as they are.
  -y, --yes           Do not ask for confirmation
  -h, --help          Show this help

With no command, "check" is run.
EOF
}

# --------------------------------------------------------------------------
# Small utilities
# --------------------------------------------------------------------------
ver_ge() { [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" = "$1" ]; }

pkg_installed() {
	[ "$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null || true)" = installed ]
}

nearest_dir() {
	local d=$1
	while [ ! -d "$d" ]; do d=$(dirname "$d"); done
	printf '%s\n' "$d"
}

# Size in KiB; the trailing slash follows a symlinked directory
kib() { if [ -d "$1" ]; then du -sk "$1/" | cut -f1; else echo 0; fi; }

in_package_dir() {
	case "$1/" in "$PKG_BASE"/*|"$PKG_VAR"/*|"$PKG_LOG"/*) return 0 ;; esac
	return 1
}

# Work out where RRD files are now and where the new install should use them.
# Only links inside the package's own directories are followed, so if the admin
# made /opt/cacti-rrd itself a link, that name is kept.
resolve_rra() {
	local p=$PKG_SITE/rra target hops=0
	while in_package_dir "$p" && [ -L "$p" ]; do
		target=$(readlink "$p")
		[[ $target == /* ]] || target=$(dirname "$p")/$target
		p=$(realpath -ms "$target")
		hops=$((hops + 1))
		[ "$hops" -le 20 ] || die "Too many links while resolving $PKG_SITE/rra"
	done
	# A parent such as /var/lib/cacti can be the link instead
	if in_package_dir "$p" && ! in_package_dir "$(readlink -m "$p")"; then p=$(readlink -m "$p"); fi
	RRA_SRC=$p
	[ -d "$RRA_SRC" ] || die "RRD storage $RRA_SRC does not exist. Is its filesystem mounted?"

	if [ "$RRA_DIR" = "$INSTALL_DIR/rra" ]; then
		RRA_DIR=
	elif [ -z "$RRA_DIR" ] && ! in_package_dir "$RRA_SRC"; then
		RRA_DIR=$RRA_SRC
	fi
	if [ -n "$RRA_DIR" ] && [ "$RRA_DIR" -ef "$RRA_SRC" ]; then RRA_IN_PLACE=1; fi
}

# Old path => new path, most specific first. Used for files and the DB.
path_map() {
	printf '%s\t%s\n' \
		"$PKG_SITE/log"      "$PKG_LOG" \
		"$PKG_SITE"          "$INSTALL_DIR" \
		"$PKG_BASE/cli"      "$INSTALL_DIR/cli" \
		"$PKG_BASE/resource" "$INSTALL_DIR/resource" \
		"$PKG_VAR/rra"       "$INSTALL_DIR/rra" \
		"$PKG_VAR/cache"     "$INSTALL_DIR/cache"
}

rewrite_paths_in_file() {
	local old new args=()
	while IFS=$'\t' read -r old new; do
		args+=(-e "s#${old//./\\.}#${new}#g")
	done < <(path_map)
	sed -i "${args[@]}" "$1"
}

as_web() { ( cd "$INSTALL_DIR" && runuser -u "$WEB_USER" -- "$@" ); }

apache_reload() {
	run apache2ctl configtest || return 1
	if [ -d /run/systemd/system ]; then
		systemctl is-active --quiet apache2 || return 0
		run systemctl reload apache2
	elif pgrep -x apache2 >/dev/null; then
		run apache2ctl graceful
	fi
}

# --------------------------------------------------------------------------
# Database helpers
# --------------------------------------------------------------------------
load_db_config() {
	local config=$1
	DB_CNF=$WORK_DIR/client.cnf
	( umask 077; : >"$DB_CNF" )

	# Let PHP read the PHP config, and write a client option file so that the
	# password never appears on a command line.
	DB_NAME=$(php -r '
		include $argv[1];
		$q = function ($v) { return "\"" . addcslashes((string) $v, "\\\"") . "\""; };
		$o = "[client]\n";
		$o .= "host="     . $q(empty($database_hostname) ? "localhost" : $database_hostname) . "\n";
		$o .= "user="     . $q($database_username) . "\n";
		$o .= "password=" . $q($database_password) . "\n";
		$o .= "port="     . (int) (empty($database_port) ? 3306 : $database_port) . "\n";
		if (!empty($database_ssl)) {
			foreach (array("ca", "cert", "key") as $k) {
				$n = "database_ssl_" . $k;
				if (!empty($$n)) { $o .= "ssl-$k=" . $q($$n) . "\n"; }
			}
		}
		file_put_contents($argv[2], $o);
		fwrite(STDOUT, $database_default);
	' "$config" "$DB_CNF" 2>>"$LOG_FILE" | tail -n1)
	POLLER_ID=$(php -r 'include $argv[1]; fwrite(STDOUT, (string) (isset($poller_id) ? $poller_id : 1));' "$config" 2>/dev/null | tail -n1)
	URL_PATH=$(php -r 'include $argv[1]; fwrite(STDOUT, isset($url_path) ? $url_path : "/cacti/");' "$config" 2>/dev/null | tail -n1)

	[[ $DB_NAME =~ ^[A-Za-z0-9_\$-]+$ ]] || die "Could not read a database name from $config"

	MYSQL_BIN=$(command -v mariadb || command -v mysql) || die "No mysql/mariadb client found."
	DUMP_BIN=$(command -v mariadb-dump || command -v mysqldump) || die "No mysqldump/mariadb-dump found."
}

sql() { "$MYSQL_BIN" --defaults-file="$DB_CNF" -N -B "$DB_NAME" -e "$1" 2>>"$LOG_FILE"; }

db_dump() {
	local opts=(--single-transaction --quick --no-tablespaces --hex-blob --default-character-set=utf8mb4)
	local help
	help=$("$DUMP_BIN" --help 2>/dev/null || true)
	# MySQL-only options that otherwise break or pollute dumps
	[[ $help == *--column-statistics* ]] && opts+=(--column-statistics=0)
	[[ $help == *--set-gtid-purged* ]] && opts+=(--set-gtid-purged=OFF)
	"$DUMP_BIN" --defaults-file="$DB_CNF" "${opts[@]}" "$@" "$DB_NAME" 2>>"$LOG_FILE"
}

db_dump_to() {
	( umask 077; db_dump | gzip -c >"$1" )
	[ "$(zcat "$1" | tail -n 5 | grep -c 'Dump completed')" -ge 1 ] \
		|| die "Database dump $1 is incomplete. See $LOG_FILE"
}

db_restore() {
	local dump=$1 table
	gzip -t "$dump" || return 1
	# Drop everything first so tables created by the upgrade do not linger
	{
		echo 'SET FOREIGN_KEY_CHECKS=0;'
		sql "SELECT table_name FROM information_schema.tables
		     WHERE table_schema = DATABASE() AND table_type = 'BASE TABLE'" |
		while IFS= read -r table; do printf 'DROP TABLE IF EXISTS `%s`;\n' "$table"; done
	} | "$MYSQL_BIN" --defaults-file="$DB_CNF" "$DB_NAME" >>"$LOG_FILE" 2>&1 || return 1
	zcat "$dump" | "$MYSQL_BIN" --defaults-file="$DB_CNF" --default-character-set=utf8mb4 "$DB_NAME" >>"$LOG_FILE" 2>&1
}

db_table_count() {
	sql "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = DATABASE()"
}

# --------------------------------------------------------------------------
# Poller and web pause / resume
# --------------------------------------------------------------------------
wait_for_poller() {
	local waited=0 limit=${1:-$POLLER_WAIT}
	# Anchored to the executable so an editor or shell that merely mentions
	# these paths is not mistaken for a poller
	local pattern="^([^ ]*/)?(php[0-9.]*( -[^ ]+)* (${PKG_SITE}|${INSTALL_DIR})/[^ ]*\\.php|spine)( |\$)"
	while pgrep -f "$pattern" >/dev/null; do
		[ "$waited" -eq 0 ] && info "Waiting for running poller processes to finish:" && info "  $(pgrep -af "$pattern" | head -n 3 | cut -c1-120)"
		[ "$waited" -ge "$limit" ] && return 1
		sleep 5
		waited=$((waited + 5))
	done
}

maintenance_on() {
	cat >"$MAINT_CONF" <<EOF
# Temporary block written by cacti-migrate.sh. Safe to delete.
<Directory $PKG_SITE>
	Require all denied
</Directory>
<Directory $INSTALL_DIR>
	Require all denied
</Directory>
EOF
	apache_reload || die "Apache configuration test failed. See $LOG_FILE"
}

maintenance_off() { rm -f "$MAINT_CONF"; apache_reload; }

# --------------------------------------------------------------------------
# State kept with each backup so rollback/cleanup can find their way
# --------------------------------------------------------------------------
save_state() {
	{
		printf 'STATE_STATUS=%q\n' "$1"
		printf 'STATE_INSTALL_DIR=%q\n' "$INSTALL_DIR"
		printf 'STATE_RRA_DIR=%q\n' "$RRA_DIR"
		printf 'STATE_RRA_IN_PLACE=%q\n' "$RRA_IN_PLACE"
		printf 'STATE_OLD_VERSION=%q\n' "$OLD_VERSION"
		printf 'STATE_NEW_VERSION=%q\n' "$TARGET_VERSION"
	} >"$BACKUP_DIR/state"
}

load_state() {
	[ -L "$BACKUP_ROOT/latest" ] || die "No migration found under $BACKUP_ROOT"
	BACKUP_DIR=$(readlink -f "$BACKUP_ROOT/latest")
	[ -r "$BACKUP_DIR/state" ] || die "$BACKUP_DIR has no state file; no completed migration to act on."
	# shellcheck disable=SC1091
	. "$BACKUP_DIR/state"
	INSTALL_DIR=$STATE_INSTALL_DIR
	RRA_DIR=$STATE_RRA_DIR
	RRA_IN_PLACE=${STATE_RRA_IN_PLACE:-0}
	OLD_VERSION=$STATE_OLD_VERSION
	TARGET_VERSION=$STATE_NEW_VERSION
	LOG_FILE=$BACKUP_DIR/migration.log
}

# --------------------------------------------------------------------------
# Restore the packaged install. Used by rollback and by the failure handler,
# so every step tolerates having nothing to do.
# --------------------------------------------------------------------------
restore_packaged_install() {
	local rc=0 aside

	rm -f "$CRON_FILE"
	wait_for_poller 60 || info "Poller still busy; continuing"

	if [ "$DB_TOUCHED" -eq 1 ]; then
		info "Restoring the database"
		if ! db_restore "$BACKUP_DIR/database.sql.gz"; then
			say "    DATABASE RESTORE FAILED. Dump: $BACKUP_DIR/database.sql.gz"
			rc=1
		fi
	fi

	info "Restoring Apache, cron and logrotate files"
	cp -a "$BACKUP_DIR/files/apache-cacti.conf" "$APACHE_CONF" || rc=1
	[ ! -e "$BACKUP_DIR/files/logrotate-cacti" ] || cp -a "$BACKUP_DIR/files/logrotate-cacti" "$LOGROTATE_FILE" || rc=1

	if [ "$DEPLOYED" -eq 1 ] && [ -d "$INSTALL_DIR" ]; then
		aside="$INSTALL_DIR.rolledback-$(date +%Y%m%d-%H%M%S)"
		mv "$INSTALL_DIR" "$aside" && chown root:root "$aside" && chmod 0700 "$aside" || rc=1
		info "New install set aside (root only) at $aside"
	fi

	# Leave the poller and site paused if the database is not back
	if [ "$rc" -eq 0 ]; then
		[ ! -e "$BACKUP_DIR/files/cron-cacti" ] || cp -a "$BACKUP_DIR/files/cron-cacti" "$CRON_FILE" || rc=1
		maintenance_off || rc=1
	fi
	run apt-mark unhold cacti cacti-spine || true
	return "$rc"
}

on_exit() {
	local rc=$?
	trap - EXIT
	trap '' HUP INT TERM PIPE
	set +e
	if [ "$rc" -ne 0 ] && [ "$CUTOVER" -eq 1 ]; then
		say ""
		say "Migration failed. Putting the packaged install back."
		if restore_packaged_install; then
			say "Packaged Cacti is back in service. Details: $LOG_FILE"
		else
			say "AUTOMATIC ROLLBACK WAS INCOMPLETE. Cacti is still paused."
			say "Backups: $BACKUP_DIR   Log: $LOG_FILE"
		fi
	elif [ "$rc" -ne 0 ] && [ "$CLEANUP_ACTIVE" -eq 1 ]; then
		say "Cleanup failed. Restoring the saved config, logs and cron."
		cleanup_restore_files || say "RESTORE INCOMPLETE. Saved copies: $BACKUP_DIR/cleanup"
	elif [ "$rc" -ne 0 ] && [ "$LOG_FILE" != /dev/null ]; then
		say "Stopped. Log: $LOG_FILE"
	fi
	[ -z "$WORK_DIR" ] || rm -rf "$WORK_DIR"
	exit "$rc"
}

# --------------------------------------------------------------------------
# Preflight
# --------------------------------------------------------------------------
resolve_version() {
	if [ -n "$TARBALL" ]; then
		[ -r "$TARBALL" ] || die "Cannot read $TARBALL"
		if [ -n "$TARBALL_SHA256" ]; then
			local actual
			actual=$(sha256sum "$TARBALL" | cut -d' ' -f1)
			[ "$actual" = "${TARBALL_SHA256,,}" ] ||
				die "$TARBALL does not match --tarball-sha256 (got $actual)."
			info "Tarball checksum verified."
		fi
		mkdir -p "$WORK_DIR/tarball"
		tar -xzf "$TARBALL" -C "$WORK_DIR/tarball" --no-same-owner
		local vf
		vf=$(find "$WORK_DIR/tarball" -maxdepth 3 -path '*/include/cacti_version' -print -quit)
		[ -n "$vf" ] || die "$TARBALL does not look like a Cacti release."
		TARGET_VERSION=$(tr -d '[:space:]' <"$vf")
		SOURCE_DIR=$(dirname "$(dirname "$vf")")
	elif [ -z "$TARGET_VERSION" ]; then
		command -v git >/dev/null || die "git is needed to find the latest release: apt-get install git"
		TARGET_VERSION=$(git ls-remote --tags --refs "$CACTI_REPO" 2>>"$LOG_FILE" |
			sed -nE 's#.*refs/tags/release/([0-9]+\.[0-9]+\.[0-9]+)$#\1#p' | sort -V | tail -n1) || true
		[ -n "$TARGET_VERSION" ] || die "Could not read releases from $CACTI_REPO. Check network/proxy, or use --tarball."
	fi
	[[ $TARGET_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Unexpected version string: $TARGET_VERSION"
}

check_disk_space() {
	local rra data code dbkb need_backup need_rra bdir idir rdir
	rra=$(kib "$RRA_SRC")
	data=$(kib "$PKG_VAR/cache")
	code=$(( $(kib "$PKG_BASE") + $(kib "$PKG_LOG") + 400000 ))
	dbkb=$(sql "SELECT COALESCE(CEIL(SUM(data_length + index_length) / 1024), 0)
	            FROM information_schema.tables WHERE table_schema = DATABASE()")
	need_backup=$((rra + data + code + dbkb))
	need_rra=$rra
	[ "$RRA_IN_PLACE" -eq 0 ] || need_rra=0
	bdir=$(nearest_dir "$BACKUP_ROOT")
	idir=$(nearest_dir "$INSTALL_DIR")
	rdir=$(nearest_dir "${RRA_DIR:-$INSTALL_DIR}")

	info "RRD files: $((rra / 1024)) MiB, cache: $((data / 1024)) MiB, database: $((dbkb / 1024)) MiB"

	local dir dev avail need
	for dir in "$bdir" "$idir" "$rdir"; do
		dev=$(stat -c %d "$dir")
		avail=$(df --output=avail -k "$dir" | tail -n1 | tr -d ' ')
		need=0
		[ "$(stat -c %d "$bdir")" != "$dev" ] || need=$((need + need_backup))
		[ "$(stat -c %d "$rdir")" != "$dev" ] || need=$((need + need_rra))
		[ "$(stat -c %d "$idir")" != "$dev" ] || need=$((need + code + data))
		[ "$avail" -ge "$need" ] ||
			die "Not enough space on the filesystem holding $dir: need about $((need / 1024)) MiB, have $((avail / 1024)) MiB. Try --backup-root or --rra-dir."
	done
}

preflight() {
	step "Preflight checks"

	local cmd
	for cmd in dpkg-query php apache2ctl runuser gzip tar pgrep; do
		command -v "$cmd" >/dev/null || die "Required command not found: $cmd"
	done
	pkg_installed cacti || die "The Ubuntu cacti package is not installed."

	local f
	for f in "$PKG_CONFIG" "$APACHE_CONF" "$PKG_SITE/include/cacti_version"; do
		[ -e "$f" ] || die "Expected package file is missing: $f"
	done
	[ -e "$CRON_FILE" ] || die "$CRON_FILE is missing. Polling was changed by hand; restore it or migrate manually."
	! grep -q "$INSTALL_DIR" "$APACHE_CONF" || die "$APACHE_CONF already points at $INSTALL_DIR. Already migrated?"
	grep -q "$PKG_SITE" "$APACHE_CONF" || die "$APACHE_CONF does not reference $PKG_SITE, so it cannot be repointed safely."

	resolve_rra
	[[ $INSTALL_DIR =~ ^/[A-Za-z0-9._/-]+$ ]] || die "Unsupported characters in --install-dir"
	[[ -z $RRA_DIR || $RRA_DIR =~ ^/[A-Za-z0-9._/-]+$ ]] || die "Unsupported characters in the RRD directory path: $RRA_DIR"
	local d
	for d in "$INSTALL_DIR" "$RRA_DIR" "$BACKUP_ROOT"; do
		[ -n "$d" ] || continue
		if in_package_dir "$d" || in_package_dir "$(readlink -m "$d")"; then
			die "$d is inside a directory the package owns and purges."
		fi
	done
	case "$BACKUP_ROOT/" in "$INSTALL_DIR"/*) die "--backup-root must not be inside --install-dir" ;; esac
	case "$(readlink -m "$BACKUP_ROOT")/" in "$(readlink -m "$RRA_SRC")"/*) die "--backup-root must not be inside the RRD directory $RRA_SRC" ;; esac
	case "$RRA_DIR/" in "$INSTALL_DIR"/*) die "--rra-dir must be outside --install-dir (or exactly $INSTALL_DIR/rra)" ;; esac
	[ ! -e "$INSTALL_DIR" ] || [ -z "$(ls -A "$INSTALL_DIR")" ] || die "$INSTALL_DIR exists and is not empty."
	[ "$RRA_IN_PLACE" -eq 1 ] || [ -z "$RRA_DIR" ] || [ ! -e "$RRA_DIR" ] || [ -z "$(ls -A "$RRA_DIR")" ] || die "$RRA_DIR exists and is not empty."

	if [ "$RRA_IN_PLACE" -eq 1 ] && ! runuser -u "$WEB_USER" -- test -w "$RRA_DIR"; then
		die "$WEB_USER cannot write to $RRA_DIR. Fix its ownership or permissions first."
	fi

	load_db_config "$PKG_CONFIG"
	[ "$POLLER_ID" = 1 ] || die "This host is remote data collector $POLLER_ID. Upgrade the main server first; this script handles main servers only."

	OLD_VERSION=$(sql "SELECT cacti FROM version LIMIT 1") || die "Cannot query database $DB_NAME with the credentials in $PKG_CONFIG"
	resolve_version

	info "Installed: Cacti $OLD_VERSION (package $(dpkg-query -W -f='${Version}' cacti))"
	info "Target:    Cacti $TARGET_VERSION in $INSTALL_DIR"
	if [ "$RRA_IN_PLACE" -eq 1 ]; then
		info "RRD files: stay in $RRA_DIR (linked, not copied)"
	else
		info "RRD files: copied from $RRA_SRC to ${RRA_DIR:-$INSTALL_DIR/rra}"
	fi
	ver_ge "$TARGET_VERSION" "$OLD_VERSION" || die "Database is at $OLD_VERSION, newer than $TARGET_VERSION. Downgrades are not possible."

	local php_ver
	php_ver=$(php -r 'echo PHP_VERSION;')
	info "PHP:       $php_ver"
	if ver_ge "$TARGET_VERSION" 1.2.31 && ! ver_ge "$php_ver" "$MIN_PHP"; then
		die "Cacti $TARGET_VERSION needs PHP 8.1 or newer. Upgrade Ubuntu to 22.04 or later first, or pick an older --version."
	fi

	run apache2ctl configtest || die "Apache's configuration is already failing its own test. Fix that first (apache2ctl configtest)."
	check_disk_space

	if [ -d /run/systemd/system ] && systemctl is-active --quiet cactid 2>/dev/null; then
		die "A cactid service is running the poller. Stop and disable it before migrating."
	fi

	case "$SPINE_MODE" in
		auto)  if pkg_installed cacti-spine; then BUILD_SPINE=1; else BUILD_SPINE=0; fi ;;
		build) BUILD_SPINE=1 ;;
		skip)  BUILD_SPINE=0 ;;
		*)     die "--spine must be auto, build or skip" ;;
	esac
	if [ "$BUILD_SPINE" -eq 1 ]; then
		info "Spine:     will build $TARGET_VERSION into $SPINE_PREFIX"
	fi

	# Things that are fine to continue with but need a human afterwards
	local others remote plugins
	others=$(grep -rIl --exclude="$(basename "$MAINT_CONF")" "$PKG_SITE" /etc/apache2 2>/dev/null | grep -vxF "$APACHE_CONF" | grep -v '/conf-enabled/cacti.conf$' || true)
	[ -z "$others" ] || warn "Other Apache files reference $PKG_SITE and will NOT be edited: ${others//$'\n'/ }"
	others=$(grep -rIls "$PKG_BASE" /etc/crontab /etc/cron.d /etc/cron.daily /etc/cron.hourly /etc/cron.weekly /var/spool/cron/crontabs 2>/dev/null | grep -vxF "$CRON_FILE" || true)
	[ -z "$others" ] || warn "Other cron files reference $PKG_BASE and will NOT be edited: ${others//$'\n'/ }"
	remote=$(sql "SELECT COUNT(*) FROM poller WHERE id > 1")
	[ "$remote" = 0 ] || warn "$remote remote data collector(s) must also be upgraded to $TARGET_VERSION afterwards."
	plugins=$(sql "SELECT GROUP_CONCAT(CONCAT(directory, ' ', version) SEPARATOR ', ') FROM plugin_config")
	if [ -n "$plugins" ] && [ "$plugins" != NULL ]; then
		if [ "$UPGRADE_PLUGINS" -eq 1 ]; then
			warn "Plugins will be upgraded best-effort from github.com/Cacti/plugin_<name>; review the result afterward: $plugins"
		else
			warn "Plugins are copied as they are; check each supports $TARGET_VERSION, or re-run with --upgrade-plugins: $plugins"
		fi
	fi
}

# --------------------------------------------------------------------------
# Migrate: preparation (Cacti is still in service)
# --------------------------------------------------------------------------
install_dependencies() {
	step "Checking runtime packages"
	local want=(git rsync rrdtool snmp php-cli php-mysql php-snmp php-xml php-mbstring php-gd php-gmp php-ldap php-intl)
	# These arrived only because the cacti package pulled them in. Mark them
	# as wanted, or a later "apt autoremove" could take Apache or MariaDB away.
	local keep=(apache2 libapache2-mod-php php-fpm default-mysql-server mariadb-server mysql-server
		cron logrotate snmpd inetutils-ping iputils-ping fonts-dejavu-core fonts-dejavu-extra)
	local p missing=() present=()

	for p in "${want[@]}"; do
		if pkg_installed "$p"; then present+=("$p"); else missing+=("$p"); fi
	done
	for p in "${keep[@]}"; do
		if pkg_installed "$p"; then present+=("$p"); fi
	done
	if [ "$BUILD_SPINE" -eq 1 ]; then
		for p in build-essential autoconf automake libtool dos2unix help2man default-libmysqlclient-dev libssl-dev libsnmp-dev; do
			pkg_installed "$p" || missing+=("$p")
		done
	fi
	if [ "${#missing[@]}" -gt 0 ]; then
		info "Installing: ${missing[*]}"
		run apt-get update || die "apt-get update failed. See $LOG_FILE"
		run env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get install -y "${missing[@]}" ||
			die "Package installation failed. See $LOG_FILE"
	fi
	run apt-mark manual "${present[@]}"
}

fetch_source() {
	step "Fetching Cacti $TARGET_VERSION"
	if [ -z "$TARBALL" ]; then
		SOURCE_DIR=$WORK_DIR/cacti
		run git -c advice.detachedHead=false clone --depth 1 --branch "release/$TARGET_VERSION" "$CACTI_REPO" "$SOURCE_DIR" ||
			die "Could not clone release/$TARGET_VERSION. See $LOG_FILE"
	fi
	[ "$(tr -d '[:space:]' <"$SOURCE_DIR/include/cacti_version")" = "$TARGET_VERSION" ] ||
		die "The downloaded source is not version $TARGET_VERSION."
	rm -rf "$SOURCE_DIR/.git" "$SOURCE_DIR/.github"
}

build_spine() {
	[ "$BUILD_SPINE" -eq 1 ] || return 0
	step "Building spine $TARGET_VERSION"
	local src=$WORK_DIR/spine
	run git -c advice.detachedHead=false clone --depth 1 --branch "release/$TARGET_VERSION" "$SPINE_REPO" "$src" ||
		die "Could not clone spine release/$TARGET_VERSION. Use --spine skip to continue without it."
	(
		cd "$src"
		run ./bootstrap && run ./configure --prefix="$SPINE_PREFIX" && run make -j"$(nproc)" && run make install
	) || die "Spine build failed. See $LOG_FILE. Use --spine skip to continue without it."

	# Same raw-socket privilege the Ubuntu package grants, for ICMP pings
	run setcap cap_net_raw+ep "$SPINE_PREFIX/bin/spine" || warn "Could not set cap_net_raw on spine; ICMP host checks may fail."

	if [ -r /etc/cacti/spine.conf ]; then
		install -o root -g "$WEB_GROUP" -m 0640 /etc/cacti/spine.conf "$SPINE_PREFIX/etc/spine.conf"
	else
		install -o root -g "$WEB_GROUP" -m 0640 /dev/null "$SPINE_PREFIX/etc/spine.conf"
		php -r 'include $argv[1];
			printf("DB_Host %s\nDB_Database %s\nDB_User %s\nDB_Pass %s\nDB_Port %s\n",
				$database_hostname ?: "localhost", $database_default, $database_username,
				$database_password, $database_port ?: 3306);' "$PKG_CONFIG" | tail -n5 >"$SPINE_PREFIX/etc/spine.conf"
	fi
	info "$("$SPINE_PREFIX/bin/spine" --version | head -n1)"
}

# --------------------------------------------------------------------------
# Migrate: cutover (Cacti is paused; failures roll back)
# --------------------------------------------------------------------------
pause_service() {
	step "Pausing the poller and web interface"
	mkdir -p "$BACKUP_DIR/files"
	cp -a "$APACHE_CONF" "$BACKUP_DIR/files/apache-cacti.conf"
	cp -a "$CRON_FILE" "$BACKUP_DIR/files/cron-cacti"
	[ ! -e "$LOGROTATE_FILE" ] || cp -a "$LOGROTATE_FILE" "$BACKUP_DIR/files/logrotate-cacti"

	CUTOVER=1
	run apt-mark hold cacti
	! pkg_installed cacti-spine || run apt-mark hold cacti-spine
	rm -f "$CRON_FILE"
	maintenance_on
	wait_for_poller || die "Poller processes were still running after $POLLER_WAIT seconds."
}

make_backups() {
	step "Backing up to $BACKUP_DIR"
	info "Database"
	db_dump_to "$BACKUP_DIR/database.sql.gz"

	info "Config, code and logs"
	local paths=() p
	for p in etc/cacti etc/dbconfig-common/cacti.conf etc/apache2 usr/share/cacti usr/local/share/cacti var/log/cacti; do
		[ ! -e "/$p" ] || paths+=("$p")
	done
	tar -C / -czf "$BACKUP_DIR/files.tar.gz" "${paths[@]}" 2>>"$LOG_FILE"

	info "RRD files and cache (this is the slow part on large installs)"
	# Resolve the top level only: follow a relocated rra/ but keep inner links
	tar -C "$(readlink -f "$RRA_SRC")" -czf "$BACKUP_DIR/rra.tar.gz" . 2>>"$LOG_FILE"
	local d
	for d in cache csrf; do
		[ -d "$PKG_VAR/$d" ] || continue
		tar -C "$(readlink -f "$PKG_VAR/$d")" -czf "$BACKUP_DIR/$d.tar.gz" . 2>>"$LOG_FILE"
	done

	dpkg-query -W -f='${Package} ${Version}\n' >"$BACKUP_DIR/packages.txt"
	( cd "$BACKUP_DIR" && sha256sum ./*.gz >SHA256SUMS && sha256sum --quiet -c SHA256SUMS )
	info "Backup size: $(du -sh "$BACKUP_DIR" | cut -f1)"
}

set_php_var() {
	local file=$1 name=$2 value=$3
	if grep -qE "^[[:space:]]*\\\$${name}[[:space:]]*=" "$file"; then
		sed -i -E "s#^[[:space:]]*\\\$${name}[[:space:]]*=.*#\$$name = $value;#" "$file"
	else
		sed -i "0,/<?php/s##<?php\n\$$name = $value;#" "$file"
	fi
}

deploy_source() {
	step "Installing Cacti $TARGET_VERSION into $INSTALL_DIR"
	mkdir -p "$INSTALL_DIR"
	DEPLOYED=1
	cp -a "$SOURCE_DIR/." "$INSTALL_DIR/"
	chown -R root:root "$INSTALL_DIR"
	chmod 0755 "$INSTALL_DIR"

	info "config.php"
	local cfg=$INSTALL_DIR/include/config.php secret=$PKG_VAR/csrf/secret.php
	install -o root -g "$WEB_GROUP" -m 0640 "$PKG_CONFIG" "$cfg"
	rewrite_paths_in_file "$cfg"
	# /etc/logrotate.d/cacti keeps handling /var/log/cacti
	set_php_var "$cfg" disable_log_rotation true
	set_php_var "$cfg" path_csrf_secret "'$secret'"
	php -l "$cfg" >>"$LOG_FILE" 2>&1 || die "Generated config.php does not parse."

	# The release ships one fixed, public CSRF secret. Make sure this site has
	# its own, and that the shipped one cannot be used as a fallback.
	install -d -o root -g "$WEB_GROUP" -m 0770 "$PKG_VAR/csrf"
	if [ ! -s "$secret" ]; then
		head -c 32 /dev/urandom | sha256sum | cut -c1-64 | tr -d '\n' >"$secret"
		chown "$WEB_USER:$WEB_GROUP" "$secret"
		chmod 0640 "$secret"
	fi
	rm -f "$INSTALL_DIR/include/vendor/csrf/csrf-secret.php"
}

copy_custom_files() {
	step "Carrying over plugins, custom scripts, templates and themes"
	local owned=$WORK_DIR/owned found=$WORK_DIR/found f dest copied=0 differ=0
	{ dpkg-query -L cacti; if pkg_installed cacti-spine; then dpkg-query -L cacti-spine; fi; } | sort -u >"$owned"
	find "$PKG_BASE" \( -type f -o -type l \) | sort >"$found"

	while IFS= read -r f; do
		case "$f" in
			"$PKG_SITE"/*)     dest=$INSTALL_DIR${f#"$PKG_SITE"} ;;
			"$PKG_BASE"/cli/*|"$PKG_BASE"/resource/*) dest=$INSTALL_DIR${f#"$PKG_BASE"} ;;
			*) continue ;;
		esac
		if [ -e "$dest" ] || [ -L "$dest" ]; then
			if ! cmp -s "$f" "$dest"; then
				printf '%s\n' "$f" >>"$BACKUP_DIR/not-copied.txt"
				differ=$((differ + 1))
			fi
			continue
		fi
		# Create parents with the same owner and mode as the originals
		local rel=${dest#"$INSTALL_DIR"/} src_root=${f%"/${dest#"$INSTALL_DIR"/}"} part='' piece
		while IFS= read -r piece; do
			[ -n "$piece" ] || continue
			part=$part/$piece
			[ -d "$INSTALL_DIR$part" ] || {
				mkdir "$INSTALL_DIR$part"
				chown --reference="$src_root$part" "$INSTALL_DIR$part"
				chmod --reference="$src_root$part" "$INSTALL_DIR$part"
			}
		done < <(dirname "$rel" | grep -vx '\.' | tr '/' '\n')
		if [ -L "$f" ] && [ -e "$f" ]; then
			ln -s "$(readlink -f "$f")" "$dest"
		else
			cp -a "$f" "$dest"
		fi
		printf '%s\n' "$dest" >>"$BACKUP_DIR/copied-custom-files.txt"
		copied=$((copied + 1))
	done < <(comm -13 "$owned" "$found")

	info "$copied custom file(s) copied"
	[ "$differ" -eq 0 ] || warn "$differ custom file(s) clash with files in the new release and were not copied. List: $BACKUP_DIR/not-copied.txt"

	# Packaged files someone edited in place: keep upstream's, tell the admin
	{ dpkg -V cacti 2>/dev/null || true; } | awk -v b="$PKG_BASE/" 'index($NF, b) == 1 && $1 != "missing" {print $NF}' >"$BACKUP_DIR/locally-modified.txt"
	if [ -s "$BACKUP_DIR/locally-modified.txt" ]; then
		warn "$(wc -l <"$BACKUP_DIR/locally-modified.txt") packaged file(s) had local edits that were NOT carried over. List: $BACKUP_DIR/locally-modified.txt"
	fi
}

copy_data() {
	step "Setting up RRD files and cache"
	local rra=$INSTALL_DIR/rra
	if [ -n "$RRA_DIR" ]; then
		[ "$RRA_IN_PLACE" -eq 1 ] || mkdir -p "$RRA_DIR"
		rm -rf "$rra"
		ln -s "$RRA_DIR" "$rra"
	fi
	if [ "$RRA_IN_PLACE" -eq 0 ]; then
		run rsync -a "$RRA_SRC/" "$rra/" || die "RRD copy failed. See $LOG_FILE"
		chown -R "$WEB_USER:$WEB_GROUP" "$rra/"
	fi
	run rsync -a --ignore-existing "$PKG_VAR/cache/" "$INSTALL_DIR/cache/" || die "Cache copy failed. See $LOG_FILE"

	local before after
	before=$(find "$RRA_SRC/" -name '*.rrd' | wc -l)
	after=$(find "$rra/" -name '*.rrd' | wc -l)
	[ "$before" -eq "$after" ] || die "RRD count mismatch: $before before, $after after."
	if [ "$RRA_IN_PLACE" -eq 1 ]; then
		info "$rra -> $RRA_DIR ($after RRD file(s), left where they are)"
	else
		info "$after RRD file(s) copied to ${RRA_DIR:-$rra}"
	fi

	chown -R "$WEB_USER:$WEB_GROUP" "$INSTALL_DIR/cache" "$INSTALL_DIR/log"
	mkdir -p "$PKG_LOG"
	# The package can leave poller-error.log owned by root, which makes the
	# cron job unable to append to it.
	chown "$WEB_USER:$WEB_GROUP" "$PKG_LOG" "$PKG_LOG"/*.log
}

upgrade_database() {
	step "Upgrading the database from $OLD_VERSION to $TARGET_VERSION"
	DB_TOUCHED=1
	run as_web php cli/upgrade_database.php || die "Database upgrade failed. See $LOG_FILE"
	# The upgrade tool exits 0 even when it gives up, so check the result
	local now
	now=$(sql "SELECT cacti FROM version LIMIT 1")
	[ "$now" = "$TARGET_VERSION" ] || die "Database is at '$now' after the upgrade, expected $TARGET_VERSION. See $LOG_FILE"

	info "Rewriting stored file paths"
	local old new target table col
	for target in settings.value data_input.input_string data_input_data.value \
		data_template_data.data_source_path snmp_query.xml_path snmpagent_mibs.file; do
		table=${target%%.*} col=${target##*.}
		while IFS=$'\t' read -r old new; do
			sql "UPDATE \`$table\` SET \`$col\` = REPLACE(\`$col\`, '$old', '$new') WHERE \`$col\` LIKE '%$old%'"
		done < <(path_map)
	done
	if [ "$BUILD_SPINE" -eq 1 ]; then
		sql "REPLACE INTO settings (name, value) VALUES
			('path_spine', '$SPINE_PREFIX/bin/spine'),
			('path_spine_config', '$SPINE_PREFIX/etc/spine.conf')"
	fi

	info "Rebuilding the poller cache"
	run as_web php cli/rebuild_poller_cache.php || die "Poller cache rebuild failed. See $LOG_FILE"

	# Look for old paths in places this script does not know, such as plugins
	local left
	left=$(db_dump --no-create-info --skip-extended-insert --ignore-table="$DB_NAME.poller_output" --ignore-table="$DB_NAME.poller_output_boost" |
		awk -v a="$PKG_BASE/" -v b="$PKG_VAR/rra" -v c="$PKG_VAR/cache" \
			'/^INSERT INTO/ && (index($0, a) || index($0, b) || index($0, c)) {n[$3]++}
			 END {for (t in n) printf "%s (%d) ", t, n[t]}')
	[ -z "$left" ] || warn "Old package paths remain in these tables, review them: $left"
}

# One plugin: fetch its latest tagged release from Cacti/plugin_<dir> and try
# to finish the upgrade through cli/plugin_manage.php. Nothing here is fatal
# to the migration: any step that doesn't work either leaves the plugin on
# its old, already-copied files, or leaves it disabled on the new files
# pending a manual finish in the UI, and only ever adds a warning.
upgrade_one_plugin() {
	local dir=$1 old_ver=$2 repo="${PLUGIN_REPO_BASE}${dir}"

	if ! git ls-remote "$repo" >/dev/null 2>>"$LOG_FILE"; then
		info "$dir: no $repo repo found; left as installed ($old_ver)."
		return 0
	fi

	local tag new_ver
	tag=$(git ls-remote --tags --refs "$repo" 2>>"$LOG_FILE" |
		sed -nE 's#.*refs/tags/(v[0-9]+\.[0-9]+(\.[0-9]+)?)$#\1#p' | sort -V | tail -n1)
	if [ -z "$tag" ]; then
		warn "$dir: could not find a release tag in $repo; left as installed ($old_ver)."
		return 0
	fi
	new_ver=${tag#v}
	if [ "$new_ver" = "$old_ver" ]; then
		info "$dir: already at the latest release ($old_ver)."
		return 0
	fi

	local src=$WORK_DIR/plugin-$dir
	if ! run git -c advice.detachedHead=false clone --depth 1 --branch "$tag" "$repo" "$src"; then
		warn "$dir: could not fetch $tag from $repo; left as installed ($old_ver)."
		return 0
	fi
	rm -rf "$src/.git"

	local compat
	compat=$(sed -nE 's/^[[:space:]]*compat[[:space:]]*=[[:space:]]*([0-9.]+).*/\1/p' "$src/INFO" 2>/dev/null | head -n1)
	if [ -n "$compat" ] && ! ver_ge "$TARGET_VERSION" "$compat"; then
		warn "$dir $new_ver declares it needs Cacti $compat or newer, but the target is $TARGET_VERSION. Installing anyway; test it."
	fi

	info "$dir: $old_ver -> $new_ver"
	local dest=$INSTALL_DIR/plugins/$dir aside=$WORK_DIR/plugin-$dir.old
	if [ -e "$dest" ] && ! mv "$dest" "$aside"; then
		warn "$dir: could not move the current plugin aside; left as installed ($old_ver)."
		return 0
	fi
	if ! mv "$src" "$dest" || ! chown -R "$WEB_USER:$WEB_GROUP" "$dest"; then
		warn "$dir: could not install $new_ver's files; restoring the previous version."
		rm -rf "$dest"
		[ ! -e "$aside" ] || mv "$aside" "$dest"
		return 0
	fi

	run as_web php cli/plugin_manage.php --plugin="$dir" --disable || true
	if ! run as_web php cli/plugin_manage.php --plugin="$dir" --upgrade; then
		warn "$dir: files are now $new_ver, but the --upgrade step isn't supported here. Finish it in Console > Utilities > Plugin Management."
	fi
	if ! run as_web php cli/plugin_manage.php --plugin="$dir" --enable; then
		warn "$dir: files are now $new_ver but could not be re-enabled automatically. Finish it in Console > Utilities > Plugin Management."
		return 0
	fi
	info "$dir: re-enabled at $new_ver"

	local final_ver
	final_ver=$(sql "SELECT version FROM plugin_config WHERE directory = '$dir'")
	[ "$final_ver" = "$new_ver" ] ||
		warn "$dir: files are now $new_ver but Cacti still records '$final_ver'. Finish it in Console > Utilities > Plugin Management."
}

upgrade_plugins() {
	[ "$UPGRADE_PLUGINS" -eq 1 ] || return 0
	step "Upgrading plugins to their latest release"

	if [ ! -r "$INSTALL_DIR/cli/plugin_manage.php" ]; then
		warn "cli/plugin_manage.php is not part of this release; skipping plugin upgrades. Use Console > Utilities > Plugin Management by hand."
		return 0
	fi

	local dir old_ver count=0
	while IFS=$'\t' read -r dir old_ver; do
		[ -n "$dir" ] || continue
		count=$((count + 1))
		if [[ ! $dir =~ ^[A-Za-z0-9_.-]+$ ]]; then
			warn "Plugin directory '$dir' has unexpected characters; left as installed ($old_ver)."
			continue
		fi
		upgrade_one_plugin "$dir" "$old_ver" ||
			warn "$dir: the upgrade step failed unexpectedly; left as installed ($old_ver). See $LOG_FILE."
	done < <(sql "SELECT directory, version FROM plugin_config")
	[ "$count" -gt 0 ] || info "No plugins installed."
}

update_configs() {
	step "Updating Apache, cron and logrotate"
	rewrite_paths_in_file "$APACHE_CONF"
	sed -i '/^# BEGIN cacti-migrate/,/^# END cacti-migrate/d' "$APACHE_CONF"
	cat >>"$APACHE_CONF" <<EOF
# BEGIN cacti-migrate
# The source layout keeps data, command line tools, and the setup wizard
# under the web root. None of these need to be reachable from a browser;
# "install" in particular should stay blocked (or be deleted) per upstream's
# own security guidance.
<DirectoryMatch "^$INSTALL_DIR/(cache|cli|contrib|docs|install|log|resource|rra|scripts|service|tests)(/|\$)">
	Require all denied
</DirectoryMatch>
<Directory $INSTALL_DIR>
	<FilesMatch "\.(sql|dist|md|lock)\$">
		Require all denied
	</FilesMatch>
</Directory>
# END cacti-migrate
EOF
	run apache2ctl configtest || die "Apache rejected the updated cacti.conf. See $LOG_FILE"
	[ -e /etc/apache2/conf-enabled/cacti.conf ] || warn "cacti.conf is not enabled in Apache (it was not before either): a2enconf cacti"
	info "$APACHE_CONF now serves $INSTALL_DIR"

	# Prepared here, put live by resume_service
	cp -a "$BACKUP_DIR/files/cron-cacti" "$WORK_DIR/cron"
	rewrite_paths_in_file "$WORK_DIR/cron"
	[ ! -e "$LOGROTATE_FILE" ] || rewrite_paths_in_file "$LOGROTATE_FILE"
}

test_poller() {
	step "Running one poller cycle"
	local before after
	before=$(sql "SELECT COALESCE(MAX(total_polls), 0) FROM poller WHERE id = 1")
	run as_web timeout 600 php poller.php --force || warn "The test poll returned an error. See $LOG_FILE"
	after=$(sql "SELECT COALESCE(MAX(total_polls), 0) FROM poller WHERE id = 1")
	if [ "$after" -gt "$before" ]; then
		info "Poller completed"
	else
		warn "The test poll did not record a completed cycle. Check $PKG_LOG/cacti.log"
	fi
}

resume_service() {
	step "Returning Cacti to service"
	install -o root -g root -m 0644 "$WORK_DIR/cron" "$CRON_FILE"
	maintenance_off || die "Apache would not reload. See $LOG_FILE"

	local code
	if command -v curl >/dev/null; then
		sleep 1
		code=$(curl -ksL --max-redirs 5 --max-time 30 -o "$WORK_DIR/page" -w '%{http_code}' "http://127.0.0.1${URL_PATH%/}/index.php" || true)
		if [ "$code" = 200 ] && grep -qi cacti "$WORK_DIR/page"; then
			info "Web interface answers on ${URL_PATH%/}/"
		else
			warn "http://127.0.0.1${URL_PATH%/}/ returned HTTP ${code:-none}. Normal if Cacti is on a named virtual host; check in a browser."
		fi
	fi
}

cmd_migrate() {
	BACKUP_DIR=$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)
	mkdir -p "$BACKUP_DIR"
	chmod 0700 "$BACKUP_ROOT" "$BACKUP_DIR"
	LOG_FILE=$BACKUP_DIR/migration.log
	: >"$LOG_FILE"

	preflight
	confirm "Migrate now? Polling and the web interface pause while data is copied."

	install_dependencies
	fetch_source
	build_spine

	pause_service
	make_backups
	deploy_source
	copy_custom_files
	copy_data
	upgrade_database
	upgrade_plugins
	update_configs
	test_poller
	resume_service

	save_state migrated
	ln -sfn "$BACKUP_DIR" "$BACKUP_ROOT/latest"
	CUTOVER=0

	step "Done: Cacti $TARGET_VERSION is running from $INSTALL_DIR"
	info "Backup and log: $BACKUP_DIR"
	info "The Ubuntu package is still installed, held and idle, so you can go back."
	info "  Undo:              $0 rollback"
	info "  Remove package:    $0 cleanup"
	info "Do NOT run 'apt purge cacti' yourself; it deletes cacti.conf, the cron job and logs."
	print_warnings
}

print_warnings() {
	[ "${#WARNINGS[@]}" -gt 0 ] || return 0
	say ""
	say "Needs your attention:"
	local w
	for w in "${WARNINGS[@]}"; do say "  - $w"; done
}

# --------------------------------------------------------------------------
# Rollback
# --------------------------------------------------------------------------
cmd_rollback() {
	load_state
	[ "$STATE_STATUS" = migrated ] || die "Nothing to roll back (state: $STATE_STATUS). After cleanup, restore by hand from $BACKUP_DIR."
	pkg_installed cacti || die "The cacti package is gone. Restore by hand from $BACKUP_DIR."
	say "This returns to packaged Cacti $OLD_VERSION as it was when the backup was taken:"
	say "  $BACKUP_DIR"
	if [ "$RRA_IN_PLACE" -eq 1 ]; then
		say "Settings changed since then will not carry back."
		say "RRD files in $RRA_DIR are shared by both installs and are left as they are."
	else
		say "Settings and graph data recorded since then will not carry back."
	fi
	confirm "Roll back?"

	load_db_config "$PKG_CONFIG"
	gzip -t "$BACKUP_DIR/database.sql.gz" || die "The database dump is damaged. Not touching anything."
	step "Rolling back"
	maintenance_on
	DB_TOUCHED=1
	DEPLOYED=1
	restore_packaged_install || die "Rollback incomplete; Cacti is still paused. See $LOG_FILE"
	save_state rolledback
	step "Packaged Cacti $OLD_VERSION is back in service"
}

# --------------------------------------------------------------------------
# Cleanup: purge the packages but keep what the new install uses
# --------------------------------------------------------------------------
cleanup_restore_files() {
	local s=$BACKUP_DIR/cleanup rc=0
	cp -a "$s/apache-cacti.conf" "$APACHE_CONF" || rc=1
	[ ! -e "$s/logrotate-cacti" ] || cp -a "$s/logrotate-cacti" "$LOGROTATE_FILE" || rc=1
	mkdir -p "$PKG_LOG" "$PKG_VAR/csrf" || rc=1
	cp -a "$s/log/." "$PKG_LOG/" || rc=1
	cp -a "$s/csrf/." "$PKG_VAR/csrf/" || rc=1
	if [ ! -d /etc/cacti ] && [ -d "$s/etc-cacti" ]; then cp -a "$s/etc-cacti" /etc/cacti || rc=1; fi
	run a2enconf cacti || rc=1
	cp -a "$s/cron-cacti" "$CRON_FILE" || rc=1
	maintenance_off || rc=1
	return "$rc"
}

cmd_cleanup() {
	load_state
	[ "$STATE_STATUS" = migrated ] || die "Nothing to clean up (state: $STATE_STATUS)."
	grep -q "$INSTALL_DIR" "$APACHE_CONF" || die "$APACHE_CONF does not point at $INSTALL_DIR. Not removing the package."
	load_db_config "$INSTALL_DIR/include/config.php"
	[ "$(sql "SELECT cacti FROM version LIMIT 1")" = "$TARGET_VERSION" ] || warn "Database version differs from the migrated version."

	local pkgs=(cacti) removed extra
	if pkg_installed cacti-spine; then
		pkgs+=(cacti-spine)
		if [ "$(sql "SELECT COUNT(*) FROM settings WHERE name = 'path_spine' AND value = '/usr/sbin/spine'")" != 0 ] &&
			[ "$(sql "SELECT COUNT(*) FROM settings WHERE name = 'poller_type' AND value = '2'")" != 0 ]; then
			die "Cacti still polls with the packaged /usr/sbin/spine, which this would remove. Install spine from source first."
		fi
	fi

	# The purge runs rm -rf on these directories, and rm crosses mounts
	local mounts
	mounts=$(awk -v v="$PKG_VAR/" -v b="$PKG_BASE/" 'index($5, v) == 1 || index($5, b) == 1 {print $5}' /proc/self/mountinfo)
	[ -z "$mounts" ] || die "Mounted under a directory the purge deletes: ${mounts//$'\n'/ }. Unmount (and remove from fstab) first, or its files will be erased."
	if [ -n "$RRA_DIR" ] && in_package_dir "$(readlink -m "$RRA_DIR")"; then
		die "$RRA_DIR resolves to a directory the purge deletes. Move the RRD files first."
	fi

	run apt-mark unhold "${pkgs[@]}" || true
	removed=$(apt-get -s purge "${pkgs[@]}" 2>>"$LOG_FILE" | awk '$1 == "Purg" || $1 == "Remv" {print $2}' | sort -u)
	extra=$(grep -vxE 'cacti|cacti-spine' <<<"$removed" || true)
	if [ -n "$extra" ]; then
		run apt-mark hold "${pkgs[@]}" || true
		die "Purging cacti would also remove: ${extra//$'\n'/ }. Deal with those first."
	fi

	say "This purges: ${pkgs[*]}"
	if [ "$RRA_IN_PLACE" -eq 1 ]; then
		say "RRD files in $RRA_DIR are kept; only the package's link to them goes."
	else
		say "It deletes $PKG_VAR, including any original RRD files there (copies: ${RRA_DIR:-$INSTALL_DIR/rra} and $BACKUP_DIR/rra.tar.gz)."
	fi
	say "The database, logs, cacti.conf and the cron job are kept. Rollback stops being possible."
	confirm "Purge the packages?"

	step "Saving live state"
	local s=$BACKUP_DIR/cleanup tables rrds
	mkdir -p "$s/log" "$s/csrf"
	maintenance_on
	cp -a "$APACHE_CONF" "$s/apache-cacti.conf"
	cp -a "$CRON_FILE" "$s/cron-cacti"
	[ ! -e "$LOGROTATE_FILE" ] || cp -a "$LOGROTATE_FILE" "$s/logrotate-cacti"
	cp -a "$PKG_VAR/csrf/." "$s/csrf/"
	cp -a /etc/cacti "$s/etc-cacti"
	CLEANUP_ACTIVE=1
	rm -f "$CRON_FILE"
	wait_for_poller || die "Poller processes were still running after $POLLER_WAIT seconds."
	cp -a "$PKG_LOG/." "$s/log/"
	db_dump_to "$s/database.sql.gz"
	tables=$(db_table_count)
	rrds=$(find "$INSTALL_DIR/rra/" -name '*.rrd' | wc -l)

	step "Purging ${pkgs[*]}"
	# By default dbconfig-common revokes grants on removal and can drop the
	# database on request. Opt out so it leaves the database alone.
	local c
	for c in "$DBC_CONFIG" /etc/dbconfig-common/cacti-spine.conf; do
		[ ! -e "$c" ] || sed -i "s/^dbc_install=.*/dbc_install='false'/; s/^dbc_remove=.*/dbc_remove='false'/" "$c"
	done
	printf '%s\n' 'cacti cacti/dbconfig-remove boolean false' 'cacti cacti/purge boolean false' | debconf-set-selections
	run env DEBIAN_FRONTEND=noninteractive apt-get -y -o APT::Get::AutomaticRemove=false purge "${pkgs[@]}" ||
		die "apt-get purge failed. See $LOG_FILE"

	step "Putting live state back"
	cleanup_restore_files || die "Could not restore everything. Saved copies: $s"
	CLEANUP_ACTIVE=0
	[ "$(db_table_count)" = "$tables" ] || die "Database tables changed during the purge. Restore from $s/database.sql.gz"

	[ "$(find "$INSTALL_DIR/rra/" -name '*.rrd' | wc -l)" -ge "$rrds" ] || die "RRD files went missing during the purge. Restore from $BACKUP_DIR/rra.tar.gz"

	save_state cleaned
	step "Packages removed. Cacti $TARGET_VERSION still runs from $INSTALL_DIR"
	info "Backups are kept in $BACKUP_DIR"
	print_warnings
}

cmd_check() {
	mkdir -p "$BACKUP_ROOT"
	chmod 0700 "$BACKUP_ROOT"
	LOG_FILE=$BACKUP_ROOT/check.log
	( umask 077; : >"$LOG_FILE" )

	preflight
	print_warnings
	say ""
	say "Preflight passed. Nothing was changed. Run '$0 migrate' to proceed."
	info "Log: $LOG_FILE"
}

# --------------------------------------------------------------------------
# Main
# --------------------------------------------------------------------------
COMMAND=
while [ $# -gt 0 ]; do
	case "$1" in
		check|migrate|rollback|cleanup)
			[ -z "$COMMAND" ] || { usage >&2; exit 2; }
			COMMAND=$1 ;;
		--install-dir|--rra-dir|--backup-root|--version|--tarball|--tarball-sha256|--spine|--poller-wait)
			[ $# -ge 2 ] || { echo "$1 needs a value" >&2; exit 2; }
			case "$1" in
				--install-dir) INSTALL_DIR=$(realpath -m "$2") ;;
				--rra-dir)     RRA_DIR=$(realpath -ms "$2") ;;
				--backup-root) BACKUP_ROOT=$(realpath -m "$2") ;;
				--version)     TARGET_VERSION=${2#v} ;;
				--tarball)     TARBALL=$(realpath -m "$2") ;;
				--tarball-sha256)
					[[ $2 =~ ^[0-9a-fA-F]{64}$ ]] || { echo "--tarball-sha256 needs a 64-character hex SHA-256 sum" >&2; exit 2; }
					TARBALL_SHA256=$2 ;;
				--spine)       SPINE_MODE=$2 ;;
				--poller-wait)
					[[ $2 =~ ^[1-9][0-9]*$ ]] || { echo "--poller-wait needs a positive number of seconds" >&2; exit 2; }
					POLLER_WAIT=$2 ;;
			esac
			shift ;;
		--upgrade-plugins) UPGRADE_PLUGINS=1 ;;
		-y|--yes)  ASSUME_YES=1 ;;
		-h|--help) usage; exit 0 ;;
		*) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
	esac
	shift
done

[ "$(id -u)" -eq 0 ] || { echo "Run this as root (sudo)." >&2; exit 1; }

exec 9>/run/lock/cacti-migrate.lock
flock -n 9 || { echo "Another cacti-migrate.sh is already running." >&2; exit 1; }

trap on_exit EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
WORK_DIR=$(mktemp -d /var/tmp/cacti-migrate.XXXXXX)

"cmd_${COMMAND:-check}"

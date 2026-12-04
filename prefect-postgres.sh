#!/usr/bin/env bash
#
# prefect-postgres.sh - Prefect server + PostgreSQL under Apptainer/Singularity
#
# Apptainer counterpart of docker-compose.yaml on the prefect3 branch of
# https://github.com/tjgalvin/docker-prefect-postgres-flint (Prefect 3), meant
# to run unprivileged on a login / interactive node of a SLURM cluster.
#
# Run "prefect-postgres.sh help" for usage; README.md describes the settings.

set -o pipefail

PROG=${0##*/}
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || exit 1

log()  { printf '[%s] %s\n' "$PROG" "$*" >&2; }
warn() { log "WARNING: $*"; }
die()  { log "ERROR: $*"; exit 1; }

# ----------------------------------------------------------------------------
# Settings. The ones that differ from one deployment to the next belong in the
# config file: copy prefect-postgres.conf.example to prefect-postgres.conf and
# edit it. The file is plain bash and is sourced here, so it wins over the
# environment. An empty value always means "use the default" given below.
# ----------------------------------------------------------------------------

CONFIG_FILE=${PREFECT_STACK_CONFIG:-$SCRIPT_DIR/prefect-postgres.conf}
CONFIG_LOADED=''
if [[ -f $CONFIG_FILE ]]; then
    # shellcheck source=/dev/null
    source "$CONFIG_FILE" || die "error while reading $CONFIG_FILE"
    CONFIG_LOADED=1
elif [[ -n ${PREFECT_STACK_CONFIG:-} ]]; then
    die "PREFECT_STACK_CONFIG names a file that does not exist: $CONFIG_FILE"
fi
# Only from here on: a config file may call "module load", and module
# functions are not always written to survive nounset.
set -u

# Everything persistent lives here: images, database, logs, pid files. It must
# not be on storage that is purged of unused files.
PREFECT_STACK_DIR=${PREFECT_STACK_DIR:-$SCRIPT_DIR}

# Images: a URI that is pulled once into $PREFECT_STACK_DIR/images, or the path
# of an existing .sif file. Keep the PostgreSQL tag to a major version: a data
# directory only works with the major version that created it.
POSTGRES_IMAGE=${POSTGRES_IMAGE:-docker://postgres:18}
PREFECT_IMAGE=${PREFECT_IMAGE:-docker://prefecthq/prefect:3-latest}

# apptainer or singularity; found automatically when empty.
CONTAINER_RUNTIME=${CONTAINER_RUNTIME:-}

# PostgreSQL. An empty password means: generate one on first start and keep it
# in database/postgres.password.
POSTGRES_USER=${POSTGRES_USER:-prefect}
POSTGRES_PASSWORD=${POSTGRES_PASSWORD:-}
POSTGRES_DB=${POSTGRES_DB:-prefect}
POSTGRES_PORT=${POSTGRES_PORT:-5432}

# Prefect server. As in the compose file, uvicorn is started directly with
# several worker processes, and each worker is replaced after it has served
# UVICORN_LIMIT_MAX_REQUESTS requests (0 turns that off).
PREFECT_SERVER_API_HOST=${PREFECT_SERVER_API_HOST:-0.0.0.0}
PREFECT_SERVER_API_PORT=${PREFECT_SERVER_API_PORT:-4200}
UVICORN_WORKERS=${UVICORN_WORKERS:-6}
UVICORN_LIMIT_MAX_REQUESTS=${UVICORN_LIMIT_MAX_REQUESTS:-4096}

# Database clean-up service: what it prunes, and after how many seconds.
PREFECT_SERVER_SERVICES_DB_VACUUM_ENABLED=${PREFECT_SERVER_SERVICES_DB_VACUUM_ENABLED:-events,flow_runs}
PREFECT_SERVER_SERVICES_DB_VACUUM_RETENTION_PERIOD=${PREFECT_SERVER_SERVICES_DB_VACUUM_RETENTION_PERIOD:-1209600} # 14 days

# Host name that clients (e.g. flows on compute nodes) use to reach the API.
# Empty means: the node the server was started on.
PREFECT_SERVER_PUBLIC_HOST=${PREFECT_SERVER_PUBLIC_HOST:-}

# URL the dashboard, i.e. your browser, uses to reach the API. Empty means
# http://<public host>:<port>/api.
PREFECT_SERVER_UI_API_URL=${PREFECT_SERVER_UI_API_URL:-}

# Seconds to wait for each service to come up / shut down.
START_TIMEOUT=${START_TIMEOUT:-300}
STOP_TIMEOUT=${STOP_TIMEOUT:-60}

# The Prefect server only counts as started once it has stayed up for
# START_SETTLE seconds after first answering, and it is started up to
# START_ATTEMPTS times if it exits before that. On a new database its workers
# can collide while they register Prefect's block types, which stops the whole
# server; the next attempt gets through.
START_SETTLE=${START_SETTLE:-10}
START_ATTEMPTS=${START_ATTEMPTS:-3}

for v in POSTGRES_PORT PREFECT_SERVER_API_PORT UVICORN_LIMIT_MAX_REQUESTS \
         START_TIMEOUT STOP_TIMEOUT START_SETTLE; do
    [[ ${!v} =~ ^[0-9]+$ ]] || die "$v must be a whole number, got '${!v}'"
done
for v in UVICORN_WORKERS START_ATTEMPTS; do
    [[ ${!v} =~ ^[1-9][0-9]*$ ]] || die "$v must be 1 or more, got '${!v}'"
done

# The dashboard hands this to the browser as is; anything but a full URL
# (e.g. a bare host name) leaves it unable to reach the API.
url_re='^https?://[^/[:space:]]+'
[[ -z $PREFECT_SERVER_UI_API_URL || $PREFECT_SERVER_UI_API_URL =~ $url_re ]] ||
    die "PREFECT_SERVER_UI_API_URL must be a full URL such as http://localhost:$PREFECT_SERVER_API_PORT/api, got '$PREFECT_SERVER_UI_API_URL'"

# Every worker keeps its own connection pool, about 15 connections with
# Prefect's defaults (5 plus 10 overflow). With 6 workers this comes to
# PostgreSQL's own default of 100; more workers need more.
POSTGRES_MAX_CONNECTIONS=${POSTGRES_MAX_CONNECTIONS:-$((UVICORN_WORKERS * 15 + 10))}
[[ $POSTGRES_MAX_CONNECTIONS =~ ^[0-9]+$ ]] || die "POSTGRES_MAX_CONNECTIONS must be a whole number"

# ----------------------------------------------------------------------------
# Derived paths
# ----------------------------------------------------------------------------

case $PREFECT_STACK_DIR in
    /*) ;;
    *) PREFECT_STACK_DIR=$PWD/$PREFECT_STACK_DIR ;;
esac
case $PREFECT_STACK_DIR in
    *[:,]*) die "PREFECT_STACK_DIR must not contain ':' or ',' (they break --bind): $PREFECT_STACK_DIR" ;;
esac

IMAGE_DIR=$PREFECT_STACK_DIR/images
DB_DIR=$PREFECT_STACK_DIR/database
PGDATA_DIR=$DB_DIR/data
PASSWORD_FILE=$DB_DIR/postgres.password
RUN_DIR=$PREFECT_STACK_DIR/run
LOG_DIR=$PREFECT_STACK_DIR/logs
PREFECT_HOME_DIR=$PREFECT_STACK_DIR/prefect

# Host directory that holds PostgreSQL's unix socket. Point this at node-local
# storage (e.g. under /tmp) if the filesystem above cannot hold sockets.
POSTGRES_SOCKET_DIR=${POSTGRES_SOCKET_DIR:-$RUN_DIR/postgresql}

# Where the server unpacks its dashboard files. It takes a file lock there, so
# the filesystem has to support flock.
PREFECT_SERVER_UI_STATIC_DIRECTORY=${PREFECT_SERVER_UI_STATIC_DIRECTORY:-$PREFECT_HOME_DIR/ui}

THIS_HOST=$(hostname)

# The launcher talks to the Prefect server over loopback unless the server was
# bound to one specific address.
case $PREFECT_SERVER_API_HOST in
    0.0.0.0 | '::' | '') PREFECT_PROBE_HOST=127.0.0.1 ;;
    *) PREFECT_PROBE_HOST=$PREFECT_SERVER_API_HOST ;;
esac

# Image reference -> local .sif path.
sif_path() {
    local ref=$1 name
    if [[ $ref != *://* ]]; then
        case $ref in
            /*) printf '%s\n' "$ref" ;;
            *) printf '%s\n' "$PWD/$ref" ;;
        esac
        return
    fi
    name=${ref#*://}
    name=${name//[\/:@]/_}
    printf '%s/%s.sif\n' "$IMAGE_DIR" "$name"
}
POSTGRES_SIF=$(sif_path "$POSTGRES_IMAGE")
PREFECT_SIF=$(sif_path "$PREFECT_IMAGE")

# Options for every container: do not inherit the host environment (a login
# shell usually carries PREFECT_* / PYTHONPATH for the client side) and do not
# mount $HOME (host ~/.local, ~/.prefect and ~/.bashrc must not leak in).
# find_runtime adds "--no-mount /etc/localtime" where the runtime has that
# option; check_utc_zone has the reason.
RUN_OPTS=(--cleanenv --no-home)
NO_LOCALTIME_PASSED=''

# Run inside a container: exit with status 3, after printing the offset found,
# if the zone named UTC is not at offset zero. Besides now, a day in January
# and one in July are tried, because a host zone such as Europe/London is at
# zero for only part of the year. The Python one is for the Prefect image and
# asks the way the server does. It uses the standard library only: importing
# prefect would create PREFECT_HOME. The shell one is for the PostgreSQL image,
# which has no Python; PostgreSQL reads the same system zone files as date.
UTC_CHECK_PY='import datetime as d, sys, zoneinfo
u = zoneinfo.ZoneInfo("UTC")
for t in (d.datetime.now(u), d.datetime(2026, 1, 15, tzinfo=u), d.datetime(2026, 7, 15, tzinfo=u)):
    z = t.strftime("%z")
    if z != "+0000":
        print(z)
        sys.exit(3)
print("+0000")'
# shellcheck disable=SC2016 # expanded by sh inside the container, not here
UTC_CHECK_SH='for t in "" "-d @1768435200" "-d @1784073600"; do
    z=$(TZ=Etc/UTC date $t +%z) || exit 1
    [ "$z" = +0000 ] || { echo "$z"; exit 3; }
done
echo +0000'

# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------

find_runtime() {
    local c v help
    if [[ -n $CONTAINER_RUNTIME ]]; then
        command -v "$CONTAINER_RUNTIME" >/dev/null 2>&1 ||
            die "CONTAINER_RUNTIME='$CONTAINER_RUNTIME' is not in PATH"
    else
        for c in apptainer singularity; do
            if command -v "$c" >/dev/null 2>&1; then
                CONTAINER_RUNTIME=$c
                break
            fi
        done
        [[ -n $CONTAINER_RUNTIME ]] ||
            die "neither apptainer nor singularity is in PATH (try 'module load apptainer' or 'module load singularity')"
    fi
    # Keep the host's /etc/localtime out of every container. A runtime that
    # does not have --no-mount at all (before Singularity 3.7) would reject
    # each command, so only pass it where the help text lists it. Whether it
    # worked is for check_utc_zone to find out.
    if [[ -z $NO_LOCALTIME_PASSED ]]; then
        help=$("$CONTAINER_RUNTIME" exec --help 2>&1)
        if [[ $help == *--no-mount* ]]; then
            RUN_OPTS+=(--no-mount /etc/localtime)
            NO_LOCALTIME_PASSED=1
        fi
    fi
    # The runtime does not create its temporary directory itself and fails
    # when it is missing. Done on every call, not just before a pull: scratch
    # filesystems get purged.
    for v in APPTAINER_TMPDIR SINGULARITY_TMPDIR APPTAINER_CACHEDIR SINGULARITY_CACHEDIR; do
        [[ -n ${!v:-} ]] || continue
        mkdir -p "${!v}" || die "cannot create the directory $v points at: ${!v}"
    done
}

# Set NAME=VALUE inside the container. With --cleanenv only prefixed variables
# get through; Apptainer reads APPTAINERENV_*, Singularity SINGULARITYENV_*.
# Unlike --env this keeps secrets off the command line, which every user on
# the node can read with ps.
cenv() {
    export "APPTAINERENV_$1=$2" "SINGULARITYENV_$1=$2"
}

urlencode() {
    local LC_ALL=C s=$1 out='' c n i
    for ((i = 0; i < ${#s}; i++)); do
        c=${s:i:1}
        case $c in
            [a-zA-Z0-9._~-]) out+=$c ;;
            *)
                printf -v n '%d' "'$c"
                printf -v c '%%%02X' $((n & 255))
                out+=$c
                ;;
        esac
    done
    printf '%s\n' "$out"
}

# Is something accepting TCP connections on HOST PORT?
port_open() (
    exec 9<>"/dev/tcp/$1/$2"
) 2>/dev/null

# Does GET http://HOST:PORT/PATH answer with status 200?
http_ok() (
    exec 9<>"/dev/tcp/$1/$2" || exit 1
    printf 'GET %s HTTP/1.0\r\nHost: %s\r\n\r\n' "$3" "$1" >&9
    IFS= read -r -t 10 line <&9 || exit 1
    [[ $line == HTTP/*' 200'* ]]
) 2>/dev/null

ensure_image() { # REF SIF [force]
    local ref=$1 sif=$2 force=${3:-} tmp
    if [[ $ref != *://* ]]; then
        [[ -f $sif ]] || die "image file not found: $sif"
        return
    fi
    if [[ -f $sif && -z $force ]]; then
        return
    fi
    mkdir -p "$IMAGE_DIR" || die "cannot create $IMAGE_DIR"
    tmp=$sif.partial.$$
    log "pulling $ref -> $sif (this can take several minutes)"
    if "$CONTAINER_RUNTIME" pull --force "$tmp" "$ref" >&2 && mv -f "$tmp" "$sif"; then
        return
    fi
    rm -f "$tmp"
    die "could not pull $ref"
}

dir_has_content() { # DIR
    [[ -d $1 && -n $(ls -A "$1" 2>/dev/null) ]]
}

# Refuse to start a service whose container has a wrong UTC zone. Returns 1
# after printing why.
#
# By default the runtime bind-mounts the host's /etc/localtime into every
# container. In both images /etc/localtime is a symlink to
# /usr/share/zoneinfo/Etc/UTC, and the mount follows it, so the host's zone
# file lands on top of the image's UTC zone file. Inside the container the
# zone named UTC is then the host's zone. The Prefect server asks for "now in
# UTC" by that name, and would stamp everything it writes with the host's wall
# clock labelled as UTC.
#
# "--no-mount /etc/localtime" in RUN_OPTS turns that mount off, but not every
# runtime honours it: SingularityCE before 3.10 and Apptainer before 1.1 know
# --no-mount, yet ignore a path given to it with no more than a warning. So
# the option is not taken on trust; this looks at the outcome instead.
check_utc_zone() { # NAME SIF COMMAND... (one of the UTC_CHECK_ commands)
    local name=$1 sif=$2 out rc version cause line offset='' re='^[+-][0-9]{4}$'
    shift 2
    out=$(cd / && "$CONTAINER_RUNTIME" exec "${RUN_OPTS[@]}" "$sif" "$@" 2>&1 </dev/null)
    rc=$?
    ((rc == 0)) && return 0
    version=$("$CONTAINER_RUNTIME" --version 2>/dev/null)
    version=${version:-$CONTAINER_RUNTIME, version unknown}
    if ((rc != 3)); then
        log "ERROR: could not check the time zone inside the $name container (exit status $rc, $version); output: ${out:-none}. $name was not started. See 'Time zone' in README.md."
        return 1
    fi
    if [[ -n $NO_LOCALTIME_PASSED ]]; then
        cause="'--no-mount /etc/localtime', which the launcher passes to prevent this, had no effect. SingularityCE before 3.10 and Apptainer before 1.1 ignore it (this is $version)"
    else
        cause="this runtime has no --no-mount option to prevent it; that needs SingularityCE 3.10 or Apptainer 1.1, or later (this is $version)"
    fi
    # The runtime may print warnings of its own around the command's output.
    while IFS= read -r line; do
        [[ $line =~ $re ]] && offset=$line
    done <<<"$out"
    log "ERROR: inside the $name container the time zone named UTC is at offset ${offset:-(not reported)}, not +0000. The container runtime mounted this node's /etc/localtime over the image's UTC zone file, and $cause. $name was not started: the Prefect server would record every time wrong by that offset. See 'Time zone' in README.md."
    return 1
}

load_password() {
    [[ -n $POSTGRES_PASSWORD ]] && return
    if [[ -s $PASSWORD_FILE ]]; then
        POSTGRES_PASSWORD=$(<"$PASSWORD_FILE")
        return
    fi
    # Generate a password only for a database that does not exist yet. A new
    # one does not open an existing database, and writing it to the file would
    # hide that the original is gone.
    if dir_has_content "$PGDATA_DIR"; then
        die "a database exists in $PGDATA_DIR but $PASSWORD_FILE is missing (deleted, perhaps by a purge of unused files). Restore the file, or set POSTGRES_PASSWORD to the password the database was created with. See 'If files have gone missing' in README.md."
    fi
    POSTGRES_PASSWORD=$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')
    [[ ${#POSTGRES_PASSWORD} -eq 48 ]] || die "could not generate a database password"
    (umask 077 && printf '%s\n' "$POSTGRES_PASSWORD" >"$PASSWORD_FILE") ||
        die "cannot write $PASSWORD_FILE"
    log "generated a database password, kept in $PASSWORD_FILE"
}

# ----------------------------------------------------------------------------
# Process tracking
#
# Each service runs in its own session (setsid), so its pid is also its process
# group id. run/<name>.pid holds three lines: pid, host, kernel start time. The
# start time tells a live service from an unrelated process that reused the pid
# (e.g. after a reboot); the host matters because login nodes share this
# directory but not their process tables.
# ----------------------------------------------------------------------------

proc_starttime() {
    local stat
    stat=$(cat "/proc/$1/stat" 2>/dev/null) || return 1
    stat=${stat##*) } # drop "pid (comm) "; comm may itself contain spaces
    # shellcheck disable=SC2086
    set -- $stat
    [[ $# -ge 20 && $1 != Z ]] || return 1
    printf '%s\n' "${20}"
}

record_service() { # NAME PID
    local start
    start=$(proc_starttime "$2") || start=gone
    printf '%s\n%s\n%s\n' "$2" "$THIS_HOST" "$start" >"$RUN_DIR/$1.pid"
}

# Print the pid of service NAME. Returns 0 when it runs on this host, 1 when it
# does not run, 2 when it was started on another host and cannot be checked.
service_pid() {
    local file=$RUN_DIR/$1.pid pid='' host='' start=''
    [[ -f $file ]] || return 1
    { read -r pid; read -r host; read -r start; } <"$file"
    [[ $host == "$THIS_HOST" ]] || return 2
    [[ -n $pid && -n $start && $(proc_starttime "$pid") == "$start" ]] || return 1
    printf '%s\n' "$pid"
}

service_host() {
    sed -n 2p "$RUN_DIR/$1.pid" 2>/dev/null
}

die_other_host() {
    die "$1 was started on host '$(service_host "$1")', not on this one ('$THIS_HOST'); run this command there. Only if that instance is certainly gone, remove $RUN_DIR/$1.pid and retry (two PostgreSQL servers on one data directory corrupt it)."
}

# Wait until CHECK... succeeds. Returns 1 on timeout, 2 if the service died.
wait_until() { # NAME TIMEOUT CHECK...
    local name=$1 deadline=$((SECONDS + $2))
    shift 2
    while :; do
        "$@" && return 0
        service_pid "$name" >/dev/null || return 2
        ((SECONDS < deadline)) || return 1
        sleep 2
    done
}

# Wait until no process is left in process group PGID.
wait_gone() { # PGID TIMEOUT
    local deadline=$((SECONDS + $2))
    while kill -0 -- "-$1" 2>/dev/null; do
        ((SECONDS < deadline)) || return 1
        sleep 1
    done
}

stop_service() { # NAME SIGNAL
    local name=$1 sig=$2 file=$RUN_DIR/$1.pid pid state
    pid=$(service_pid "$name")
    state=$?
    if ((state == 2)); then
        warn "$name was started on host '$(service_host "$name")', not on this one ('$THIS_HOST'); stop it from there"
        return 1
    elif ((state != 0)); then
        log "$name is not running"
        rm -f "$file"
        return 0
    fi

    log "stopping $name (pid $pid)"
    # The container runtime forwards the signal to the service inside.
    kill -s "$sig" "$pid" 2>/dev/null
    if ! wait_gone "$pid" "$STOP_TIMEOUT"; then
        warn "$name is still running after ${STOP_TIMEOUT}s; sending SIGTERM to its process group"
        kill -s TERM -- "-$pid" 2>/dev/null
        if ! wait_gone "$pid" 20; then
            warn "$name did not terminate; sending SIGKILL"
            kill -s KILL -- "-$pid" 2>/dev/null
            wait_gone "$pid" 10
        fi
    fi
    rm -f "$file"
    log "$name stopped"
}

# Make sure nothing is left of a service this very process launched moments
# ago as PID, which is why it is safe to kill its whole process group.
sweep_service() { # NAME PID
    stop_service "$1" TERM >/dev/null 2>&1
    kill -s KILL -- "-$2" 2>/dev/null
    rm -f "$RUN_DIR/$1.pid"
}

fail_start() { # NAME STATE(1 = timeout, 2 = died) PID
    local name=$1 why="exited during startup"
    (($2 == 1)) && why="was not ready after ${START_TIMEOUT}s"
    warn "$name $why; last lines of $LOG_DIR/$name.log:"
    tail -n 30 "$LOG_DIR/$name.log" >&2
    sweep_service "$name" "$3"
    exit 1
}

# ----------------------------------------------------------------------------
# PostgreSQL
# ----------------------------------------------------------------------------

postgres_ready() {
    # The port only opens once first-time initialisation is over, so do not
    # spin up a container for pg_isready before that.
    port_open 127.0.0.1 "$POSTGRES_PORT" || return 1
    "$CONTAINER_RUNTIME" exec "${RUN_OPTS[@]}" "$POSTGRES_SIF" \
        pg_isready -q -h 127.0.0.1 -p "$POSTGRES_PORT" -U "$POSTGRES_USER" -d "$POSTGRES_DB" \
        >/dev/null 2>&1
}

# Refuse a data directory that has files in it but no PG_VERSION. The image's
# entrypoint takes such a directory for a new database and runs initdb, which
# fails on a directory that is not empty. A purge of unused files leaves this
# behind, and so does a first start that was interrupted.
check_database_files() {
    dir_has_content "$PGDATA_DIR" || return 0
    [[ -s $PGDATA_DIR/PG_VERSION ]] && return 0
    die "$PGDATA_DIR has files in it but no PG_VERSION, so it is not a complete database: files were deleted from it (perhaps by a purge of unused files), or its first start was interrupted. PostgreSQL is not started on it. See 'If files have gone missing' in README.md."
}

# Refuse to start an existing database with an image of another PostgreSQL
# major version. PostgreSQL would refuse as well, but only with a line in its
# log. If the image's version cannot be determined, leave it to PostgreSQL.
check_postgres_version() {
    local have want re='\(PostgreSQL\) ([0-9]+)'
    [[ -s $PGDATA_DIR/PG_VERSION ]] || return 0
    have=$(<"$PGDATA_DIR/PG_VERSION")
    # Prints e.g. "postgres (PostgreSQL) 18.7 (Debian 18.7-1.pgdg13+1)".
    want=$("$CONTAINER_RUNTIME" exec "${RUN_OPTS[@]}" "$POSTGRES_SIF" postgres -V 2>/dev/null) || return 0
    [[ $want =~ $re ]] || return 0
    want=${BASH_REMATCH[1]}
    [[ $have == "$want" ]] && return 0
    die "the database in $PGDATA_DIR was created by PostgreSQL $have, but POSTGRES_IMAGE ($POSTGRES_IMAGE) is PostgreSQL $want. To keep using this database, set POSTGRES_IMAGE=docker://postgres:$have. To change version, see 'Changing the PostgreSQL version' in README.md."
}

start_postgres() {
    local pid state
    pid=$(service_pid postgres)
    state=$?
    if ((state == 0)); then
        log "postgres is already running (pid $pid)"
        return 0
    fi
    ((state == 2)) && die_other_host postgres
    port_open 127.0.0.1 "$POSTGRES_PORT" &&
        die "port $POSTGRES_PORT is already in use on $THIS_HOST (someone else's database, or a leftover of this one: check 'ps -u $USER'); set POSTGRES_PORT to a free port"
    check_database_files
    check_utc_zone postgres "$POSTGRES_SIF" sh -c "$UTC_CHECK_SH" || exit 1
    check_postgres_version

    mkdir -p "$PGDATA_DIR" "$POSTGRES_SOCKET_DIR" && chmod 700 "$DB_DIR" "$PGDATA_DIR" ||
        die "cannot prepare $DB_DIR"
    load_password

    log "starting postgres on 127.0.0.1:$POSTGRES_PORT (data in $PGDATA_DIR)"
    printf '\n===== %s: starting postgres on %s =====\n' "$(date)" "$THIS_HOST" >>"$LOG_DIR/postgres.log"
    (
        # Set explicitly: the image's own default depends on its version
        # (/var/lib/postgresql/<major>/docker from 18 on). This keeps the data
        # in database/data whatever the version.
        cenv PGDATA /var/lib/postgresql/data
        cenv PGPORT "$POSTGRES_PORT"
        cenv POSTGRES_USER "$POSTGRES_USER"
        cenv POSTGRES_PASSWORD "$POSTGRES_PASSWORD"
        cenv POSTGRES_DB "$POSTGRES_DB"
        # Password authentication for every connection, including loopback and
        # the unix socket: initdb would otherwise "trust" those, and loopback
        # on a login node is shared with every other user.
        cenv POSTGRES_HOST_AUTH_METHOD scram-sha-256
        cenv POSTGRES_INITDB_ARGS --auth=scram-sha-256
        # The image is read-only, so the database directory and the socket
        # directory are bind-mounted from the host, onto directories that
        # exist in every version of the image (/var/lib/postgresql/data is
        # gone from 18 on). The Prefect server is on the same node, so listen
        # on loopback only.
        cd / && exec setsid "$CONTAINER_RUNTIME" exec "${RUN_OPTS[@]}" \
            --bind "$DB_DIR:/var/lib/postgresql" \
            --bind "$POSTGRES_SOCKET_DIR:/run/postgresql" \
            "$POSTGRES_SIF" \
            docker-entrypoint.sh postgres \
            -p "$POSTGRES_PORT" \
            -c listen_addresses=127.0.0.1 \
            -c max_connections="$POSTGRES_MAX_CONNECTIONS"
    ) >>"$LOG_DIR/postgres.log" 2>&1 </dev/null &
    pid=$!
    record_service postgres "$pid"

    wait_until postgres "$START_TIMEOUT" postgres_ready || fail_start postgres $? "$pid"
    log "postgres is accepting connections"
}

# ----------------------------------------------------------------------------
# Prefect server
# ----------------------------------------------------------------------------

prefect_ready() {
    http_ok "$PREFECT_PROBE_HOST" "$PREFECT_SERVER_API_PORT" /api/health
}

api_host() {
    local h=$PREFECT_SERVER_PUBLIC_HOST
    [[ -n $h ]] || h=$(service_host prefect)
    [[ -n $h ]] || h=$THIS_HOST
    printf '%s\n' "$h"
}

ui_api_url() {
    if [[ -n $PREFECT_SERVER_UI_API_URL ]]; then
        printf '%s\n' "$PREFECT_SERVER_UI_API_URL"
    else
        printf 'http://%s:%s/api\n' "$(api_host)" "$PREFECT_SERVER_API_PORT"
    fi
}

# Container environment shared by the migration step and the server. Call it
# in a subshell.
prefect_env() {
    local db_url
    db_url="postgresql+asyncpg://$(urlencode "$POSTGRES_USER"):$(urlencode "$POSTGRES_PASSWORD")@127.0.0.1:$POSTGRES_PORT/$(urlencode "$POSTGRES_DB")"
    cenv PREFECT_SERVER_DATABASE_CONNECTION_URL "$db_url"
    cenv PREFECT_SERVER_API_HOST "$PREFECT_SERVER_API_HOST"
    cenv PREFECT_SERVER_API_PORT "$PREFECT_SERVER_API_PORT"
    # Without this the dashboard would call http://0.0.0.0:<port>/api.
    cenv PREFECT_SERVER_UI_API_URL "$(ui_api_url)"
    cenv PREFECT_SERVER_SERVICES_DB_VACUUM_ENABLED "$PREFECT_SERVER_SERVICES_DB_VACUUM_ENABLED"
    cenv PREFECT_SERVER_SERVICES_DB_VACUUM_RETENTION_PERIOD "$PREFECT_SERVER_SERVICES_DB_VACUUM_RETENTION_PERIOD"
    # The image is read-only and $HOME is not mounted, so give Prefect a
    # writable home. The server also unpacks its dashboard files on start-up,
    # by default into site-packages, which cannot work here.
    cenv PREFECT_HOME "$PREFECT_HOME_DIR"
    cenv PREFECT_SERVER_UI_STATIC_DIRECTORY "$PREFECT_SERVER_UI_STATIC_DIRECTORY"
    cenv PYTHONNOUSERSITE 1
    cenv PYTHONUNBUFFERED 1
}

# Bring the database schema up to date in a single process. Left to the
# server, every uvicorn worker would attempt it at once, and nothing but an
# in-process lock guards Prefect's migrations.
migrate_database() {
    log "applying database migrations"
    printf '\n===== %s: database migrations on %s =====\n' "$(date)" "$THIS_HOST" >>"$LOG_DIR/prefect.log"
    (
        prefect_env
        cd / && exec "$CONTAINER_RUNTIME" exec "${RUN_OPTS[@]}" "${PREFECT_BINDS[@]}" \
            "$PREFECT_SIF" \
            prefect server database upgrade -y
    ) >>"$LOG_DIR/prefect.log" 2>&1 </dev/null && return 0
    warn "database migrations failed; last lines of $LOG_DIR/prefect.log:"
    tail -n 30 "$LOG_DIR/prefect.log" >&2
    warn "postgres is left running; '$PROG stop' shuts it down"
    exit 1
}

# Has the server come up for good? Returns 0 if so, 1 if it did not answer in
# time, 2 if it exited or stopped answering.
prefect_came_up() {
    local deadline
    wait_until prefect "$START_TIMEOUT" prefect_ready || return $?
    # One worker answering is not enough. All workers start at once, and if
    # any of them fails to start, uvicorn stops the whole server moments
    # later.
    deadline=$((SECONDS + START_SETTLE))
    while ((SECONDS < deadline)); do
        sleep 1
        service_pid prefect >/dev/null || return 2
    done
    wait_until prefect 20 prefect_ready || return 2
}

start_prefect() {
    local pid state uvicorn_args attempt=1
    pid=$(service_pid prefect)
    state=$?
    if ((state == 0)); then
        log "prefect is already running (pid $pid)"
        return 0
    fi
    ((state == 2)) && die_other_host prefect
    port_open "$PREFECT_PROBE_HOST" "$PREFECT_SERVER_API_PORT" &&
        die "port $PREFECT_SERVER_API_PORT is already in use on $THIS_HOST; set PREFECT_SERVER_API_PORT to a free port"
    if ! check_utc_zone prefect "$PREFECT_SIF" python -B -c "$UTC_CHECK_PY"; then
        warn "postgres is left running; '$PROG stop' shuts it down"
        exit 1
    fi

    mkdir -p "$PREFECT_HOME_DIR" "$PREFECT_SERVER_UI_STATIC_DIRECTORY" ||
        die "cannot create $PREFECT_HOME_DIR and $PREFECT_SERVER_UI_STATIC_DIRECTORY"
    PREFECT_BINDS=(--bind "$PREFECT_HOME_DIR" --bind "$PREFECT_SERVER_UI_STATIC_DIRECTORY")
    load_password
    migrate_database

    uvicorn_args=(--host "$PREFECT_SERVER_API_HOST" --port "$PREFECT_SERVER_API_PORT" --workers "$UVICORN_WORKERS")
    # uvicorn only replaces a worker that reached the request limit when it
    # runs several of them; a lone process would simply exit for good.
    if ((UVICORN_WORKERS > 1 && UVICORN_LIMIT_MAX_REQUESTS > 0)); then
        uvicorn_args+=(--limit-max-requests "$UVICORN_LIMIT_MAX_REQUESTS")
    fi

    log "starting prefect server on $PREFECT_SERVER_API_HOST:$PREFECT_SERVER_API_PORT (workers: $UVICORN_WORKERS)"
    while :; do
        printf '\n===== %s: starting prefect on %s (attempt %s of %s) =====\n' \
            "$(date)" "$THIS_HOST" "$attempt" "$START_ATTEMPTS" >>"$LOG_DIR/prefect.log"
        (
            prefect_env
            cenv PREFECT_SERVER_DATABASE_MIGRATE_ON_START false # done above
            cd / && exec setsid "$CONTAINER_RUNTIME" exec "${RUN_OPTS[@]}" "${PREFECT_BINDS[@]}" \
                "$PREFECT_SIF" \
                uvicorn --factory prefect.server.api.server:create_app "${uvicorn_args[@]}"
        ) >>"$LOG_DIR/prefect.log" 2>&1 </dev/null &
        pid=$!
        record_service prefect "$pid"

        prefect_came_up
        state=$?
        ((state == 0)) && break
        # Only an exit is worth another attempt; a server that never answers
        # would just use up the timeout again.
        if ((state == 2 && attempt < START_ATTEMPTS)); then
            warn "prefect server exited during startup (attempt $attempt of $START_ATTEMPTS, see $LOG_DIR/prefect.log); trying again"
            sweep_service prefect "$pid"
            sleep 1
            attempt=$((attempt + 1))
            continue
        fi
        ((attempt > 1)) && warn "prefect server did not stay up in $attempt attempts"
        warn "postgres is left running; '$PROG stop' shuts it down"
        fail_start prefect "$state" "$pid"
    done
    log "prefect server is healthy"
}

# ----------------------------------------------------------------------------
# Commands
# ----------------------------------------------------------------------------

cmd_pull() {
    local force=''
    case ${1:-} in
        -f | --force) force=1 ;;
        '') ;;
        *) die "unknown option for pull: $1" ;;
    esac
    find_runtime
    ensure_image "$POSTGRES_IMAGE" "$POSTGRES_SIF" "$force"
    ensure_image "$PREFECT_IMAGE" "$PREFECT_SIF" "$force"
    log "images are in place: $POSTGRES_SIF $PREFECT_SIF"
}

cmd_start() {
    local url
    if [[ -n $CONFIG_LOADED ]]; then
        log "settings from $CONFIG_FILE"
    else
        log "no config file ($CONFIG_FILE); using the environment and built-in defaults"
    fi
    find_runtime
    command -v setsid >/dev/null 2>&1 || die "setsid (util-linux) is required but not in PATH"
    mkdir -p "$RUN_DIR" "$LOG_DIR" "$DB_DIR" && chmod 700 "$RUN_DIR" "$DB_DIR" ||
        die "cannot create directories under $PREFECT_STACK_DIR"
    ensure_image "$POSTGRES_IMAGE" "$POSTGRES_SIF"
    ensure_image "$PREFECT_IMAGE" "$PREFECT_SIF"

    start_postgres
    start_prefect

    url="http://$(api_host):$PREFECT_SERVER_API_PORT"
    cat >&2 <<EOF

Prefect server is up on $THIS_HOST.
  Dashboard : $url  (your browser must reach $(ui_api_url) too)
  Clients   : export PREFECT_API_URL=$url/api
  Logs      : $LOG_DIR
EOF
}

cmd_stop() {
    local rc=0
    stop_service prefect TERM || rc=1
    # SIGINT is PostgreSQL's "fast shutdown": disconnect clients, exit cleanly.
    stop_service postgres INT || rc=1
    return $rc
}

status_line() { # NAME ADDRESS CHECK...
    local name=$1 addr=$2 pid state
    shift 2
    pid=$(service_pid "$name")
    state=$?
    if ((state == 2)); then
        printf '%-9s started on host %s; run status there to check it\n' "$name" "$(service_host "$name")"
        return 1
    elif ((state != 0)); then
        printf '%-9s stopped\n' "$name"
        return 1
    elif "$@"; then
        printf '%-9s running  pid %s on %s, %s\n' "$name" "$pid" "$THIS_HOST" "$addr"
    else
        printf '%-9s running  pid %s on %s, but not answering on %s\n' "$name" "$pid" "$THIS_HOST" "$addr"
        return 1
    fi
}

cmd_status() {
    local rc=0
    status_line postgres "127.0.0.1:$POSTGRES_PORT" port_open 127.0.0.1 "$POSTGRES_PORT" || rc=1
    status_line prefect "http://$(api_host):$PREFECT_SERVER_API_PORT" prefect_ready || rc=1
    return $rc
}

cmd_env() {
    printf 'export PREFECT_API_URL=http://%s:%s/api\n' "$(api_host)" "$PREFECT_SERVER_API_PORT"
}

# Print every setting as the launcher resolved it, defaults filled in, in the
# order of prefect-postgres.conf.example.
cmd_config() {
    local v runtime=$CONTAINER_RUNTIME password
    if [[ -z $runtime ]]; then
        runtime=$(command -v apptainer || command -v singularity) ||
            runtime='(neither apptainer nor singularity is in PATH)'
    fi
    if [[ -n $POSTGRES_PASSWORD ]]; then
        password='(set in the config file or environment; not shown)'
    elif [[ -s $PASSWORD_FILE ]]; then
        password="(generated; kept in $PASSWORD_FILE)"
    elif dir_has_content "$PGDATA_DIR"; then
        password="(MISSING: a database exists, but $PASSWORD_FILE does not)"
    else
        password='(will be generated on first start)'
    fi

    if [[ -n $CONFIG_LOADED ]]; then
        printf '# Settings read from %s,\n# then the environment, then built-in defaults.\n' "$CONFIG_FILE"
    else
        printf '# No config file (%s).\n# Settings are from the environment and built-in defaults.\n' "$CONFIG_FILE"
    fi
    printf '\n# Per deployment\n'
    printf 'CONTAINER_RUNTIME=%s\n' "$runtime"
    for v in PREFECT_STACK_DIR POSTGRES_PORT PREFECT_SERVER_API_PORT; do
        printf '%s=%s\n' "$v" "${!v}"
    done
    printf 'PREFECT_SERVER_PUBLIC_HOST=%s\n' "$(api_host)"
    printf 'PREFECT_SERVER_UI_API_URL=%s\n' "$(ui_api_url)"
    for v in UVICORN_WORKERS POSTGRES_IMAGE PREFECT_IMAGE POSTGRES_SOCKET_DIR \
             PREFECT_SERVER_UI_STATIC_DIRECTORY; do
        printf '%s=%s\n' "$v" "${!v}"
    done
    printf '\n# Usually left alone\n'
    for v in POSTGRES_USER POSTGRES_DB; do
        printf '%s=%s\n' "$v" "${!v}"
    done
    printf 'POSTGRES_PASSWORD=%s\n' "$password"
    for v in POSTGRES_MAX_CONNECTIONS PREFECT_SERVER_API_HOST UVICORN_LIMIT_MAX_REQUESTS \
             PREFECT_SERVER_SERVICES_DB_VACUUM_ENABLED \
             PREFECT_SERVER_SERVICES_DB_VACUUM_RETENTION_PERIOD START_TIMEOUT STOP_TIMEOUT \
             START_SETTLE START_ATTEMPTS; do
        printf '%s=%s\n' "$v" "${!v}"
    done
}

cmd_logs() {
    local files=()
    case ${1:-} in
        '') files=("$LOG_DIR/postgres.log" "$LOG_DIR/prefect.log") ;;
        postgres | prefect) files=("$LOG_DIR/$1.log") ;;
        *) die "usage: $PROG logs [postgres|prefect]" ;;
    esac
    exec tail -n 50 -F "${files[@]}"
}

cmd_psql() {
    find_runtime
    [[ -f $POSTGRES_SIF ]] || die "postgres image not found: $POSTGRES_SIF"
    load_password
    cenv PGPASSWORD "$POSTGRES_PASSWORD"
    exec "$CONTAINER_RUNTIME" exec "${RUN_OPTS[@]}" "$POSTGRES_SIF" \
        psql -h 127.0.0.1 -p "$POSTGRES_PORT" -U "$POSTGRES_USER" -d "$POSTGRES_DB" "$@"
}

RUN_TAIL_PID=''
run_cleanup() {
    trap '' INT TERM HUP
    trap - EXIT
    [[ -n $RUN_TAIL_PID ]] && kill "$RUN_TAIL_PID" 2>/dev/null
    log "shutting down"
    cmd_stop
}

# Start both services and stay in the foreground, e.g. in tmux or a batch job.
# The services are stopped cleanly when this process is interrupted.
cmd_run() {
    mkdir -p "$LOG_DIR" || die "cannot create $LOG_DIR"
    touch "$LOG_DIR/postgres.log" "$LOG_DIR/prefect.log"
    tail -n 0 -F "$LOG_DIR/postgres.log" "$LOG_DIR/prefect.log" &
    RUN_TAIL_PID=$!
    trap run_cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP

    cmd_start
    log "running in the foreground; Ctrl-C or SIGTERM stops both services"
    while service_pid postgres >/dev/null && service_pid prefect >/dev/null; do
        sleep 10 &
        wait $! # unlike a plain sleep, wait returns as soon as a signal arrives
    done
    warn "a service exited unexpectedly"
    exit 1
}

usage() {
    cat <<EOF
Usage: $PROG <command>

Run a Prefect server backed by PostgreSQL with Apptainer/Singularity.

Commands:
  start     Start PostgreSQL and the Prefect server in the background
  stop      Stop both (Prefect first, then PostgreSQL)
  restart   stop, then start
  status    Show whether both are running and answering (exit 0 if so)
  run       Start both and stay in the foreground until Ctrl-C / SIGTERM
            (for tmux, screen or a batch job)
  logs      Follow the logs: logs [postgres|prefect]
  env       Print the export line that points Prefect clients at this server
  config    Print every setting as it will be used, defaults filled in
  psql      Open psql on the database; extra arguments are passed to psql
  pull      Download the container images only: pull [--force]
  help      Show this message

Settings are read from
  $CONFIG_FILE
(copy prefect-postgres.conf.example to create it), then from the environment.
README.md describes them. State is kept under
  $PREFECT_STACK_DIR
EOF
}

main() {
    local cmd=${1:-help}
    [[ $# -gt 0 ]] && shift
    case $cmd in
        start) cmd_start ;;
        stop) cmd_stop ;;
        restart) cmd_stop && cmd_start ;;
        status) cmd_status ;;
        run) cmd_run ;;
        logs) cmd_logs "$@" ;;
        env) cmd_env ;;
        config) cmd_config ;;
        psql) cmd_psql "$@" ;;
        pull) cmd_pull "$@" ;;
        help | -h | --help) usage ;;
        *)
            usage >&2
            exit 2
            ;;
    esac
}

main "$@"

#!/bin/sh
# Installs Blypso with Docker, or updates it.
#
#   curl -fsSL https://blypso.seafin.ai/docker.sh | sh
#
# docker/install/build.py in the Blypso repository made this file.
# It writes compose.yaml and .env to the folder blypso in your home folder and starts them.

set -eu
VERSION='0.2.22'
IMAGE='ghcr.io/seafinai/blypso'
IMAGE_FILE='https://github.com/Seafinai/blypso-install/releases/download/docker-v0.2.22/blypso-docker-0.2.22-amd64.tar.gz'       # empty: the image comes from its registry
IMAGE_SHA256='05d14edf859074e97cf9346d6a1d20c753a539d509a7683cd962564b9cbc1642'

say() { printf '%s\n' "$*"; }
die() { printf '\n%s\n' "$*" >&2; exit 1; }

find_docker() {
    command -v docker >/dev/null 2>&1 ||
        die "Blypso runs in Docker, and Docker isn't installed here. Install it from https://docs.docker.com/get-docker/ and run this command again."
    DOCKER=docker
    if ! docker version >/dev/null 2>&1; then
        # On Linux only root and the docker group may use Docker.
        if [ "$(id -u)" != 0 ] && [ "$(uname -s)" = Linux ] && command -v sudo >/dev/null 2>&1; then
            say 'Docker needs administrator rights here, so sudo may ask for your password.'
            sudo docker version >/dev/null 2>&1 && DOCKER='sudo docker'
        fi
        [ "$DOCKER" != docker ] || die 'Docker is installed but not answering. Start it and run this command again.'
    fi
    found=$($DOCKER compose version --short 2>/dev/null | sed 's/^v//') || found=
    case $found in
        2.2[5-9].*|2.[3-9][0-9].*|2.[1-9][0-9][0-9].*|[3-9].*|[1-9][0-9].*) ;;
        *) die "Blypso needs Docker Compose 2.25 or newer; found ${found:-none}. Update Docker and run this command again." ;;
    esac
    engine=$($DOCKER version --format '{{.Server.Version}}' 2>/dev/null) || engine=
    # Before 28 other computers could reach ports meant for this one only.
    case ${engine%%.*} in
        ''|*[!0-9]*) ;;
        *) [ "${engine%%.*}" -ge 28 ] || die "Blypso needs Docker 28 or newer; found $engine. Update Docker and run this command again." ;;
    esac
}

# The time zone's name, like Europe/Paris: Blypso stores and shows local times.
time_zone() {
    for zone in "$@" "${TZ:-}" "$(readlink /etc/localtime 2>/dev/null | sed -n 's#.*/zoneinfo/##p')" \
        "$(cat /etc/timezone 2>/dev/null)" UTC; do
        case $zone in ''|[!A-Za-z]*|*[!A-Za-z0-9/_+-]*) ;; *) break ;; esac
    done
    printf '%s' "$zone"
}

write_files() {
    cat > "$1/compose.yaml" <<'END_OF_FILE'
# Blypso with Docker Compose. The install command writes this file; docs/DOCKER.md explains it.
#
#   port 8440   Blypso in the browser, over HTTPS
#   port 8443   where agents report to
#
# Settings are in the .env file beside this one. An update writes this file again: put changes of
# your own in compose.override.yaml, which Compose reads too.
name: blypso

x-blypso: &blypso
  image: ${BLYPSO_IMAGE:-ghcr.io/seafinai/blypso}:${BLYPSO_VERSION:-latest}
  read_only: true
  cap_drop: [ALL]
  security_opt: ["no-new-privileges:true"]
  logging: &logging
    options: {max-size: 10m, max-file: "3"}

# The same for every service, so that a new address starts them all again.
x-addresses: &addresses
  BLYPSO_ADDRESS: ${BLYPSO_ADDRESS:-}
  BLYPSO_HOSTNAME: ${BLYPSO_HOSTNAME:-}
  BLYPSO_NAMES: ${BLYPSO_NAMES:-}
  BLYPSO_WEB_PORT: ${BLYPSO_WEB_PORT:-8440}
  BLYPSO_GATEWAY_PORT: ${BLYPSO_GATEWAY_PORT:-8443}

services:
  # Runs once and stops: makes the passwords and certificates the others use.
  keys:
    <<: *blypso
    command: keys
    user: root
    cap_add: [CHOWN, DAC_OVERRIDE, SETGID, SETUID]
    network_mode: none
    environment:
      <<: *addresses
    volumes:
      - database-keys:/keys/database
      - app-keys:/keys/app
      - gateway-keys:/keys/gateway
      - web-keys:/keys/web
      - gateway:/gateway
      - web:/web
      - encryption-key:/etc/blypso/key
      - recovery-key:/etc/blypso/recovery
      - data:/data:ro

  # Has no network at all: the app and the gateway reach it over a socket in a shared volume.
  database: &database
    image: postgres:17-alpine@sha256:84962f84a57fd2e6333de040999ad81cb6497e10bbf428579955fec06c5db325
    command: ["postgres", "-c", "listen_addresses=", "-c", "shared_buffers=32MB"]
    user: postgres
    read_only: true
    cap_drop: [ALL]
    security_opt: ["no-new-privileges:true"]
    logging: *logging
    network_mode: none
    restart: unless-stopped
    stop_grace_period: 1m
    shm_size: 256m
    environment:
      POSTGRES_PASSWORD_FILE: /keys/database/superuser-password
      POSTGRES_INITDB_ARGS: --encoding=UTF8 --locale=C --auth-local=scram-sha-256 --auth-host=scram-sha-256
      TZ: ${TZ:-UTC}
    volumes:
      - database-keys:/keys/database:ro
      - database:/var/lib/postgresql/data
      - database-socket:/var/run/postgresql
    tmpfs: [/tmp]
    depends_on:
      keys: {condition: service_completed_successfully}
    healthcheck:
      # While it makes its data folder a script is process 1, and the server that answers is not the real one.
      test: ["CMD-SHELL", "[ \"$$(cat /proc/1/comm)\" = postgres ] && pg_isready -q"]
      interval: 10s
      start_period: 2m
      start_interval: 1s

  # Runs once and stops: the two logins the app and the gateway have.
  roles:
    <<: *database
    # "docker compose restart" starts everything at once, so it waits for the database itself too.
    # On a slow or busy machine psql can lose the connection it opens half way through the file, and the file
    # can be run again, so it is: one try is not the reason an update fails.
    entrypoint: ["sh", "-c", "timeout 120 sh -c 'until pg_isready -q; do sleep 1; done'; for try in 1 2 3 4 5; do psql -X -q -v ON_ERROR_STOP=1 -U postgres -d postgres -f /keys/database/roles.sql && exit 0; sleep 3; done; exit 1"]
    command: []
    restart: "no"
    environment: {PGPASSFILE: /keys/database/pgpass}
    volumes:
      - database-keys:/keys/database:ro
      - database-socket:/var/run/postgresql:ro
    tmpfs: [/tmp, /var/lib/postgresql/data]      # else the image makes a volume without a name each time
    depends_on:
      database: {condition: service_healthy}
    healthcheck: {disable: true}

  app:
    <<: *blypso
    command: app
    hostname: ${BLYPSO_HOSTNAME:-blypso}
    restart: unless-stopped
    stop_grace_period: 30s
    environment:
      <<: *addresses
      BLYPSO_DATABASE_URL: postgresql://blypso@/blypso?host=/var/run/postgresql&passfile=/keys/app/pgpass&require_auth=scram-sha-256
      BLYPSO_FRONT_KEY_FILE: /keys/app/front-key
      # The Update button: set by the install command when this host has the updater (docs/UPDATES.md).
      BLYPSO_UPDATE_ASK: ${BLYPSO_UPDATE_ASK:-}
      BLYPSO_UPDATE_STATUS: ${BLYPSO_UPDATE_STATUS:-}
      BLYPSO_UPDATE_SOURCE: ${BLYPSO_UPDATE_SOURCE:-}      # a mirror, or a test; the signature still counts
      TZ: ${TZ:-UTC}
    networks: [app, front]
    volumes:
      - data:/data
      - app-keys:/keys/app:ro
      - encryption-key:/etc/blypso/key:ro
      # Folders beside this file with the updater, else empty volumes nobody uses.
      - ${BLYPSO_ASK_FOLDER:-update-ask}:/update/ask:z
      - ${BLYPSO_STATUS_FOLDER:-update-status}:/update/status:ro,z
      - database-socket:/var/run/postgresql:ro
    tmpfs: [/tmp]
    depends_on:
      roles: {condition: service_completed_successfully}
    healthcheck:
      test: ["CMD", "python", "/app/docker/run.py", "healthy", "http://127.0.0.1:8080/health"]
      interval: 1m
      timeout: 10s
      start_period: 3m
      start_interval: 2s

  # HTTPS for browsers. The app answers nobody else.
  web:
    <<: *blypso
    command: web
    user: blypso-web
    restart: unless-stopped
    environment:
      <<: *addresses
      BLYPSO_WEB_DIR: /web
      BLYPSO_WEB_UPSTREAM: app:8080
      BLYPSO_FRONT_KEY_FILE: /keys/web/front-key
    ports: ["${BLYPSO_WEB_PORT:-8440}:8440"]
    networks: [front]
    volumes:
      - web:/web          # it renews its own certificate
      - web-keys:/keys/web:ro
    depends_on:
      app: {condition: service_healthy}
    healthcheck:
      test: ["CMD", "python", "/app/docker/run.py", "healthy", "https://127.0.0.1:8440/health"]
      interval: 1m
      timeout: 10s
      start_period: 1m
      start_interval: 2s

  gateway:
    <<: *blypso
    command: gateway
    user: blypso-gateway
    ulimits: {nofile: 16384}        # one for each agent that is connected
    restart: unless-stopped
    environment:
      <<: *addresses
      BLYPSO_GATEWAY_DIR: /gateway
      BLYPSO_GATEWAY_DATABASE_URL_FILE: /keys/gateway/database-url
    ports: ["${BLYPSO_GATEWAY_PORT:-8443}:8443"]
    networks: [gateway]
    volumes:
      - gateway:/gateway
      - gateway-keys:/keys/gateway:ro
      - database-socket:/var/run/postgresql:ro
    depends_on:
      app: {condition: service_healthy}
    healthcheck:
      test: ["CMD", "python", "/app/docker/run.py", "healthy", "http://127.0.0.1:8444/healthz"]
      interval: 1m
      timeout: 10s
      start_period: 1m
      start_interval: 2s

  # Not started: for restoring a backup and for the recovery key (docs/DOCKER.md), like
  #   docker compose run --rm admin secret_key.py --show
  admin:
    <<: *blypso
    profiles: [admin]
    entrypoint: ["python"]
    command: ["db_backup.py", "--help"]
    user: root
    cap_add: [CHOWN, DAC_OVERRIDE, FOWNER, SETGID, SETUID]
    network_mode: none
    environment:
      BLYPSO_DATABASE_URL: postgresql://blypso@/blypso?host=/var/run/postgresql&passfile=/keys/app/pgpass&require_auth=scram-sha-256
      BLYPSO_GATEWAY_DIR: /gateway
      TZ: ${TZ:-UTC}
    volumes:
      - data:/data
      - app-keys:/keys/app:ro
      - encryption-key:/etc/blypso/key
      - recovery-key:/etc/blypso/recovery
      - gateway:/gateway
      - web:/web
      - database-socket:/var/run/postgresql:ro
    tmpfs: [/tmp]

networks:
  app:
  # What faces the network answers but starts no connections to other computers.
  front: &inward
    driver_opts: {com.docker.network.bridge.enable_ip_masquerade: "false"}
  gateway: *inward

volumes:
  data:             # settings, backups and logs
  database:         # all history; belongs together with the three *-keys volumes
  gateway:          # the gateway's certificate authorities; without them every machine pairs again
  web:              # the HTTPS certificate
  encryption-key:   # opens the secrets in the settings
  recovery-key:     # opens the backups: write it down (see `admin` above) and keep it somewhere else
  database-keys:
  app-keys:
  gateway-keys:
  web-keys:
  database-socket:
  update-ask:
  update-status:
END_OF_FILE
    cat > "$1/updater.sh" <<'END_OF_FILE'
#!/bin/sh
# Blypso's updater on the Docker host, behind the Update and Restore buttons. docker.sh writes it beside
# compose.yaml and systemd runs it when the app puts a file into update/ask. An update takes no orders from
# that file: it installs the newest release signed with a key this version trusts, after a backup, and goes
# back if the new one doesn't start. A restore takes a backup's name and key from it, and nothing else. No
# container can use Docker. docs/UPDATES.md.

main() {
    set -u
    umask 077
    DIR=$1
    cd "$DIR" || exit 1
    ASK=update/ask/install
    STATUS=update/status/run.json
    JOURNAL=update/journal
    exec 9>update/lock       # one at a time; the kernel drops the lock when this ends, however it ends
    flock -n 9 || exit 0
    unset COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_PROFILES BLYPSO_VERSION BLYPSO_IMAGE BLYPSO_DIGEST

    if [ -d "$JOURNAL" ]; then
        go_back installing 'The update was cut off.'
    fi
    if [ -e update/restoring ]; then
        restore_cut_off
    fi
    if [ -e update/ask/restore ] || [ -L update/ask/restore ]; then
        restore
    fi
    if [ -e "$ASK" ] || [ -L "$ASK" ]; then
        rm -rf "$ASK" update/ask/download
        update
    elif [ -e update/ask/download ] || [ -L update/ask/download ]; then
        rm -rf update/ask/download
        ahead
    fi
}

setting() { sed -n "s/^$1=//p" .env | tail -n 1; }
compose() { docker compose -p blypso "$@" </dev/null; }

# $1 state, $2 backup, $3 why, for the page.
tell_restore() {
    why=$(printf '%s' "${3:-}" | tr -d '"\\' | tr '\n\t' '  ' | tail -c 500)
    printf '{"state": "%s", "name": "%s", "message": "%s"}\n' "$1" "$2" "$why" > update/status/restore.json.new
    chmod 644 update/status/restore.json.new
    mv update/status/restore.json.new update/status/restore.json
}

# The app's request: a backup's name, then the backup key of the server it came from, or an empty line. The
# app is not trusted with more than that: the file is taken out of its folder before it is looked at, both
# lines may only hold the letters such a name and key have, and the key goes to the restore on its input.
restore() {
    rm -rf update/restore.ask
    mv update/ask/restore update/restore.ask 2>/dev/null || { rm -rf update/ask/restore; return; }
    if [ -L update/restore.ask ] || [ ! -f update/restore.ask ]; then
        rm -rf update/restore.ask
        return
    fi
    target=$(head -c 300 update/restore.ask | sed -n 1p)
    key=$(head -c 300 update/restore.ask | sed -n 2p)
    rm -f update/restore.ask
    name=${target#upload/}
    case $name in db_backup_*) ;; *) return ;; esac
    case ${name#db_backup_} in ''|*[!0-9_-]*) return ;; esac
    case $key in *[!A-Z0-9-]*) return ;; esac
    [ "$target" = "$name" ] || target=/data/db-uploads/$name

    : > update/restoring
    tell_restore restoring "$name"
    code=0
    if compose stop web gateway app >update/restore.log 2>&1; then
        said=$(printf '%s\n' "$key" | docker compose -p blypso run --rm -T admin db_backup.py --restore "$target" --yes --message 2>update/restore.log) || code=$?
    else
        code=1 said='Blypso did not stop. Nothing was changed.'
    fi
    key=''
    if ! compose up -d --wait --remove-orphans >>update/restore.log 2>&1; then
        tell_restore failed "$name" 'Blypso did not start again. On the server: docker compose logs'
    elif [ "$code" != 0 ]; then
        printf '%s\n' "$said" >&2
        tell_restore failed "$name" "${said:-Nothing was changed.}"
    else
        tell_restore 'done' "$name"
    fi
    rm -f update/restoring
}

# The host stopped in the middle: the data of before takes its place again, if the restore had not finished.
restore_cut_off() {
    compose stop web gateway app >/dev/null 2>&1
    compose up -d --wait database >/dev/null 2>&1
    compose run --rm -T admin db_backup.py --undo >update/restore.log 2>&1 || true
    compose up -d --wait --remove-orphans >>update/restore.log 2>&1 || return 0      # tried again next time
    tell_restore failed '' 'The restore was cut off. Look at the settings, then restore again if needed.'
    rm -f update/restoring
}

# $1 state, $2 version, $3 where it failed, $4 why. The texts are ours and Blypso's, made safe for JSON.
tell() {
    why=$(printf '%s' "${4:-}" | tr -d '"\\' | tr '\n\t' '  ' | tail -c 500)
    printf '{"state": "%s", "version": "%s", "failed_at": "%s", "message": "%s"}\n' "$1" "$2" "${3:-}" "$why" > "$STATUS.new"
    chmod 644 "$STATUS.new"
    mv "$STATUS.new" "$STATUS"
}

# The newest signed release's docker.sh, checked by the version that runs now. Prints its version; nothing
# when there is none newer.
fetch() {
    version=$(setting BLYPSO_VERSION)
    set -- --rm --user "$(id -u):$(id -g)" --read-only --cap-drop ALL --security-opt no-new-privileges \
        -v "$DIR/update/dl:/dl:z" --entrypoint python
    mirror=$(setting BLYPSO_UPDATE_SOURCE)
    [ -z "$mirror" ] || set -- "$@" -e "BLYPSO_UPDATE_SOURCE=$mirror"
    docker run "$@" "$(setting BLYPSO_IMAGE):$version" /app/docker/update.py /dl </dev/null
}

ahead() {
    if to=$(fetch 2>&1) && [ -n "$to" ]; then
        docker pull --quiet "$(setting BLYPSO_IMAGE):$to" >/dev/null 2>&1 || true
    fi
}

update() {
    tell downloading ''
    code=0
    to=$(fetch 2>update/error) || code=$?
    if [ "$code" != 0 ]; then
        cat update/error >&2       # all of it for the log, one line for the page
        why="The update couldn't start."
        [ "$code" != 1 ] || why=$(tail -n 1 update/error)
        tell failed '' downloading "$why Nothing was changed."
        return
    fi
    [ -n "$to" ] || { rm -f "$STATUS"; return; }

    tell backup "$to"
    made=$(compose exec -T app python db_backup.py --create --force 2>update/error)
    backup=$(printf '%s' "$made" | sed -n 's/.*"backup_path": *"\([^"]*\)".*/\1/p')
    if [ -z "$backup" ]; then
        tell failed "$to" backup 'The database could not be backed up, so nothing was changed.'
        return
    fi

    # What goes back: the files of the version that runs, and the backup of its data.
    rm -rf "$JOURNAL.new"
    mkdir "$JOURNAL.new"
    cp compose.yaml .env updater.sh "$JOURNAL.new/"
    printf '%s\n' "$backup" > "$JOURNAL.new/backup"
    printf '%s\n' "$to" > "$JOURNAL.new/to"
    docker inspect -f '{{.Image}}' "$(compose ps -q app | head -n 1)" > "$JOURNAL.new/image"
    mv "$JOURNAL.new" "$JOURNAL"

    tell installing "$to"
    if BLYPSO_DIR=$DIR BLYPSO_UPDATER_RUN=1 sh update/dl/docker.sh </dev/null >update/last.log 2>&1 &&
        [ "$(setting BLYPSO_VERSION | sed 's/@.*//')" = "$to" ]; then
        rm -rf "$JOURNAL"
        rm -f "$STATUS" update/error
    else
        go_back installing "The new version did not start. $(grep -v '^$' update/last.log | tail -n 3)"
    fi
}

# The programs, settings and data of before.
go_back() {
    to=$(cat "$JOURNAL/to")
    backup=$(cat "$JOURNAL/backup")
    before=$(cat "$JOURNAL/image")
    tell restarting "$to"
    # Whether a newer app has had the database: then its data goes back too.
    now=$(compose ps --all -q app | head -n 1)
    [ -z "$now" ] || now=$(docker inspect -f '{{.Image}}' "$now")
    compose stop app web gateway >/dev/null 2>&1
    cp "$JOURNAL/compose.yaml" "$JOURNAL/.env" "$JOURNAL/updater.sh" .
    done_=yes
    case $now in
        *"${before#sha256:}"*) ;;
        *)
            compose up -d --wait database >/dev/null 2>&1
            compose run --rm -T admin db_backup.py --restore "$backup" --yes >update/restore.log 2>&1 || done_=no ;;
    esac
    if [ "$done_" = yes ] && compose up -d --wait --remove-orphans >/dev/null 2>&1; then
        rm -rf "$JOURNAL"
        tell failed "$to" "$1" "$2 The version before runs again, with the data it had."
    else
        # The journal stays: the next start of this script tries again.
        tell failed "$to" "$1" "$2 Going back did not work either. The backup is $backup."
    fi
}

# On one line: an update replaces this file while it runs.
main "$@"; exit
END_OF_FILE
}

# This computer's address on the network: what browsers and monitored machines connect to.
own_address() {
    if [ "$(uname -s)" = Darwin ]; then
        ipconfig getifaddr "$(route -n get default 2>/dev/null | sed -n 's/.*interface: //p')"
    elif command -v ip >/dev/null 2>&1; then
        ip -4 route get 192.0.2.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n 1
    else
        hostname -I | tr ' ' '\n' | grep -m 1 -E '^[0-9.]+$'
    fi 2>/dev/null
}

setting() { sed -n "s/^$1=//p" "$DIR/.env" 2>/dev/null | tail -n 1; }

# Where an earlier install command put Blypso, if this Docker has it.
installed_in() {
    $DOCKER ps --all --filter label=com.docker.compose.project=blypso \
        --format '{{.Label "com.docker.compose.project.working_dir"}}' 2>/dev/null | head -n 1
}

# A setting: from this shell, else as it was. Empty ones are left to compose.yaml.
keep() {
    value=$(eval "printf '%s' \"\${$1:-}\"")
    case $1 in BLYPSO_UPDATE_ASK|BLYPSO_UPDATE_STATUS|BLYPSO_ASK_FOLDER|BLYPSO_STATUS_FOLDER) ;; *) [ -n "$value" ] || value=$(setting "$1") ;; esac
    case $value in *[!A-Za-z0-9.,:@/_\ +-]*) die "$1 has a character it can't have: $value" ;; esac
    [ -z "$value" ] || printf '%s=%s\n' "$1" "$value"
}

# The updater behind the Update and Restore buttons: a systemd unit that sees the file the app puts into update/ask.
# Sets the settings the app needs for it, or leaves them empty, and then Blypso shows the command instead.
set_up_updater() {
    BLYPSO_UPDATE_ASK='' BLYPSO_UPDATE_STATUS='' BLYPSO_ASK_FOLDER='' BLYPSO_STATUS_FOLDER=''
    [ -d /run/systemd/system ] && [ "$DOCKER" = docker ] && command -v systemctl >/dev/null 2>&1 || return 0
    case $DIR in *[!A-Za-z0-9./_-]*) return 0 ;; esac
    if [ "$(id -u)" = 0 ]; then
        units=/etc/systemd/system scope='' wanted=multi-user.target
    else
        # Without lingering a user's units stop when the user signs out.
        systemctl --user show-environment >/dev/null 2>&1 || return 0
        if [ "$(loginctl show-user "$(id -un)" --property=Linger --value 2>/dev/null)" != yes ] &&
            ! loginctl enable-linger >/dev/null 2>&1; then
            say "For the Update button in Blypso: sudo loginctl enable-linger $(id -un), then run this command again."
            return 0
        fi
        units=$HOME/.config/systemd/user scope=--user wanted=default.target
    fi
    mkdir -p "$units" "$DIR/update/ask" "$DIR/update/status" "$DIR/update/dl" || return 0
    chmod 755 "$DIR/update" "$DIR/update/status"
    chmod 777 "$DIR/update/ask"         # the app's account puts its file here; the folder above is closed to others
    printf '%s\n' '[Unit]' 'Description=Blypso update, asked for by the app' 'After=docker.service' '[Service]' 'Type=oneshot' \
        "ExecStart=/bin/sh $DIR/updater.sh $DIR" 'TimeoutStartSec=infinity' '[Install]' "WantedBy=$wanted" \
        > "$units/blypso-docker-update.service" || return 0
    printf '%s\n' '[Unit]' 'Description=Blypso update, asked for by the app' '[Path]' "PathExists=$DIR/update/ask/install" \
        "PathExists=$DIR/update/ask/download" \
        "PathExists=$DIR/update/ask/restore" '[Install]' "WantedBy=$wanted" > "$units/blypso-docker-update.path" || return 0
    chmod 644 "$units/blypso-docker-update.service" "$units/blypso-docker-update.path"
    systemctl $scope daemon-reload && systemctl $scope enable blypso-docker-update.service >/dev/null 2>&1 &&
        systemctl $scope enable --now blypso-docker-update.path >/dev/null 2>&1 &&
        systemctl $scope restart blypso-docker-update.path >/dev/null 2>&1 || return 0      # it may watch more than before
    BLYPSO_UPDATE_ASK=/update/ask BLYPSO_UPDATE_STATUS=/update/status/run.json
    BLYPSO_ASK_FOLDER=./update/ask BLYPSO_STATUS_FOLDER=./update/status
}

# The image from the release page, where a release has it there. Its SHA-256 is in this script, which is
# what the release's signature covers.
get_image() {
    [ -n "$IMAGE_FILE" ] && [ "$BLYPSO_IMAGE:$BLYPSO_VERSION" = "$IMAGE:$VERSION" ] &&
        ! $DOCKER image inspect "$IMAGE:$VERSION" >/dev/null 2>&1 || return 0
    say 'Downloading Blypso.'
    curl -fsSL --retry 3 -o "$DIR/image.part" "$IMAGE_FILE" ||
        die 'Blypso could not be downloaded, so nothing was changed.'
    if command -v sha256sum >/dev/null 2>&1; then sum=$(sha256sum < "$DIR/image.part"); else sum=$(shasum -a 256 < "$DIR/image.part"); fi
    [ "${sum%% *}" = "$IMAGE_SHA256" ] || {
        rm -f "$DIR/image.part"
        die 'The download is not the file this version was made with, so nothing was changed.'
    }
    $DOCKER load --quiet < "$DIR/image.part" >/dev/null || die 'Docker could not load Blypso, so nothing was changed.'
    rm -f "$DIR/image.part"
}

# The agent for this computer itself: an ordinary service on it, like on every other host. No container gets
# anything for it. A new install only; after that it updates itself like the others. BLYPSO_AGENT=no leaves it out.
add_agent() {
    [ "${BLYPSO_AGENT:-}" != no ] && [ "$(uname -s)" = Linux ] && [ -d /run/systemd/system ] || return 0
    if [ -e /etc/blypso-agent ] || [ -e /opt/blypso-agent ]; then
        say "
This computer has an agent already. It stays as it is."
        return 0
    fi
    later="To monitor this computer too, use Install agent in Blypso."
    root=''
    if [ "$(id -u)" != 0 ]; then
        if command -v sudo >/dev/null 2>&1 && { sudo -n true 2>/dev/null || (: </dev/tty) 2>/dev/null; }; then
            root=sudo
        else
            say "
The agent for this computer needs root, so it was not installed. $later"
            return 0
        fi
    fi
    say "
Installing the agent on this computer."
    work=$(mktemp -d)
    # Where the gateway sees this computer come from: the token works from there only.
    from=$($DOCKER inspect -f '{{range .NetworkSettings.Networks}}{{.Gateway}} {{end}}' "$($DOCKER compose -p blypso ps -q gateway </dev/null)" 2>/dev/null)
    port=$(setting BLYPSO_GATEWAY_PORT)
    if $DOCKER compose -p blypso cp app:/app/agents/. "$work" </dev/null >/dev/null 2>&1 && [ -f "$work/install-agent.sh" ] &&
        fingerprint=$($DOCKER compose -p blypso exec -T gateway blypso-gateway fingerprint </dev/null) &&
        made=$($DOCKER compose -p blypso exec -T app python own_agent.py token $from </dev/null); then
        printf '%s\n' "$made" | tail -n 1 > "$work/token"
        arch=$(uname -m | sed 's/x86_64/amd64/; s/aarch64/arm64/')
        set -- "$work"/blypso-agent-*-linux-"$arch".tar.gz
        if $root sh "$work/install-agent.sh" --archive "$1" --server "https://127.0.0.1:${port:-8443}" \
            --ca-sha256 "$fingerprint" --token-file "$work/token" </dev/null; then
            $DOCKER compose -p blypso exec -T app python own_agent.py paired </dev/null >/dev/null 2>&1 || true
        else
            say "The agent was not installed; Blypso runs without it. $later"
        fi
    else
        say "This image has no agent for this computer. $later"
    fi
    rm -rf "$work"
}

app_image() {
    id=$($DOCKER compose -p blypso ps --all --quiet app </dev/null 2>/dev/null | head -n 1)
    [ -z "$id" ] || $DOCKER inspect -f '{{.Image}}' "$id" </dev/null 2>/dev/null || true
}

# After an update that came up healthy: the version that runs and the one before it stay, older Blypso
# images go. Only images of Blypso's own name, and never by force, so nothing that is in use goes.
remove_old_images() {
    now=$(app_image)
    [ -n "$1" ] && [ -n "$now" ] && [ "$now" != "$1" ] || return 0
    repository=$(setting BLYPSO_IMAGE)
    [ -n "$repository" ] || return 0
    $DOCKER image ls --no-trunc --format '{{.ID}} {{.Repository}}:{{.Tag}}' "$repository" </dev/null 2>/dev/null |
        while read -r id name; do
            case $id in "$now"|"$1") continue ;; esac
            case $name in *':<none>') name=$id ;; esac
            $DOCKER image rm "$name" </dev/null >/dev/null 2>&1 || true
        done
}

# What would stop Blypso later, said now. Nothing here stops the install.
check_computer() {
    [ -z "${BLYPSO_UPDATER_RUN:-}" ] || return 0      # nobody reads it behind the Update button
    if [ -z "$old" ]; then
        # The figures of docs/guide/server-size.md, for the disk that holds the data.
        kb=$($DOCKER compose -p blypso exec -T database df -Pk /var/lib/postgresql/data </dev/null 2>/dev/null | awk 'NR == 2 { print $4 }')
        case $kb in
            ''|*[!0-9]*) ;;
            *)
                gb=$((kb / 1048576))
                if [ "$gb" -ge 130 ]; then servers=2,000
                elif [ "$gb" -ge 45 ]; then servers=500
                elif [ "$gb" -ge 20 ]; then servers=100
                else servers=''
                fi
                if [ -n "$servers" ]; then say "
Disk space: $gb GB free, enough for about $servers servers."
                else say "
Warning: only $gb GB of disk space is free for Blypso's data. Up to 100 servers needs 20 GB."
                fi ;;
        esac
        address=$(setting BLYPSO_ADDRESS)
        case $address in
            ''|*[!0-9.]*) ;;        # a name, which can follow the computer
            *) say "
Agents and browsers reach Blypso at $address. Give this computer a fixed address or a DNS name:
if the address changes, agents lose the server." ;;
        esac
    fi
    if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
        scope='' fix='sudo systemctl enable docker'
        if $DOCKER info --format '{{.SecurityOptions}}' </dev/null 2>/dev/null | grep -q rootless; then
            scope=--user fix='systemctl --user enable docker'
        fi
        if [ "$(systemctl $scope is-enabled docker.service 2>/dev/null)" = disabled ]; then say "
Warning: Docker does not start when this computer restarts, so Blypso would stay off. To fix it: $fix"
        fi
    fi
    if command -v timedatectl >/dev/null 2>&1 && [ "$(timedatectl show --property=NTPSynchronized --value 2>/dev/null)" = no ]; then say "
Warning: this computer's clock is not synchronized, so alert times can be wrong. To fix it: sudo timedatectl set-ntp true"
    fi
}

main() {
    find_docker
    DIR=${BLYPSO_DIR:-}
    if [ -z "$DIR" ]; then
        DIR=$(installed_in)
        [ -z "$DIR" ] || [ -r "$DIR/.env" ] ||
            die "Blypso is already installed here from $DIR, but its settings in that folder can't be read. Run this command as the user who installed it."
        DIR=${DIR:-$HOME/blypso}
    fi
    umask 077
    mkdir -p "$DIR"
    [ ! -e "$DIR/.env" ] || [ -r "$DIR/.env" ] || die "$DIR/.env can't be read. Run this command as the user who installed Blypso."
    old=$(setting BLYPSO_VERSION)

    BLYPSO_ADDRESS=${BLYPSO_ADDRESS:-$(setting BLYPSO_ADDRESS)}
    if [ -z "$BLYPSO_ADDRESS" ]; then
        ! grep -qi microsoft /proc/version 2>/dev/null ||
            die 'This is Linux inside Windows, whose address other computers cannot reach. Run the Windows command in PowerShell instead, or put BLYPSO_ADDRESS=the.address.of.this.computer before "sh" in the command.'
        BLYPSO_ADDRESS=$(own_address || true)
    fi
    [ -n "$BLYPSO_ADDRESS" ] ||
        die "Could not work out this computer's address. Put BLYPSO_ADDRESS=its.name.or.address before \"sh\" in the command."

    BLYPSO_IMAGE=${BLYPSO_IMAGE:-$IMAGE} BLYPSO_VERSION=${BLYPSO_VERSION:-$VERSION}
    BLYPSO_HOSTNAME=${BLYPSO_HOSTNAME:-$(hostname | cut -d. -f1)}
    TZ=$(time_zone "$(setting TZ)")     # stored times are local ones, so it stays as it was
    names='BLYPSO_IMAGE BLYPSO_VERSION BLYPSO_ADDRESS BLYPSO_HOSTNAME BLYPSO_NAMES BLYPSO_WEB_PORT BLYPSO_GATEWAY_PORT TZ BLYPSO_UPDATE_SOURCE BLYPSO_UPDATE_ASK BLYPSO_UPDATE_STATUS BLYPSO_ASK_FOLDER BLYPSO_STATUS_FOLDER'

    get_image
    set_up_updater
    # Other lines in .env stay; these are written again each time.
    {
        [ ! -f "$DIR/.env" ] || sed -E "/^(# Written by the install command|($(printf '%s' "$names" | tr ' ' '|'))=)/d" "$DIR/.env"
        say '# Written by the install command. Add other settings above this line; see docs/DOCKER.md.'
        for name in $names; do keep "$name"; done
    } > "$DIR/.env.new"
    write_files "$DIR"
    mv "$DIR/.env.new" "$DIR/.env"

    if [ -n "$old" ]; then say "Updating Blypso in $DIR."; else say "Installing Blypso in $DIR."; fi
    # Only what the .env file says counts, not what this shell happens to have set.
    unset $names COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_PROFILES
    cd "$DIR"
    if [ -n "$old" ] && [ -z "${BLYPSO_UPDATER_RUN:-}" ]; then      # the updater made its backup already
        if [ -n "$($DOCKER compose -p blypso ps --quiet --status running app </dev/null)" ]; then
            say 'Making a backup.'
            $DOCKER compose -p blypso exec -T app python db_backup.py --create --force </dev/null >/dev/null ||
                die "The backup failed, so nothing was updated. To update without one: cd $DIR && $DOCKER compose stop app, then run this command again."
        fi
        $DOCKER compose -p blypso pull --quiet database </dev/null ||
            say 'Could not look for a newer PostgreSQL; going on with the one that is here.'
    fi
    before=$(app_image)
    $DOCKER compose -p blypso up --detach --wait --remove-orphans </dev/null ||
        die "Blypso did not start; the reason is above. To see more: cd $DIR && $DOCKER compose logs"
    remove_old_images "$before"
    say "
Blypso is running."
    $DOCKER compose -p blypso exec -T app python /app/docker/run.py welcome </dev/null
    [ -n "$old" ] || add_agent
    check_computer
    say "
To update later, run the install command again.
Free and open source (GNU AGPL v3). Provided as is, without warranty."
}
main "$@"

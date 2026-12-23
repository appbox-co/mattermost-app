#!/bin/bash
# Copyright (c) 2016 Mattermost, Inc. All Rights Reserved.
# See License.txt for license information.

MM_CONFIG=/mm/mattermost/config/config_docker.json
PG_DATA=/var/lib/postgresql/data
# Database superuser password of an install created by this image or a later
# one. Installs created by older images have no file and keep the password
# they were created with.
DB_PASSWORD_FILE=/mm/.db_password
# Created once ConsoleLevel has been changed from DEBUG to INFO, so that a
# level the owner picks later is kept.
CONSOLE_LEVEL_DONE=/mm/.console_level_info
# Exists from before a new database is created until the owner's admin account
# is confirmed. Mattermost only listens on 127.0.0.1 while it exists.
INSTALL_PENDING=/mm/.install_pending

# Writes a new random password file that only the database user can read.
new_db_password() {
    local password
    password=$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')
    if [[ ! $password =~ ^[0-9a-f]{64}$ ]]; then
        echo "Could not generate a database password" >&2
        return 1
    fi
    (umask 077 && printf '%s' "$password" > "$DB_PASSWORD_FILE.new") || return 1
    chown 1000:1000 "$DB_PASSWORD_FILE.new" &&
        mv "$DB_PASSWORD_FILE.new" "$DB_PASSWORD_FILE"
}

# Writes the Mattermost configuration of a new install. The password only
# passes through shell builtins, so it never appears in a command line.
write_config() {
    local template password
    template=$(< /config_docker.json) || return 1
    if [ -s "$DB_PASSWORD_FILE" ]; then
        password=$(< "$DB_PASSWORD_FILE")
    else
        # The database was created by an older image with this password.
        # It only accepts connections from inside the container.
        password=mmdefault
    fi
    (umask 077 && printf '%s\n' "${template/__DB_PASSWORD__/$password}" > "$MM_CONFIG.new") || return 1
    chown 1000:1000 "$MM_CONFIG.new" &&
        mv "$MM_CONFIG.new" "$MM_CONFIG"
}

start_mattermost() {
    cd /mm/mattermost || return 1
    gosu 1000:1000 env "$@" ./bin/mattermost --config=config/config_docker.json &
    mattermost_pid=$!
}

# Creates the owner's account and confirms that it can log in and is the only
# system admin. The password only passes through the environment and pipes.
create_admin() {
    local api=http://127.0.0.1/api/v4 roles admins
    until curl -sf -o /dev/null "$api/system/ping"; do
        kill -0 "$mattermost_pid" 2>/dev/null || return 1
        sleep 1
    done
    jq -n '{email: env.ADMIN_EMAIL, username: env.ADMIN_USERNAME, password: env.ADMIN_PASSWORD}' |
        curl -sS --json @- "$api/users" | jq -r '.message // empty'
    roles=$(jq -n '{login_id: env.ADMIN_USERNAME, password: env.ADMIN_PASSWORD}' |
        curl -sS --json @- "$api/users/login" | jq -r '.roles // empty')
    admins=$(psql -U postgres -d "${POSTGRES_DB:-mattermost}" -Atc \
        "SELECT count(*) FROM users WHERE roles LIKE '%system_admin%'")
    [[ " $roles " == *" system_admin "* && $admins == 1 ]]
}

echo "Starting Postgres"
# Postgres is never running when the container starts, so a postmaster.pid
# left by a container that was killed is stale. Postgres refuses to start if
# the PID in it now belongs to another process in this container.
rm -f "$PG_DATA/postmaster.pid"
mkdir -p /mm "$PG_DATA" /var/run/postgresql
chown -R 1000:1000 /mm /var/lib/postgresql /var/run/postgresql

if [ ! -s "$PG_DATA/PG_VERSION" ] || [ -e "$INSTALL_PENDING" ]; then
    # Never mark an install that has been in use: its database would be
    # deleted below once it is back.
    if [ ! -e "$INSTALL_PENDING" ] && [ -e "$MM_CONFIG" ]; then
        echo "The database of this install is missing; not creating a new one" >&2
        exit 1
    fi
    if [ -z "$ADMIN_EMAIL" ] || [ -z "$ADMIN_USERNAME" ] || [ -z "$ADMIN_PASSWORD" ]; then
        echo "A new install needs ADMIN_EMAIL, ADMIN_USERNAME and ADMIN_PASSWORD" >&2
        exit 1
    fi
    touch "$INSTALL_PENDING" || exit 1
    # Nobody has used this database yet. Start over, in case an earlier start
    # was cut short while creating it.
    find "$PG_DATA" -mindepth 1 -delete || exit 1
fi

# Only Mattermost in this container uses Postgres, so it listens on the
# loopback address only, whatever the database's own configuration says.
postgres_cmd=(/usr/local/bin/docker-entrypoint.sh postgres -c listen_addresses=127.0.0.1)
if [ -s "$PG_DATA/PG_VERSION" ]; then
    gosu 1000:1000 env -u POSTGRES_PASSWORD "${postgres_cmd[@]}" &
else
    # A new database gets its own superuser password, and TCP connections
    # must give it.
    if [ ! -s "$DB_PASSWORD_FILE" ]; then
        new_db_password || exit 1
    fi
    gosu 1000:1000 env -u POSTGRES_PASSWORD \
        POSTGRES_PASSWORD_FILE="$DB_PASSWORD_FILE" \
        POSTGRES_INITDB_ARGS=--auth-host=scram-sha-256 \
        "${postgres_cmd[@]}" &
fi
postgres_pid=$!
mattermost_pid=

stop_postgres() {
    gosu 1000:1000 pg_ctl stop -m fast -w -t 20
    wait "$postgres_pid"
}

# Docker sends the stop signal here. Stop Mattermost first, then shut
# Postgres down cleanly so it does not need crash recovery on the next start.
shutdown() {
    trap - TERM INT
    echo "Stopping Mattermost and Postgres"
    if [ -n "$mattermost_pid" ]; then
        kill -TERM "$mattermost_pid" 2>/dev/null
        wait "$mattermost_pid"
    fi
    stop_postgres
    exit 0
}
trap shutdown TERM INT

until gosu 1000:1000 pg_isready -h 127.0.0.1 -p 5432 -U postgres -d "${POSTGRES_DB:-mattermost}" >/dev/null 2>&1; do
  >&2 echo "Postgres is unavailable - sleeping for 5 seconds"
  sleep 5
done

# Its own flag, so that an install that has to try again does not download
# Mattermost every time.
if [ ! -f /etc/app_downloaded ]; then
    # Copy over files
    cd /mm || exit 1
    if wget -O mattermost-12.0.0-linux-amd64.tar.gz https://releases.mattermost.com/12.0.0/mattermost-12.0.0-linux-amd64.tar.gz &&
        tar -zxvf ./mattermost-12.0.0-linux-amd64.tar.gz; then
        touch /etc/app_downloaded
    elif [ -e "$INSTALL_PENDING" ]; then
        echo "Could not download Mattermost" >&2
        stop_postgres
        exit 1
    fi
fi

if [[ ! -f "$MM_CONFIG" ]]; then
    if ! write_config; then
        echo "Could not write $MM_CONFIG" >&2
        stop_postgres
        exit 1
    fi
fi

# Older images set the console log level to DEBUG. Change it to INFO once.
if [ ! -e "$CONSOLE_LEVEL_DONE" ] && [ -f "$MM_CONFIG" ]; then
    sed -i 's/"ConsoleLevel": "DEBUG"/"ConsoleLevel": "INFO"/' "$MM_CONFIG" &&
        touch "$CONSOLE_LEVEL_DONE"
fi

chown -R 1000:1000 /mm/ /var/lib/postgresql/data

if [ -e "$INSTALL_PENDING" ]; then
    echo "Creating the admin account"
    start_mattermost MM_SERVICESETTINGS_LISTENADDRESS=127.0.0.1:80 || exit 1
    create_admin
    admin_status=$?
    kill -TERM "$mattermost_pid" 2>/dev/null
    wait "$mattermost_pid"
    mattermost_pid=
    if [ "$admin_status" -ne 0 ] || ! rm "$INSTALL_PENDING"; then
        echo "Could not create the admin account" >&2
        stop_postgres
        exit 1
    fi
fi

if [ ! -f /etc/app_configured ]; then
    curl -i -H "Accept: application/json" -H "Content-Type:application/json" -X POST "https://api.cylo.io/v1/apps/installed/$INSTANCE_ID"
    touch /etc/app_configured
fi

echo "Starting platform"
start_mattermost || exit 1
wait "$mattermost_pid"
mattermost_status=$?

# Mattermost exited by itself; keep the container's exit status but still
# leave the database cleanly.
stop_postgres
exit "$mattermost_status"

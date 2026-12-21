#!/usr/bin/env bash
#
# Installs Flarum on first boot, then keeps it in sync with the environment on
# every subsequent boot. Safe to run repeatedly: everything here is idempotent.
#
set -euo pipefail

APP=/flarum/app

: "${DB_HOST:=db}"
: "${DB_PORT:=3306}"
: "${DB_NAME:=flarum}"
: "${DB_USER:=flarum}"
: "${DB_PASS:=}"
: "${DB_PREFIX:=}"

: "${FORUM_URL:=http://localhost:8888}"
: "${FORUM_TITLE:=Flarum}"
: "${ADMIN_USER:=admin}"
: "${ADMIN_PASS:=}"
: "${ADMIN_MAIL:=admin@example.com}"
: "${FLARUM_DEBUG:=false}"
# Default language for the forum. Users can pick any enabled language pack
# from their own settings; this is only what guests and new accounts get.
: "${FORUM_LOCALE:=nl}"

# Primary tags (Flarum's categories) to create on first install, as JSON.
# Set SEED_TAGS_ALWAYS=true to re-run on every boot; the seeder only ever adds
# slugs that are missing, so it never overwrites edits made in the admin panel.
: "${SEED_TAGS_FILE:=$APP/tags.json}"
: "${SEED_TAGS_ALWAYS:=false}"

# Mail. "log" writes messages to storage/logs/flarum.log, which is what you
# want locally: registration confirmation links land in the log instead of
# vanishing into a mail server that isn't there.
: "${MAIL_DRIVER:=log}"
: "${MAIL_FROM:=noreply@localhost}"
: "${MAIL_HOST:=}"
: "${MAIL_PORT:=}"
: "${MAIL_USERNAME:=}"
: "${MAIL_PASSWORD:=}"
: "${MAIL_ENCRYPTION:=}"

# Extensions to enable on top of Flarum's own bundled set, comma separated.
: "${ENABLE_EXTENSIONS:=fof-gamification,fof-webhooks,flarum-lang-dutch,fof-anti-spam}"

# Voting behaviour, applied once at install time. Change them later in
# Admin -> Gamification; this script will not overwrite your choices.
: "${VOTE_FIRST_POST_ONLY:=true}"     # vote on topics only, not on replies
: "${VOTE_ALLOW_SELF_VOTES:=false}"
: "${VOTE_UPVOTES_ONLY:=false}"
: "${VOTE_LIST_LAYOUT:=true}"         # vote arrows on the discussion list
: "${VOTE_SHOW_ON_LIST:=true}"        # vote totals on the discussion list

# Cloudflare Turnstile captcha on sign-up and password reset. Applied on every
# boot when both keys are set; the extension is only enabled then, because
# with it on and no keys, every registration fails verification.
: "${TURNSTILE_SITE_KEY:=}"
: "${TURNSTILE_SECRET_KEY:=}"

log() { printf '[entrypoint] %s\n' "$*"; }
die() { printf '[entrypoint] ERROR: %s\n' "$*" >&2; exit 1; }

bool01() { case "${1,,}" in 1|true|yes|on) echo 1 ;; *) echo 0 ;; esac; }

# Debian's default-mysql-client is MariaDB's; recent versions drop the "mysql"
# compatibility symlink, so take whichever is actually on PATH.
if command -v mariadb >/dev/null 2>&1; then MYSQL_BIN=mariadb; else MYSQL_BIN=mysql; fi

# The MariaDB client does not count MYSQL_PWD as a real password when it
# decides whether to verify the server certificate, so it disabled verification
# and warned about it on every single invocation. Handing the password over in a
# defaults file silences that at the source. The alternative,
# --ssl-verify-server-cert=0, would silence it by permanently opting out of
# certificate verification — harmless against a container on a private network,
# but wrong the day DB_HOST points at a database somewhere else.
DB_DEFAULTS_FILE="$(mktemp /tmp/flarum-my.XXXXXX.cnf)"
chmod 600 "$DB_DEFAULTS_FILE"
trap 'rm -f "$DB_DEFAULTS_FILE"' EXIT
printf '[client]\npassword="%s"\n' \
    "$(printf '%s' "$DB_PASS" | sed 's/\\/\\\\/g; s/"/\\"/g')" > "$DB_DEFAULTS_FILE"

mysql_q() {
    # --defaults-extra-file must come first, before any other option.
    "$MYSQL_BIN" --defaults-extra-file="$DB_DEFAULTS_FILE" --protocol=TCP \
        -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" "$DB_NAME" "$@"
}

flarum() { php "$APP/flarum" "$@"; }

# --- wait for the database ---------------------------------------------------
log "waiting for MySQL at ${DB_HOST}:${DB_PORT} ..."
for _ in $(seq 1 90); do
    if mysql_q -e 'SELECT 1' >/dev/null 2>&1; then
        ready=1
        break
    fi
    sleep 2
done
[ "${ready:-}" = 1 ] || die "database at ${DB_HOST}:${DB_PORT} did not become reachable"
log "database is up"

# Flarum writes absolute asset URLs built from FORUM_URL. Point it at
# "localhost" and the CSS/JS links resolve to the *viewer's* machine, so
# anyone browsing from another host gets unstyled HTML and a dead frontend.
case "$FORUM_URL" in
    *localhost*|*127.0.0.1*)
        log "NOTE: FORUM_URL is ${FORUM_URL} — assets will only load in a browser"
        log "      on this machine. Browsing from another host? Set FORUM_URL to"
        log "      the address you actually type (e.g. http://192.168.1.10:8888)."
        ;;
esac

# --- is Flarum already installed? -------------------------------------------
installed=$(mysql_q -N -B -e \
    "SELECT COUNT(*) FROM information_schema.tables
     WHERE table_schema = DATABASE() AND table_name = '${DB_PREFIX}settings'")

write_config_php() {
    # Generated through PHP so passwords with quotes in them survive.
    DB_HOST="$DB_HOST" DB_PORT="$DB_PORT" DB_NAME="$DB_NAME" DB_USER="$DB_USER" \
    DB_PASS="$DB_PASS" DB_PREFIX="$DB_PREFIX" FORUM_URL="$FORUM_URL" \
    FLARUM_DEBUG="$FLARUM_DEBUG" APP="$APP" \
    php -r '
        $config = [
            "debug" => filter_var(getenv("FLARUM_DEBUG"), FILTER_VALIDATE_BOOLEAN),
            "database" => [
                "driver"         => "mysql",
                "host"           => getenv("DB_HOST"),
                "port"           => (int) getenv("DB_PORT"),
                "database"       => getenv("DB_NAME"),
                "username"       => getenv("DB_USER"),
                "password"       => getenv("DB_PASS"),
                "charset"        => "utf8mb4",
                "collation"      => "utf8mb4_unicode_ci",
                "prefix"         => getenv("DB_PREFIX"),
                "strict"         => false,
                "engine"         => "InnoDB",
                "prefix_indexes" => true,
            ],
            "url"   => rtrim(getenv("FORUM_URL"), "/"),
            "paths" => ["api" => "api", "admin" => "admin"],
        ];
        file_put_contents(getenv("APP")."/config.php", "<?php return ".var_export($config, true).";\n");
    '
}

if [ "$installed" = "0" ]; then
    if [ -z "$ADMIN_PASS" ]; then
        ADMIN_PASS=$(php -r 'echo bin2hex(random_bytes(9));')
        generated_pass=1
    fi

    log "fresh database — installing Flarum"

    # FileDataProvider accepts JSON as well as YAML, and json_encode saves us
    # from hand-escaping anything.
    #
    # The "extensions" key is effectively mandatory. Flarum only falls back to
    # its bundled-extension whitelist when the value is null, but
    # FileDataProvider builds it with explode(',', $config['extensions'] ?? ''),
    # which yields [''] for a missing key — an array that matches no extension.
    # Omit it and the forum installs with *nothing* enabled: no Tags, no
    # Markdown, no Mentions. So we read Flarum's own whitelist and pass that,
    # reproducing exactly what the web installer would have enabled.
    #
    # Only the bundled ones go here. Third-party extensions cannot safely be
    # enabled by the install pipeline: fof/gamification's permissions migration
    # uses the Eloquent Permission model statically, and Eloquent's connection
    # resolver is not bootstrapped during install, so it dies with "Call to a
    # member function connection() on null". They are enabled after the install
    # instead, with the app booted.
    install_file=$(mktemp /tmp/flarum-install.XXXXXX.json)
    FORUM_URL="$FORUM_URL" FORUM_TITLE="$FORUM_TITLE" FLARUM_DEBUG="$FLARUM_DEBUG" \
    DB_HOST="$DB_HOST" DB_PORT="$DB_PORT" DB_NAME="$DB_NAME" DB_USER="$DB_USER" \
    DB_PASS="$DB_PASS" DB_PREFIX="$DB_PREFIX" ADMIN_USER="$ADMIN_USER" \
    ADMIN_PASS="$ADMIN_PASS" ADMIN_MAIL="$ADMIN_MAIL" OUT="$install_file" \
    APP="$APP" \
    php -r '
        require getenv("APP")."/vendor/autoload.php";

        $bundled = class_exists("Flarum\\Install\\Steps\\EnableBundledExtensions")
            ? Flarum\Install\Steps\EnableBundledExtensions::EXTENSION_WHITELIST
            : [];

        file_put_contents(getenv("OUT"), json_encode([
            "debug"   => filter_var(getenv("FLARUM_DEBUG"), FILTER_VALIDATE_BOOLEAN),
            "baseUrl" => rtrim(getenv("FORUM_URL"), "/"),
            "databaseConfiguration" => [
                "driver"   => "mysql",
                "host"     => getenv("DB_HOST"),
                "port"     => (int) getenv("DB_PORT"),
                "database" => getenv("DB_NAME"),
                "username" => getenv("DB_USER"),
                "password" => getenv("DB_PASS"),
                "prefix"   => getenv("DB_PREFIX"),
            ],
            "adminUser" => [
                "username" => getenv("ADMIN_USER"),
                "password" => getenv("ADMIN_PASS"),
                "email"    => getenv("ADMIN_MAIL"),
            ],
            "settings"   => ["forum_title" => getenv("FORUM_TITLE")],
            "extensions" => implode(",", $bundled),
        ], JSON_PRETTY_PRINT));
    '
    # The installer refuses to run unless the base path is writable, and on a
    # read-only root filesystem /flarum/app is not. Its base path is only used
    # for that check and for where config.php goes, so point it at the tmpfs
    # that $APP/config.php links to.
    APP="$APP" php -r '
        require getenv("APP")."/vendor/autoload.php";
        $app = getenv("APP");
        $site = Flarum\Foundation\Site::fromPaths([
            "base"    => "/var/run/flarum",
            "public"  => "$app/public",
            "storage" => "$app/storage",
            "vendor"  => "$app/vendor",
        ]);
        (new Flarum\Console\Server($site))->listen();
    ' -- install --file="$install_file"
    rm -f "$install_file"
    fresh_install=1

    # Drop the settings cache the installer leaves behind, so the enables
    # below read the extension list the installer just committed.
    flarum cache:clear
else
    log "existing database detected — writing config and running migrations"
    write_config_php
    flarum migrate
fi

# --- third-party extensions --------------------------------------------------
# Runs on every boot, not just installs: enabling is a no-op when already on,
# and this picks up extensions added to the image since the forum was created.
IFS=',' read -ra _extensions <<< "$ENABLE_EXTENSIONS"
for ext in "${_extensions[@]}"; do
    ext="$(echo "$ext" | tr -d '[:space:]')"
    [ -n "$ext" ] || continue
    log "enabling $ext"
    flarum extension:enable "$ext"
done

# --- captcha -----------------------------------------------------------------
if [ -n "$TURNSTILE_SITE_KEY" ] && [ -n "$TURNSTILE_SECRET_KEY" ]; then
    # The keys go into SQL unescaped; Cloudflare's are [A-Za-z0-9_-] only.
    for _k in "$TURNSTILE_SITE_KEY" "$TURNSTILE_SECRET_KEY"; do
        [[ "$_k" =~ ^[A-Za-z0-9_-]+$ ]] || die "TURNSTILE_* keys may only contain letters, digits, - and _"
    done
    log "enabling Turnstile captcha"
    flarum extension:enable flectar-turnstile
    mysql_q -e "INSERT INTO \`${DB_PREFIX}settings\` (\`key\`, \`value\`) VALUES
                ('flectar-turnstile.site_key',   '${TURNSTILE_SITE_KEY}'),
                ('flectar-turnstile.secret_key', '${TURNSTILE_SECRET_KEY}')
                ON DUPLICATE KEY UPDATE \`value\` = VALUES(\`value\`);"
else
    log "TURNSTILE_SITE_KEY/TURNSTILE_SECRET_KEY not set: registration has no captcha"
fi

# --- one-time defaults -------------------------------------------------------
sql_set_setting() {
    # $1 = key, $2 = value
    mysql_q -e "INSERT INTO \`${DB_PREFIX}settings\` (\`key\`, \`value\`)
                VALUES ('$1', '$2')
                ON DUPLICATE KEY UPDATE \`value\` = VALUES(\`value\`);"
}

sql_grant() {
    # $1 = group id, $2 = permission. Written as an INSERT..SELECT so it works
    # whether or not the table carries a unique key on (group_id, permission).
    mysql_q -e "INSERT INTO \`${DB_PREFIX}group_permission\` (\`group_id\`, \`permission\`)
                SELECT $1, '$2' FROM DUAL
                WHERE NOT EXISTS (
                    SELECT 1 FROM \`${DB_PREFIX}group_permission\`
                    WHERE \`group_id\` = $1 AND \`permission\` = '$2'
                );"
}

seed_tags() {
    DB_HOST="$DB_HOST" DB_PORT="$DB_PORT" DB_NAME="$DB_NAME" DB_USER="$DB_USER" \
    DB_PASS="$DB_PASS" DB_PREFIX="$DB_PREFIX" \
    php "$APP/seed-tags.php" "$SEED_TAGS_FILE"
}

if [ "${fresh_install:-}" = 1 ]; then
    log "applying voting defaults"

    sql_set_setting 'default_locale' "$FORUM_LOCALE"

    sql_set_setting 'fof-gamification.firstPostOnly'             "$(bool01 "$VOTE_FIRST_POST_ONLY")"
    sql_set_setting 'fof-gamification.allowSelfVotes'            "$(bool01 "$VOTE_ALLOW_SELF_VOTES")"
    sql_set_setting 'fof-gamification.upVotesOnly'               "$(bool01 "$VOTE_UPVOTES_ONLY")"
    sql_set_setting 'fof-gamification.useAlternateLayout'        "$(bool01 "$VOTE_LIST_LAYOUT")"
    sql_set_setting 'fof-gamification.showVotesOnDiscussionPage' "$(bool01 "$VOTE_SHOW_ON_LIST")"

    # The extension's own migration grants discussion.votePosts to Members, but
    # nothing grants the "see votes" permissions — without these the vote
    # counts are hidden from everybody, which looks like a broken install.
    # Group ids: 1 admin, 2 guest, 3 member, 4 moderator.
    sql_grant 2 'discussion.canSeeVotes'    # guests -> everyone
    sql_grant 3 'discussion.canSeeVoters'
    sql_grant 3 'discussion.votePosts'      # belt and braces

    log "seeding categories from $SEED_TAGS_FILE"
    seed_tags

    log "configuring mail (driver: ${MAIL_DRIVER})"
    sql_set_setting 'mail_driver' "$MAIL_DRIVER"
    sql_set_setting 'mail_from'   "$MAIL_FROM"
    if [ "$MAIL_DRIVER" = "smtp" ]; then
        [ -n "$MAIL_HOST" ] || die "MAIL_DRIVER=smtp requires MAIL_HOST"
        sql_set_setting 'mail_host'       "$MAIL_HOST"
        sql_set_setting 'mail_port'       "$MAIL_PORT"
        sql_set_setting 'mail_username'   "$MAIL_USERNAME"
        sql_set_setting 'mail_password'   "$MAIL_PASSWORD"
        sql_set_setting 'mail_encryption' "$MAIL_ENCRYPTION"
    fi
fi

if [ "${fresh_install:-}" != 1 ] && [ "$SEED_TAGS_ALWAYS" = "true" ]; then
    log "seeding categories from $SEED_TAGS_FILE"
    seed_tags
fi

# --- housekeeping ------------------------------------------------------------
# public/assets is a named volume, so files a newer image ships there never
# reach it on their own. Core 1.8.x started loading
# assets/xslt-polyfill/xslt-polyfill.min.js for browsers without XSLT
# (Chrome dropped it), and the missing file broke the whole frontend.
# Publishing on every boot copies whatever the current image carries.
flarum assets:publish
flarum cache:clear

# No chown here: the container runs as www-data, the image already assigns
# ownership at build time, and Docker seeds a named volume with the ownership
# of the image directory it shadows. A chown would only ever fail.

if [ "${generated_pass:-}" = 1 ]; then
    cat <<BANNER

  ============================================================
   Flarum installed.

     URL      : ${FORUM_URL}
     Admin    : ${ADMIN_USER}
     Password : ${ADMIN_PASS}

   No ADMIN_PASS was set, so this one was generated. It is not
   stored anywhere else — copy it now, or set ADMIN_PASS and
   start from an empty database.
  ============================================================

BANNER
fi

# exec replaces this shell, so the EXIT trap would never fire.
rm -f "$DB_DEFAULTS_FILE"
trap - EXIT

log "starting: $*"
exec "$@"

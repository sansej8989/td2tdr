#!/system/bin/sh
MODDIR=${0%/*}

# Placeholder URL для пінгу інсталяції (usage counter). Якщо порожній або
# містить placeholder — запит не виконується. Замініть на реальний endpoint.
INSTALL_PING_URL="__PLACEHOLDER_INSTALL_PING_URL__"

# Версія модуля з module.prop (з дефолтними значеннями на випадок відмови читання)
INSTALL_VERSION="0.0.644"
INSTALL_VERSION_CODE="644"
if [ -f "${MODDIR}/module.prop" ]; then
    _v=$(grep -o '^version=.*' "${MODDIR}/module.prop" 2>/dev/null | cut -d= -f2)
    _vc=$(grep -o '^versionCode=.*' "${MODDIR}/module.prop" 2>/dev/null | cut -d= -f2)
    [ -n "$_v" ] && INSTALL_VERSION="$_v"
    [ -n "$_vc" ] && INSTALL_VERSION_CODE="$_vc"
fi

# Root-менеджер
INSTALL_ROOT_MGR="unknown"
if [ -n "$KSU_VER" ] || [ "$KSU" = "true" ] || [ -n "$KSU_KERNEL_VER_CODE" ]; then
    INSTALL_ROOT_MGR="ksu"
elif [ -n "$MAGISK_VER" ] || [ -n "$MAGISK_VER_CODE" ]; then
    INSTALL_ROOT_MGR="magisk"
fi

# Версія Android SDK
INSTALL_ANDROID_SDK=$(getprop ro.build.version.sdk 2>/dev/null)
[ -z "$INSTALL_ANDROID_SDK" ] && INSTALL_ANDROID_SDK="0"

# Чекаємо, поки система повністю завантажиться і storage буде змонтоване
while [ "$(getprop sys.boot_completed)" != "1" ]; do
    sleep 1
done
sleep 5

SRC="/storage/emulated/0/Android/data/com.hutchgames.cccg/files/Garage.dat"
SRC_USER="/storage/emulated/0/Android/data/com.hutchgames.cccg/files/user.dat"
DST_DIR="/storage/emulated/0/Download/td2tdr_sync"
DST="$DST_DIR/Garage.dat"
DST_USER="$DST_DIR/user.dat"
BACKUP_CONF="$DST_DIR/backup.conf"
LOG="$MODDIR/sync.log"
LOG_MAX_LINES=200

# --- PID-lock: запобігаємо дублюванню екземплярів service.sh ---
PIDFILE="$MODDIR/service.pid"
if [ -f "$PIDFILE" ]; then
    OLDPID=$(cat "$PIDFILE" 2>/dev/null)
    if [ -n "$OLDPID" ] && kill -0 "$OLDPID" 2>/dev/null; then
        echo "Another instance is already running (PID $OLDPID), exiting."
        exit 0
    fi
    rm -f "$PIDFILE"
fi
echo $$ > "$PIDFILE"
trap 'rm -f "$PIDFILE"' EXIT

# --- Файл життєдіяльності для WebUI (heartbeat) ---
ALIVE_FILE="$MODDIR/service.alive"
touch "$ALIVE_FILE" 2>/dev/null || true

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') $1" >> "$LOG"
    # Ротація логів: тримаємо лише останні LOG_MAX_LINES рядків
    # Ротація логів: тримаємо лише останні LOG_MAX_LINES рядків.
    # v0.0.616: тимчасовий файл із PID-суфіксом. Раніше шлях був статичним
    # (${LOG}.tmp), тож паралельний log() з іншого процесу міг перезаписати
    # файл у польоті, і mv переносив обрізаний вміст у sync.log.
    # PID-суфікс робить файли неперетинними між процесами.
    if [ -f "$LOG" ] && [ "$(wc -l < "$LOG")" -gt "$LOG_MAX_LINES" ]; then
        tail -n "$LOG_MAX_LINES" "$LOG" > "${LOG}.tmp.$$" 2>/dev/null && mv -f "${LOG}.tmp.$$" "$LOG"
    fi
}

# --- Неблокуючий пінг інсталяції (usage counter) ---
send_install_ping() {
    local install_id_file="$DST_DIR/install_id"
    local install_id=""
    [ -f "$install_id_file" ] && install_id=$(cat "$install_id_file" 2>/dev/null)
    [ -z "$install_id" ] && return 0

    case "$INSTALL_PING_URL" in
        ""|__PLACEHOLDER_*|*placeholder*) return 0 ;;
    esac

    command -v curl >/dev/null 2>&1 || return 0

    local payload
    payload=$(printf '{"install_id":"%s","version":"%s","versionCode":%s,"rootMgr":"%s","sdk":%s,"ts":%s}' \
        "$install_id" "$INSTALL_VERSION" "$INSTALL_VERSION_CODE" "$INSTALL_ROOT_MGR" "$INSTALL_ANDROID_SDK" "$(date +%s)")
    (
        curl -s --connect-timeout 5 --max-time 10 -X POST \
            -H "Content-Type: application/json" -d "$payload" "$INSTALL_PING_URL" \
            >/dev/null 2>&1 || true
    ) &
}

# --- Перевірка прав root ---
if [ "$(id -u)" != "0" ] && ! command -v su >/dev/null 2>&1; then
    echo "FATAL: no root available" >&2
    exit 1
fi

mkdir -p "$DST_DIR" || {
    log "Не вдалося створити $DST_DIR"
    exit 1
}

# Пінг інсталяції у фоні — не блокує запуск служби та синхронізацію Garage.dat.
send_install_ping

# --- Force per-app language via Android's official LocaleManager API ---
# Android 13+ lets each app have its own UI language independent of the
# system language. This is the mechanism Settings > Apps > App language uses.
# Reads the locale chosen in the WebUI dropdown (${MODDIR}/locale, e.g.
# "ru_RU"); defaults to ru_RU if nothing was chosen yet.
GAME_PKG="com.hutchgames.cccg"
if [ -f "${MODDIR}/locale" ] && [ -s "${MODDIR}/locale" ]; then
    TARGET_LOCALE=$(cat "${MODDIR}/locale")
else
    TARGET_LOCALE="ru_RU"
fi
# Convert xx_YY -> xx-YY (BCP-47, required by `cmd locale`)
TARGET_BCP47=$(echo "$TARGET_LOCALE" | tr '_' '-')

if command -v cmd >/dev/null 2>&1; then
    cmd locale set-app-locales "$GAME_PKG" --user 0 --locales "$TARGET_BCP47" >> "$LOG" 2>&1
    CUR_APP_LOCALE=$(cmd locale get-app-locales "$GAME_PKG" --user 0 2>&1)
    log "Per-app locale for $GAME_PKG -> $TARGET_BCP47 (verify: $CUR_APP_LOCALE)"

    # Force-stop the game so it re-reads the locale fresh on next launch,
    # rather than keeping whatever it initialized with earlier this boot.
    if command -v am >/dev/null 2>&1; then
        am force-stop "$GAME_PKG" >> "$LOG" 2>&1
        log "Force-stopped $GAME_PKG to apply new locale on next launch"
    fi
else
    log "cmd binary not available, skipping per-app locale override"
fi

# Retry the sed-based prefs patch too, as a belt-and-suspenders fallback
# in case the app doesn't honor per-app locale for its own custom language key.
# Only touch it if the game isn't currently running, to avoid racing a live save.
if ! pidof "$GAME_PKG" >/dev/null 2>&1; then
    sh "${MODDIR}/set_locale.sh"
fi

sync_file() {
    sh "${MODDIR}/sync_now.sh"
}

# Початкова синхронізація одразу після завантаження — користувач не має
# побачити пусту папку при першому відкритті WebUI.
sync_file

# Ретрай: якщо джерела ще не існувало на момент завантаження (гра не
# запускалась після оновлення) — чекаємо і пробуємо ще раз.
if [ ! -f "$SRC" ] && [ ! -f "/data/media/0/Android/data/com.hutchgames.cccg/files/Garage.dat" ]; then
    sleep 20
    sync_file
fi

# v0.0.516: мінімальний інтервал між гарантованими записами знімків.
# Якщо гра відкрита тривалий час без змін Garage.dat, polling/inotifywait
# можуть довго не спрацьовувати — а нам потрібен хоча б один знімок на
# HISTORY_FORCE_INTERVAL секунд, щоб зафіксувати зміни Cash/Gold/Prestige,
# які гра пише окремо від Garage.dat.
HISTORY_FORCE_INTERVAL=21600  # 6 годин
LAST_HISTORY_FORCE=$(date +%s)

maybe_force_history() {
    local NOW
    NOW=$(date +%s)
    if [ $((NOW - LAST_HISTORY_FORCE)) -ge $HISTORY_FORCE_INTERVAL ]; then
        log "force: періодичний запис знімка (≥ $HISTORY_FORCE_INTERVAL с)"
        sync_file
        LAST_HISTORY_FORCE=$NOW
    fi
}

# --- щоденний бекап (22:00–23:00) -----------------------------------------
backup_enabled() {
    [ -f "$BACKUP_CONF" ] || return 1
    grep -q '^enabled=1$' "$BACKUP_CONF" 2>/dev/null
}

backup_done_today() {
    local MARKER="$DST_DIR/backups/.last_backup"
    [ -f "$MARKER" ] || return 1
    grep -q "^$(date +%Y-%m-%d)$" "$MARKER" 2>/dev/null
}

do_daily_backup_check() {
    local HOUR enabled done_today result
    HOUR=$(date +%H)
    HOUR=${HOUR#0}
    # Вікно 22:00 і пізніше (без верхньої межі)
    if [ "$HOUR" -ge 22 ]; then
        if backup_enabled; then enabled=1; else enabled=0; fi
        if backup_done_today; then done_today=1; else done_today=0; fi
        if [ "$enabled" -eq 1 ] && [ "$done_today" -eq 0 ]; then
            log "daily backup: вікно 22:00+, бекапи увімкнені, ще не робилися сьогодні"
            sh "${MODDIR}/sync_now.sh" do_daily_backup
            result=$?
            log "daily backup: enabled=$enabled done_today=$done_today result=$result"
        fi
    fi
}

# Якщо є inotifywait (busybox) — стежимо за файлом у реальному часі
if command -v inotifywait >/dev/null 2>&1; then
    log "Запускаю режим стеження через inotifywait"
    while true; do
        touch "$ALIVE_FILE" 2>/dev/null || true
        inotifywait -e close_write,create,moved_to -t $HISTORY_FORCE_INTERVAL \
            "$(dirname "$SRC")" 2>/dev/null | grep -q "Garage.dat" && sync_file
        # Якщо inotifywait нічого не дав за HISTORY_FORCE_INTERVAL секунд
        # (через -t), все одно виконуємо sync для запису знімка.
        maybe_force_history
        do_daily_backup_check
    done
else
    # Резервний варіант — періодична перевірка за розміром + mtime.
    # Інтервал 60с з адаптивним backoff до 300с, якщо змін довго немає:
    # процесор практично не навантажується (один stat на цикл).
    log "inotifywait недоступний, перехід на опитування (розмір+mtime)"
    LAST_MTIME=""
    LAST_SIZE=""
    POLL=60
    POLL_MAX=300
    while true; do
        touch "$ALIVE_FILE" 2>/dev/null || true
        if [ -f "$SRC" ]; then
            CUR_MTIME=$(stat -c %Y "$SRC" 2>/dev/null)
            CUR_SIZE=$(stat -c %s "$SRC" 2>/dev/null)
            # Копіюємо лише коли дійсно змінилися розмір або timestamp
            if [ -n "$CUR_MTIME" ] && { [ "$CUR_MTIME" != "$LAST_MTIME" ] || [ "$CUR_SIZE" != "$LAST_SIZE" ]; }; then
                sync_file
                LAST_MTIME="$CUR_MTIME"
                LAST_SIZE="$CUR_SIZE"
                POLL=60   # була зміна — повертаємось до швидкого опитування
            else
                # без змін — сповільнюємось, економимо батарею
                if [ "$POLL" -lt "$POLL_MAX" ]; then
                    POLL=$((POLL * 2))
                    [ "$POLL" -gt "$POLL_MAX" ] && POLL=$POLL_MAX
                fi
            fi
        fi
        sleep $POLL
        # Періодичний примусовий sync — гарантує знімок раз на 6 годин,
        # навіть якщо mtime файлу не змінився (гра могла оновити лише user.dat
        # або просто тримати сесію без збереження Garage.dat).
        maybe_force_history
        do_daily_backup_check
    done
fi

#!/usr/bin/env bash
#
# supervision.sh - Supervision de services auto-hébergés
#
# Vérifie la disponibilité de services (HTTP, systemd, Docker) et mesure leur
# temps de réponse, relève l'état de l'hôte (disque, mémoire, charge, GPU
# NVIDIA via nvidia-smi, dernières connexions et échecs SSH),
# historise les relevés dans un fichier CSV, alerte lors des changements
# d'état (franchissement ou retour sous un seuil) et génère une page HTML de
# synthèse servie par Apache.
#
# Codes de retour (convention Nagios / Centreon) :
#   0 OK        tous les contrôles sont nominaux
#   1 WARNING   au moins un seuil d'avertissement franchi
#   2 CRITICAL  au moins un seuil critique franchi ou un service indisponible
#   3 UNKNOWN   contrôle impossible, erreur d'usage, de configuration ou
#               instance déjà en cours
#
# Auteur  : Théo BLAISE - SYSE336 Administration Linux Shell (EPSI) - 2026
# Licence : MIT

set -euo pipefail
export LC_ALL=C
umask 022

readonly VERSION="1.2.0"
readonly PROG=${0##*/}

# Codes de retour normalisés
readonly E_OK=0 E_UNKNOWN=3
# Gravité (pour l'agrégation) et code de sortie de chaque état
declare -rA RANK=([OK]=0 [UNKNOWN]=1 [WARNING]=2 [CRITICAL]=3)
declare -rA EXITCODE=([OK]=0 [WARNING]=1 [CRITICAL]=2 [UNKNOWN]=3)

# Paramètres d'exécution (modifiables par les options)
CONFIG_FILE=${SUPERVISION_CONF:-/etc/supervision/supervision.conf}
DRY_RUN=0
VERBOSE=0
ONLY_SERVICE=""

# État interne
LOG_TO_FILE=0
LOCK_FD=""
TMP_PATH=""
NOW_EPOCH=""
NOW_ISO=""
HOST_NAME=""
GLOBAL_STATUS=OK

declare -A CFG=()
declare -a SERVICES=()
declare -a TMP_FILES=()
declare -A PREV_STATE=()
declare -A COUNT=([OK]=0 [WARNING]=0 [CRITICAL]=0 [UNKNOWN]=0)
declare -a R_KEY=() R_TYPE=() R_NAME=() R_STATUS=() R_VALUE=() R_UNIT=() R_DETAIL=()
declare -a PERFDATA=()
declare -a LOGINS=()   # dernières connexions : utilisateur|terminal|origine|début|fin|durée

# Clés autorisées dans le fichier de configuration
readonly CONFIG_KEYS=" DISK_PATHS DISK_WARN DISK_CRIT MEM_WARN MEM_CRIT LOAD_WARN \
LOAD_CRIT RESP_WARN_MS RESP_CRIT_MS HTTP_TIMEOUT CSV_FILE LOG_FILE STATE_FILE \
HTML_FILE HTML_HISTORY HTML_REFRESH LOCK_FILE RETENTION_DAYS ALERT_SYSLOG \
ALERT_WEBHOOK GPU_CHECK GPU_MEM_WARN GPU_MEM_CRIT GPU_TEMP_WARN GPU_TEMP_CRIT \
LOGIN_CHECK LOGIN_HISTORY LOGIN_WINDOW_H LOGIN_FAILED_WARN LOGIN_FAILED_CRIT "
# Clés facultatives : les seuils GPU (resp. connexions) ne sont exigés que si
# GPU_CHECK=yes (resp. LOGIN_CHECK=yes).
readonly OPTIONAL_KEYS=" ALERT_WEBHOOK GPU_CHECK GPU_MEM_WARN GPU_MEM_CRIT GPU_TEMP_WARN GPU_TEMP_CRIT \
LOGIN_CHECK LOGIN_HISTORY LOGIN_WINDOW_H LOGIN_FAILED_WARN LOGIN_FAILED_CRIT "
readonly GPU_KEYS="GPU_MEM_WARN GPU_MEM_CRIT GPU_TEMP_WARN GPU_TEMP_CRIT"
readonly LOGIN_KEYS="LOGIN_HISTORY LOGIN_WINDOW_H LOGIN_FAILED_WARN LOGIN_FAILED_CRIT"

###############################################################################
# Interface
###############################################################################

# Affiche l'aide sur stderr.
usage() {
    cat >&2 <<EOF
Usage : $PROG [-c FICHIER] [-n] [-v] [-s SERVICE] [-V] [-h]

Supervise des services auto-hébergés (HTTP, systemd, Docker) et l'état de
l'hôte (disque, mémoire, charge, GPU NVIDIA si GPU_CHECK=yes, dernières
connexions et échecs SSH si LOGIN_CHECK=yes). Historise en CSV, alerte aux changements
d'état et génère une page HTML de synthèse.

Options :
  -c FICHIER  fichier de configuration
              (défaut : \$SUPERVISION_CONF ou /etc/supervision/supervision.conf)
  -n          mode simulation : les contrôles (lecture seule) sont effectués
              mais rien n'est écrit (CSV, HTML, état, journal) et aucune
              alerte n'est diffusée
  -v          mode verbeux (affiche les messages DEBUG)
  -s SERVICE  ne contrôle que ce service (pas de métriques hôte, pas de HTML)
  -V          affiche la version
  -h          affiche cette aide

Sorties :
  stdout  données : une ligne par contrôle, puis une synthèse au format Nagios
  stderr  journal horodaté (DEBUG, INFO, WARN, ERROR, ALERT)

Codes de retour :
  0 OK   1 WARNING   2 CRITICAL   3 UNKNOWN (erreur d'usage, de configuration,
  contrôle impossible ou instance déjà en cours)
EOF
}

# Analyse les options de la ligne de commande.
parse_args() {
    local opt
    OPTIND=1
    while getopts ":hc:nvs:V" opt; do
        case $opt in
            h) usage; exit "$E_OK" ;;
            c) CONFIG_FILE=$OPTARG ;;
            n) DRY_RUN=1 ;;
            v) VERBOSE=1 ;;
            s) ONLY_SERVICE=$OPTARG ;;
            V) printf '%s %s\n' "$PROG" "$VERSION"; exit "$E_OK" ;;
            :) log ERROR "l'option -$OPTARG attend un argument"; usage; exit "$E_UNKNOWN" ;;
            *) log ERROR "option inconnue : -$OPTARG"; usage; exit "$E_UNKNOWN" ;;
        esac
    done
    shift $((OPTIND - 1))
    if (($# > 0)); then
        log ERROR "argument inattendu : $1"
        usage
        exit "$E_UNKNOWN"
    fi
}

###############################################################################
# Journalisation et utilitaires
###############################################################################

# log NIVEAU MESSAGE... : journal horodaté sur stderr (et dans LOG_FILE).
log() {
    local level=$1 ts line
    shift
    if [[ $level == DEBUG ]] && ((!VERBOSE)); then
        return 0
    fi
    printf -v ts '%(%Y-%m-%dT%H:%M:%S%z)T' -1
    line="$ts [$level] $*"
    printf '%s\n' "$line" >&2
    if ((LOG_TO_FILE)); then
        printf '%s\n' "$line" >>"${CFG[LOG_FILE]}" || true
    fi
}

# Journalise une erreur et termine avec le code UNKNOWN.
die() {
    log ERROR "$*"
    exit "$E_UNKNOWN"
}

# Supprime les espaces en début et fin de chaîne.
trim() {
    local s=$1
    s=${s#"${s%%[![:space:]]*}"}
    s=${s%"${s##*[![:space:]]}"}
    printf '%s' "$s"
}

is_uint() { [[ $1 =~ ^[0-9]+$ ]]; }
is_number() { [[ $1 =~ ^[0-9]+([.][0-9]+)?$ ]]; }

# Vrai si $1 >= $2 (comparaison décimale).
num_ge() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a >= b) }'; }

# Crée le répertoire $1 si besoin et vérifie qu'il est accessible en écriture.
ensure_dir() {
    if ! mkdir -p -- "$1" 2>/dev/null; then
        die "impossible de créer le répertoire : $1"
    fi
    if [[ ! -w $1 ]]; then
        die "répertoire non accessible en écriture : $1"
    fi
}

# Crée un fichier temporaire dans le répertoire $1 (chemin dans TMP_PATH).
# Il sera supprimé par cleanup() s'il n'a pas été déplacé entre-temps.
make_tmp() {
    if ! TMP_PATH=$(mktemp "$1/.supervision.XXXXXX" 2>/dev/null); then
        die "impossible de créer un fichier temporaire dans $1"
    fi
    TMP_FILES+=("$TMP_PATH")
}

# Échappe une chaîne pour l'insérer dans du HTML.
html_escape() {
    local s=$1
    s=${s//'&'/'&amp;'}
    s=${s//'<'/'&lt;'}
    s=${s//'>'/'&gt;'}
    s=${s//'"'/'&quot;'}
    printf '%s' "$s"
}

# Échappe une chaîne pour l'insérer dans du JSON.
json_escape() {
    local s=$1
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    printf '%s' "$s"
}

###############################################################################
# Robustesse : nettoyage, signaux, verrou
###############################################################################

# Supprime les fichiers temporaires et libère le verrou (trap EXIT).
# shellcheck disable=SC2329  # appelée par trap, invisible pour l'analyse statique
cleanup() {
    if ((${#TMP_FILES[@]} > 0)); then
        rm -f -- "${TMP_FILES[@]}"
    fi
    if [[ -n $LOCK_FD ]]; then
        exec {LOCK_FD}>&-
    fi
}

# Interruption par un signal : on journalise et on sort en UNKNOWN.
# shellcheck disable=SC2329  # appelée par trap, invisible pour l'analyse statique
on_signal() {
    log WARN "signal $1 reçu, arrêt anticipé"
    exit "$E_UNKNOWN"
}

# Verrou d'instance unique (flock non bloquant).
acquire_lock() {
    local lock=${CFG[LOCK_FILE]}
    ensure_dir "$(dirname -- "$lock")"
    if ! { exec {LOCK_FD}>>"$lock"; } 2>/dev/null; then
        LOCK_FD=""
        die "impossible d'ouvrir le verrou : $lock"
    fi
    if ! flock -n "$LOCK_FD"; then
        die "une autre instance est déjà en cours (verrou $lock)"
    fi
    log DEBUG "verrou acquis : $lock"
}

###############################################################################
# Configuration
###############################################################################

# Lit le fichier de configuration CLE=valeur (aucun code n'est exécuté).
load_config() {
    local file=$1 raw line key value n=0
    [[ -f $file ]] || die "fichier de configuration introuvable : $file"
    [[ -r $file ]] || die "fichier de configuration illisible : $file"

    while IFS= read -r raw || [[ -n $raw ]]; do
        n=$((n + 1))
        line=$(trim "$raw")
        if [[ -z $line || $line == \#* ]]; then
            continue
        fi
        if [[ $line != *=* ]]; then
            die "$file:$n : ligne invalide (attendu CLE=valeur)"
        fi
        key=$(trim "${line%%=*}")
        value=$(trim "${line#*=}")
        if [[ $value =~ ^\"(.*)\"$ ]]; then
            value=${BASH_REMATCH[1]}
        fi
        if [[ $key == SERVICE ]]; then
            SERVICES+=("$value")
        elif [[ $CONFIG_KEYS == *" $key "* ]]; then
            CFG[$key]=$value
        else
            die "$file:$n : clé inconnue « $key »"
        fi
    done <"$file"
    log DEBUG "configuration lue : $file (${#SERVICES[@]} service(s))"
}

# Vérifie qu'une clé obligatoire est renseignée.
require_key() {
    if [[ -z ${CFG[$1]:-} ]]; then
        die "paramètre obligatoire manquant dans la configuration : $1"
    fi
}

# Vérifie un couple de seuils (avertissement <= critique).
validate_pair() {
    local warn=$1 crit=$2
    if ! num_ge "${CFG[$crit]}" "${CFG[$warn]}"; then
        die "$warn (${CFG[$warn]}) doit être inférieur ou égal à $crit (${CFG[$crit]})"
    fi
}

# Valide l'ensemble de la configuration.
validate_config() {
    local key spec name type target extra
    local -A seen=()

    for key in $CONFIG_KEYS; do
        if [[ $OPTIONAL_KEYS != *" $key "* ]]; then
            require_key "$key"
        fi
    done

    for key in DISK_WARN DISK_CRIT MEM_WARN MEM_CRIT; do
        if ! is_uint "${CFG[$key]}" || ((10#${CFG[$key]} > 100)); then
            die "$key doit être un entier entre 0 et 100 (reçu : ${CFG[$key]})"
        fi
    done
    for key in RESP_WARN_MS RESP_CRIT_MS HTTP_TIMEOUT HTML_HISTORY HTML_REFRESH RETENTION_DAYS; do
        if ! is_uint "${CFG[$key]}"; then
            die "$key doit être un entier positif (reçu : ${CFG[$key]})"
        fi
    done
    for key in LOAD_WARN LOAD_CRIT; do
        if ! is_number "${CFG[$key]}"; then
            die "$key doit être un nombre décimal (reçu : ${CFG[$key]})"
        fi
    done
    if ((10#${CFG[HTTP_TIMEOUT]} == 0)); then
        die "HTTP_TIMEOUT doit être strictement positif"
    fi
    validate_pair DISK_WARN DISK_CRIT
    validate_pair MEM_WARN MEM_CRIT
    validate_pair LOAD_WARN LOAD_CRIT
    validate_pair RESP_WARN_MS RESP_CRIT_MS

    if [[ ${CFG[DISK_PATHS]} == *,* ]]; then
        die "DISK_PATHS : chemins séparés par des espaces, sans virgule"
    fi
    validate_gpu_config
    validate_login_config

    if [[ ${CFG[ALERT_SYSLOG]} != yes && ${CFG[ALERT_SYSLOG]} != no ]]; then
        die "ALERT_SYSLOG doit valoir yes ou no (reçu : ${CFG[ALERT_SYSLOG]})"
    fi
    if [[ -n ${CFG[ALERT_WEBHOOK]:-} && ! ${CFG[ALERT_WEBHOOK]} =~ ^https?:// ]]; then
        die "ALERT_WEBHOOK doit être une URL http(s)"
    fi

    if ((${#SERVICES[@]} == 0)); then
        die "aucun service déclaré (lignes SERVICE=nom|type|cible)"
    fi
    for spec in "${SERVICES[@]}"; do
        IFS='|' read -r name type target extra <<<"$spec"
        if [[ ! $name =~ ^[A-Za-z0-9_.-]+$ ]]; then
            die "SERVICE « $spec » : nom invalide (lettres, chiffres, . _ -)"
        fi
        if [[ -n ${seen[$name]:-} ]]; then
            die "SERVICE « $name » déclaré deux fois"
        fi
        seen[$name]=1
        if [[ -z $target || -n $extra ]]; then
            die "SERVICE « $spec » : format attendu nom|type|cible"
        fi
        case $type in
            http)
                if [[ ! $target =~ ^https?:// ]]; then
                    die "SERVICE « $name » : l'URL doit commencer par http:// ou https://"
                fi
                ;;
            systemd | docker) ;;
            *) die "SERVICE « $name » : type « $type » inconnu (http, systemd, docker)" ;;
        esac
    done

    if [[ -n $ONLY_SERVICE && -z ${seen[$ONLY_SERVICE]:-} ]]; then
        die "service « $ONLY_SERVICE » absent de la configuration"
    fi
    log DEBUG "configuration valide"
}

# Valide la section GPU : GPU_CHECK=yes|no (défaut no) et, si yes, ses seuils.
validate_gpu_config() {
    local key
    CFG[GPU_CHECK]=${CFG[GPU_CHECK]:-no}
    if [[ ${CFG[GPU_CHECK]} != yes && ${CFG[GPU_CHECK]} != no ]]; then
        die "GPU_CHECK doit valoir yes ou no (reçu : ${CFG[GPU_CHECK]})"
    fi
    if [[ ${CFG[GPU_CHECK]} == no ]]; then
        return 0
    fi
    for key in $GPU_KEYS; do
        require_key "$key"
        if ! is_uint "${CFG[$key]}"; then
            die "$key doit être un entier positif (reçu : ${CFG[$key]})"
        fi
    done
    if ((10#${CFG[GPU_MEM_WARN]} > 100 || 10#${CFG[GPU_MEM_CRIT]} > 100)); then
        die "GPU_MEM_WARN et GPU_MEM_CRIT doivent être compris entre 0 et 100"
    fi
    validate_pair GPU_MEM_WARN GPU_MEM_CRIT
    validate_pair GPU_TEMP_WARN GPU_TEMP_CRIT
}

# Valide la section connexions : LOGIN_CHECK=yes|no (défaut no) et, si yes, ses paramètres.
validate_login_config() {
    local key
    CFG[LOGIN_CHECK]=${CFG[LOGIN_CHECK]:-no}
    if [[ ${CFG[LOGIN_CHECK]} != yes && ${CFG[LOGIN_CHECK]} != no ]]; then
        die "LOGIN_CHECK doit valoir yes ou no (reçu : ${CFG[LOGIN_CHECK]})"
    fi
    if [[ ${CFG[LOGIN_CHECK]} == no ]]; then
        return 0
    fi
    for key in $LOGIN_KEYS; do
        require_key "$key"
        if ! is_uint "${CFG[$key]}"; then
            die "$key doit être un entier positif (reçu : ${CFG[$key]})"
        fi
    done
    if ((10#${CFG[LOGIN_HISTORY]} == 0 || 10#${CFG[LOGIN_WINDOW_H]} == 0)); then
        die "LOGIN_HISTORY et LOGIN_WINDOW_H doivent être strictement positifs"
    fi
    validate_pair LOGIN_FAILED_WARN LOGIN_FAILED_CRIT
}

# Prépare le journal fichier (sauf en simulation).
setup_logging() {
    if ((DRY_RUN)); then
        log INFO "mode simulation : aucune écriture, aucune alerte diffusée"
        return 0
    fi
    ensure_dir "$(dirname -- "${CFG[LOG_FILE]}")"
    if ! { : >>"${CFG[LOG_FILE]}"; } 2>/dev/null; then
        die "journal non accessible en écriture : ${CFG[LOG_FILE]}"
    fi
    LOG_TO_FILE=1
}

###############################################################################
# Évaluation et enregistrement des résultats
###############################################################################

# eval_threshold VALEUR SEUIL_W SEUIL_C : affiche OK, WARNING ou CRITICAL.
eval_threshold() {
    awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN {
        if (v >= c) print "CRITICAL"; else if (v >= w) print "WARNING"; else print "OK"
    }'
}

# record_result TYPE NOM STATUT VALEUR UNITE DETAIL [SEUIL_W SEUIL_C]
# Mémorise un résultat, met à jour l'état global et l'écrit sur stdout.
record_result() {
    local type=$1 name=$2 status=$3 value=$4 unit=$5 detail=$6
    local warn=${7:-} crit=${8:-}

    R_KEY+=("$type:$name")
    R_TYPE+=("$type")
    R_NAME+=("$name")
    R_STATUS+=("$status")
    R_VALUE+=("$value")
    R_UNIT+=("$unit")
    R_DETAIL+=("$detail")

    COUNT[$status]=$((COUNT[$status] + 1))
    if ((RANK[$status] > RANK[$GLOBAL_STATUS])); then
        GLOBAL_STATUS=$status
    fi
    if [[ -n $value ]]; then
        PERFDATA+=("'${type}_${name}'=${value}${unit};${warn};${crit}")
    fi

    printf '%-8s %-7s %-16s %8s %-2s  %s\n' \
        "$status" "$type" "$name" "${value:--}" "$unit" "$detail"
    log DEBUG "$type/$name : $status - $detail"
}

###############################################################################
# Contrôles de l'hôte
###############################################################################

# Taux d'occupation de chaque système de fichiers de DISK_PATHS.
check_disks() {
    local -a paths
    local path pct status
    read -ra paths <<<"${CFG[DISK_PATHS]}"
    for path in "${paths[@]}"; do
        if pct=$(df -P -- "$path" 2>/dev/null | awk 'NR == 2 { sub(/%$/, "", $5); print $5 }') \
            && is_uint "$pct"; then
            status=$(eval_threshold "$pct" "${CFG[DISK_WARN]}" "${CFG[DISK_CRIT]}")
            record_result disk "$path" "$status" "$pct" "%" \
                "occupation du système de fichiers" "${CFG[DISK_WARN]}" "${CFG[DISK_CRIT]}"
        else
            record_result disk "$path" UNKNOWN "" "" "chemin introuvable ou df en échec"
        fi
    done
}

# Mémoire utilisée : (MemTotal - MemAvailable) / MemTotal.
check_memory() {
    local pct status
    if pct=$(awk '/^MemTotal:/ { t = $2 } /^MemAvailable:/ { a = $2 }
            END { if (t > 0) printf "%.0f", (t - a) * 100 / t; else exit 1 }' /proc/meminfo 2>/dev/null); then
        status=$(eval_threshold "$pct" "${CFG[MEM_WARN]}" "${CFG[MEM_CRIT]}")
        record_result memory ram "$status" "$pct" "%" "mémoire utilisée" \
            "${CFG[MEM_WARN]}" "${CFG[MEM_CRIT]}"
    else
        record_result memory ram UNKNOWN "" "" "lecture de /proc/meminfo impossible"
    fi
}

# Charge moyenne sur 1 minute, rapportée au nombre de cœurs.
check_load() {
    local l1 cores per_core status
    if ! read -r l1 _ </proc/loadavg 2>/dev/null || ! cores=$(nproc 2>/dev/null); then
        record_result load cpu UNKNOWN "" "" "lecture de /proc/loadavg impossible"
        return 0
    fi
    per_core=$(awk -v l="$l1" -v c="$cores" 'BEGIN { printf "%.2f", l / c }')
    status=$(eval_threshold "$per_core" "${CFG[LOAD_WARN]}" "${CFG[LOAD_CRIT]}")
    record_result load cpu "$status" "$per_core" "" \
        "charge 1 min $l1 sur $cores cœur(s)" "${CFG[LOAD_WARN]}" "${CFG[LOAD_CRIT]}"
}

# GPU NVIDIA (nvidia-smi) : mémoire vidéo utilisée et température de chaque carte.
check_gpus() {
    local out idx gname util used total temp pct status
    if ! command -v nvidia-smi >/dev/null 2>&1; then
        record_result gpu nvidia UNKNOWN "" "" "nvidia-smi indisponible"
        return 0
    fi
    if ! out=$(nvidia-smi --query-gpu=index,name,utilization.gpu,memory.used,memory.total,temperature.gpu \
        --format=csv,noheader,nounits 2>/dev/null) || [[ -z $out ]]; then
        record_result gpu nvidia UNKNOWN "" "" "nvidia-smi en échec (pilote NVIDIA chargé ?)"
        return 0
    fi
    while IFS=, read -r idx gname util used total temp; do
        idx=$(trim "$idx")
        gname=$(trim "$gname")
        util=$(trim "$util")
        used=$(trim "$used")
        total=$(trim "$total")
        temp=$(trim "$temp")
        if ! is_uint "$idx"; then
            continue
        fi
        if is_uint "$used" && is_uint "$total" && ((total > 0)); then
            pct=$(((used * 100 + total / 2) / total))
            status=$(eval_threshold "$pct" "${CFG[GPU_MEM_WARN]}" "${CFG[GPU_MEM_CRIT]}")
            record_result gpu "gpu$idx-vram" "$status" "$pct" "%" \
                "$gname : VRAM $used/$total Mio, utilisation $util %" \
                "${CFG[GPU_MEM_WARN]}" "${CFG[GPU_MEM_CRIT]}"
        else
            record_result gpu "gpu$idx-vram" UNKNOWN "" "" "$gname : mémoire illisible ($used/$total)"
        fi
        if is_uint "$temp"; then
            status=$(eval_threshold "$temp" "${CFG[GPU_TEMP_WARN]}" "${CFG[GPU_TEMP_CRIT]}")
            record_result gpu "gpu$idx-temp" "$status" "$temp" "" "$gname : température $temp °C" \
                "${CFG[GPU_TEMP_WARN]}" "${CFG[GPU_TEMP_CRIT]}"
        else
            record_result gpu "gpu$idx-temp" UNKNOWN "" "" "$gname : température illisible ($temp)"
        fi
    done <<<"$out"
}

# Sessions actuellement ouvertes (who) : relevé informatif.
check_login_sessions() {
    local out n list
    if ! out=$(who 2>/dev/null); then
        record_result login sessions UNKNOWN "" "" "commande who en échec"
        return 0
    fi
    n=$(grep -c . <<<"$out" || true)
    list=$(awk '{ h = $NF; if (h ~ /^\(/) gsub(/[()]/, "", h); else h = "local"; print $1 "@" h }' \
        <<<"$out" | sort -u | paste -sd, - | sed 's/,/, /g')
    record_result login sessions OK "$n" "" "$n session(s) ouverte(s)${list:+ : $list}"
}

# Dernières connexions (last, fichier wtmp), conservées dans LOGINS pour la page HTML.
check_login_history() {
    local out user tty from start end
    if ! command -v last >/dev/null 2>&1 || ! out=$(last -i -w --time-format iso 2>/dev/null); then
        record_result login derniere UNKNOWN "" "" "historique des connexions illisible (last)"
        return 0
    fi
    mapfile -t LOGINS < <(awk -v n="${CFG[LOGIN_HISTORY]}" '
        $1 == "" || $1 == "reboot" || $1 == "shutdown" || $1 == "wtmp" { next }
        {
            fin = "en cours"; duree = ""
            if ($5 == "-") { fin = $6; duree = $7; gsub(/[()]/, "", duree) }
            else if ($5 != "still") { fin = $5 }
            print $1 "|" $2 "|" $3 "|" $4 "|" fin "|" duree
            if (++k >= n) exit
        }' <<<"$out")
    if ((${#LOGINS[@]} == 0)); then
        record_result login derniere OK "" "" "aucune connexion enregistrée"
        return 0
    fi
    IFS='|' read -r user tty from start end _ <<<"${LOGINS[0]}"
    [[ $from == 0.0.0.0 ]] && from=local
    record_result login derniere OK "" "" "$user depuis $from ($tty) le $start, $end"
}

# Échecs d'authentification SSH sur les LOGIN_WINDOW_H dernières heures (journald).
check_login_failures() {
    local since out n top="" detail
    if ! command -v journalctl >/dev/null 2>&1; then
        record_result login echecs-ssh UNKNOWN "" "" "journalctl indisponible"
        return 0
    fi
    since=$(date -d "@$((NOW_EPOCH - 10#${CFG[LOGIN_WINDOW_H]} * 3600))" '+%Y-%m-%d %H:%M:%S')
    if ! out=$(journalctl --no-pager --output=cat --since "$since" \
        SYSLOG_IDENTIFIER=sshd SYSLOG_IDENTIFIER=sshd-session 2>&1); then
        record_result login echecs-ssh UNKNOWN "" "" "lecture du journal système impossible"
        return 0
    fi
    # Utilisateur non autorisé : journalctl ne montre que ses propres messages.
    if [[ $out == *"not seeing messages from other users"* ]]; then
        record_result login echecs-ssh UNKNOWN "" "" \
            "journal système non lisible (groupe adm ou systemd-journal requis)"
        return 0
    fi
    n=$(grep -cE '^Failed [a-z-]+ for ' <<<"$out" || true)
    if ((n > 0)); then
        top=$(grep -oE '^Failed [a-z-]+ for .* from [0-9A-Fa-f:.]+' <<<"$out" \
            | awk '{ print $NF }' | sort | uniq -c | sort -rn | awk 'NR == 1 { print $1 " depuis " $2 }' || true)
    fi
    detail="$n échec(s) d'authentification SSH sur ${CFG[LOGIN_WINDOW_H]} h${top:+, dont $top}"
    record_result login echecs-ssh \
        "$(eval_threshold "$n" "${CFG[LOGIN_FAILED_WARN]}" "${CFG[LOGIN_FAILED_CRIT]}")" \
        "$n" "" "$detail" "${CFG[LOGIN_FAILED_WARN]}" "${CFG[LOGIN_FAILED_CRIT]}"
}

###############################################################################
# Contrôles des services
###############################################################################

# Traduit un code de sortie curl en message lisible.
curl_reason() {
    case $1 in
        6) printf 'nom d'"'"'hôte non résolu' ;;
        7) printf 'connexion refusée' ;;
        28) printf 'délai dépassé (%ss)' "${CFG[HTTP_TIMEOUT]}" ;;
        35 | 60) printf 'erreur TLS' ;;
        *) printf 'erreur curl %s' "$1" ;;
    esac
}

# Service HTTP : code de réponse et temps de réponse.
check_http() {
    local name=$1 url=$2 out code time_s ms status rc=0
    out=$(curl --silent --output /dev/null --write-out '%{http_code} %{time_total}' \
        --max-time "${CFG[HTTP_TIMEOUT]}" "$url" 2>/dev/null) || rc=$?
    if ((rc != 0)); then
        record_result http "$name" CRITICAL "" "" "injoignable : $(curl_reason "$rc") ($url)"
        return 0
    fi
    read -r code time_s <<<"$out"
    ms=$(awk -v t="$time_s" 'BEGIN { printf "%d", t * 1000 + 0.5 }')
    case $code in
        2?? | 3??) status=$(eval_threshold "$ms" "${CFG[RESP_WARN_MS]}" "${CFG[RESP_CRIT_MS]}") ;;
        4??) status=WARNING ;;
        *) status=CRITICAL ;;
    esac
    record_result http "$name" "$status" "$ms" ms "HTTP $code ($url)" \
        "${CFG[RESP_WARN_MS]}" "${CFG[RESP_CRIT_MS]}"
}

# Service systemd : état de l'unité.
check_systemd() {
    local name=$1 unit=$2 state status
    if ! command -v systemctl >/dev/null 2>&1; then
        record_result systemd "$name" UNKNOWN "" "" "systemctl indisponible"
        return 0
    fi
    state=$(systemctl is-active -- "$unit" 2>/dev/null) || true
    case $state in
        active) status=OK ;;
        activating | reloading | deactivating) status=WARNING ;;
        *) status=CRITICAL ;;
    esac
    record_result systemd "$name" "$status" "" "" "unité $unit : ${state:-inconnue}"
}

# Service Docker : état du conteneur et de son healthcheck éventuel.
check_docker() {
    local name=$1 container=$2 out state health status rc=0
    if ! command -v docker >/dev/null 2>&1; then
        record_result docker "$name" UNKNOWN "" "" "commande docker indisponible"
        return 0
    fi
    out=$(docker inspect --format \
        '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' \
        -- "$container" 2>&1) || rc=$?
    if ((rc != 0)); then
        case $out in
            *"No such"*) record_result docker "$name" CRITICAL "" "" "conteneur $container introuvable" ;;
            *) record_result docker "$name" UNKNOWN "" "" "Docker inaccessible : ${out%%$'\n'*}" ;;
        esac
        return 0
    fi
    read -r state health <<<"$out"
    case "$state/$health" in
        running/healthy | running/none) status=OK ;;
        running/starting | restarting/*) status=WARNING ;;
        *) status=CRITICAL ;;
    esac
    record_result docker "$name" "$status" "" "" "conteneur $container : $state (santé : $health)"
}

# Lance le contrôle de chaque service déclaré (ou du seul service demandé).
check_services() {
    local spec name type target
    for spec in "${SERVICES[@]}"; do
        IFS='|' read -r name type target <<<"$spec"
        if [[ -n $ONLY_SERVICE && $name != "$ONLY_SERVICE" ]]; then
            continue
        fi
        case $type in
            http) check_http "$name" "$target" ;;
            systemd) check_systemd "$name" "$target" ;;
            docker) check_docker "$name" "$target" ;;
        esac
    done
}

###############################################################################
# Alertes (sur changement d'état)
###############################################################################

# Charge l'état de l'exécution précédente (lignes type:nom|STATUT).
load_previous_state() {
    local key status
    if [[ ! -f ${CFG[STATE_FILE]} ]]; then
        log DEBUG "pas d'état précédent (${CFG[STATE_FILE]})"
        return 0
    fi
    while IFS='|' read -r key status; do
        if [[ -z $key ]]; then
            continue
        fi
        case $status in
            OK | WARNING | CRITICAL | UNKNOWN) PREV_STATE[$key]=$status ;;
        esac
    done <"${CFG[STATE_FILE]}"
}

# Diffuse une alerte : journal, syslog et webhook selon la configuration.
send_alert() {
    local kind=$1 key=$2 status=$3 prev=$4 detail=$5 msg payload
    msg="$kind $key : $prev -> $status ($detail)"
    log ALERT "$msg"
    if ((DRY_RUN)); then
        log INFO "[simulation] alerte non diffusée"
        return 0
    fi
    if [[ ${CFG[ALERT_SYSLOG]} == yes ]]; then
        if ! logger -t supervision -p user.warning -- "$msg" 2>/dev/null; then
            log WARN "échec de l'envoi de l'alerte vers syslog"
        fi
    fi
    if [[ -n ${CFG[ALERT_WEBHOOK]:-} ]]; then
        printf -v payload '{"hote":"%s","controle":"%s","statut":"%s","precedent":"%s","message":"%s"}' \
            "$(json_escape "$HOST_NAME")" "$(json_escape "$key")" "$status" "$prev" "$(json_escape "$msg")"
        if ! curl --silent --fail --max-time "${CFG[HTTP_TIMEOUT]}" \
            -H 'Content-Type: application/json' --data "$payload" \
            "${CFG[ALERT_WEBHOOK]}" >/dev/null 2>&1; then
            log WARN "échec de l'envoi de l'alerte vers le webhook"
        fi
    fi
}

# Compare chaque résultat à l'état précédent et alerte en cas de changement.
process_alerts() {
    local i key status prev
    for i in "${!R_KEY[@]}"; do
        key=${R_KEY[$i]}
        status=${R_STATUS[$i]}
        prev=${PREV_STATE[$key]:-OK}
        if [[ $status == "$prev" ]]; then
            continue
        fi
        if [[ $status == OK ]]; then
            send_alert "RETABLI" "$key" "$status" "$prev" "${R_DETAIL[$i]}"
        else
            send_alert "ALERTE" "$key" "$status" "$prev" "${R_DETAIL[$i]}"
        fi
    done
}

# Enregistre l'état courant (fusionné avec l'état précédent) pour le prochain run.
write_state() {
    local file=${CFG[STATE_FILE]} i key
    if ((DRY_RUN)); then
        return 0
    fi
    for i in "${!R_KEY[@]}"; do
        PREV_STATE[${R_KEY[$i]}]=${R_STATUS[$i]}
    done
    ensure_dir "$(dirname -- "$file")"
    make_tmp "$(dirname -- "$file")"
    for key in "${!PREV_STATE[@]}"; do
        printf '%s|%s\n' "$key" "${PREV_STATE[$key]}"
    done | sort >"$TMP_PATH"
    mv -f -- "$TMP_PATH" "$file"
}

###############################################################################
# Historisation CSV
###############################################################################

# Ajoute les relevés au fichier CSV (création avec en-tête si besoin).
write_csv() {
    local file=${CFG[CSV_FILE]} i detail
    if ((DRY_RUN)); then
        log INFO "[simulation] ${#R_KEY[@]} relevé(s) non écrit(s) dans $file"
        return 0
    fi
    ensure_dir "$(dirname -- "$file")"
    if [[ ! -s $file ]]; then
        if ! printf 'epoch,horodatage,hote,type,nom,statut,valeur,unite,detail\n' >"$file"; then
            die "impossible d'écrire dans $file"
        fi
    fi
    if ! {
        for i in "${!R_KEY[@]}"; do
            detail=${R_DETAIL[$i]//'"'/'""'}
            printf '%s,%s,%s,%s,%s,%s,%s,%s,"%s"\n' "$NOW_EPOCH" "$NOW_ISO" "$HOST_NAME" \
                "${R_TYPE[$i]}" "${R_NAME[$i]}" "${R_STATUS[$i]}" "${R_VALUE[$i]}" \
                "${R_UNIT[$i]}" "$detail"
        done
    } >>"$file"; then
        die "impossible d'écrire dans $file"
    fi
    log INFO "${#R_KEY[@]} relevé(s) ajouté(s) à $file"
}

# Politique de rétention : supprime les relevés plus anciens que RETENTION_DAYS.
purge_csv() {
    local file=${CFG[CSV_FILE]} days=${CFG[RETENTION_DAYS]} limit old
    if ((10#$days == 0)) || [[ ! -f $file ]]; then
        return 0
    fi
    limit=$((NOW_EPOCH - 10#$days * 86400))
    old=$(awk -F, -v l="$limit" 'NR > 1 && $1 + 0 < l { n++ } END { print n + 0 }' "$file")
    if ((old == 0)); then
        return 0
    fi
    if ((DRY_RUN)); then
        log INFO "[simulation] rétention : $old relevé(s) de plus de $days jours seraient purgés"
        return 0
    fi
    make_tmp "$(dirname -- "$file")"
    awk -F, -v l="$limit" 'NR == 1 || $1 + 0 >= l' "$file" >"$TMP_PATH"
    chmod 644 -- "$TMP_PATH"
    mv -f -- "$TMP_PATH" "$file"
    log INFO "rétention : $old relevé(s) de plus de $days jours purgé(s)"
}

###############################################################################
# Page HTML de synthèse
###############################################################################

# Lignes <tr> des résultats de l'exécution courante.
html_current_rows() {
    local i value
    for i in "${!R_KEY[@]}"; do
        value=${R_VALUE[$i]:+${R_VALUE[$i]} ${R_UNIT[$i]}}
        printf '<tr class="%s"><td><span class="badge">%s</span></td><td>%s</td><td>%s</td><td class="num">%s</td><td>%s</td></tr>\n' \
            "${R_STATUS[$i],,}" "${R_STATUS[$i]}" "${R_TYPE[$i]}" \
            "$(html_escape "${R_NAME[$i]}")" "$(html_escape "${value:--}")" \
            "$(html_escape "${R_DETAIL[$i]}")"
    done
}

# Lignes <tr> des derniers relevés non OK de l'historique CSV.
html_history_rows() {
    local file=${CFG[CSV_FILE]} ts type name status value unit detail
    [[ -f $file ]] || return 0
    while IFS=, read -r _ ts _ type name status value unit detail; do
        detail=${detail#\"}
        detail=${detail%\"}
        detail=${detail//'""'/'"'}
        printf '<tr class="%s"><td>%s</td><td><span class="badge">%s</span></td><td>%s</td><td>%s</td><td class="num">%s</td><td>%s</td></tr>\n' \
            "${status,,}" "$(html_escape "$ts")" "$(html_escape "$status")" \
            "$(html_escape "$type")" "$(html_escape "$name")" \
            "$(html_escape "${value:+$value $unit}")" "$(html_escape "$detail")"
    done < <(awk -F, 'NR > 1 && $6 != "OK"' "$file" | tail -n "${CFG[HTML_HISTORY]}" | tac)
}

# Section « Dernières connexions » de la page (si LOGIN_CHECK=yes).
html_login_section() {
    local row user tty from start end duree
    if [[ ${CFG[LOGIN_CHECK]} != yes ]]; then
        return 0
    fi
    printf '<h2>Dernières connexions (%s au plus)</h2>\n<div class="wrap">' "${CFG[LOGIN_HISTORY]}"
    if ((${#LOGINS[@]} == 0)); then
        printf '<p class="empty">Aucune connexion enregistrée.</p></div>\n'
        return 0
    fi
    printf '<table>\n<thead><tr><th>Utilisateur</th><th>Terminal</th><th>Origine</th><th>Début</th><th>Fin</th><th class="num">Durée</th></tr></thead>\n<tbody>\n'
    for row in "${LOGINS[@]}"; do
        IFS='|' read -r user tty from start end duree <<<"$row"
        [[ $from == 0.0.0.0 ]] && from=local
        printf '<tr><td>%s</td><td>%s</td><td>%s</td><td>%s</td><td>%s</td><td class="num">%s</td></tr>\n' \
            "$(html_escape "$user")" "$(html_escape "$tty")" "$(html_escape "$from")" \
            "$(html_escape "$start")" "$(html_escape "$end")" "$(html_escape "${duree:--}")"
    done
    printf '</tbody></table></div>\n'
}

# Génère la page HTML (écriture atomique : fichier temporaire puis mv).
generate_html() {
    local file=${CFG[HTML_FILE]} dir current history logins
    if [[ -n $ONLY_SERVICE ]]; then
        log DEBUG "contrôle d'un seul service : page HTML non régénérée"
        return 0
    fi
    if ((DRY_RUN)); then
        log INFO "[simulation] page HTML non générée ($file)"
        return 0
    fi
    dir=$(dirname -- "$file")
    ensure_dir "$dir"
    current=$(html_current_rows)
    history=$(html_history_rows)
    logins=$(html_login_section)
    make_tmp "$dir"
    cat >"$TMP_PATH" <<EOF
<!doctype html>
<html lang="fr">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="refresh" content="${CFG[HTML_REFRESH]}">
<title>Supervision - $(html_escape "$HOST_NAME")</title>
<style>
:root { --bg:#f6f7f9; --card:#fff; --fg:#1d2330; --muted:#667085; --line:#e4e7ec;
  --ok:#12805c; --warning:#b54708; --critical:#c01048; --unknown:#5d6b98; }
@media (prefers-color-scheme: dark) {
  :root { --bg:#0f1218; --card:#181c25; --fg:#e6e9ef; --muted:#98a2b3; --line:#2a3040;
    --ok:#3ccb7f; --warning:#fdb022; --critical:#f97066; --unknown:#9aa4c7; } }
* { box-sizing:border-box; }
body { margin:0; background:var(--bg); color:var(--fg);
  font:15px/1.5 system-ui, -apple-system, "Segoe UI", Roboto, sans-serif; }
main { max-width:1100px; margin:0 auto; padding:24px 16px 48px; }
header { display:flex; flex-wrap:wrap; gap:12px; align-items:center; justify-content:space-between; }
h1 { font-size:22px; margin:0; }
h2 { font-size:16px; margin:32px 0 10px; }
.meta { color:var(--muted); font-size:13px; }
.global { padding:6px 14px; border-radius:999px; font-weight:700; color:#fff; }
.cards { display:grid; grid-template-columns:repeat(auto-fit, minmax(140px, 1fr)); gap:12px; margin-top:20px; }
.card { background:var(--card); border:1px solid var(--line); border-radius:10px; padding:12px 16px; }
.card b { display:block; font-size:26px; }
.wrap { overflow-x:auto; background:var(--card); border:1px solid var(--line); border-radius:10px; }
table { width:100%; border-collapse:collapse; font-size:14px; }
th, td { text-align:left; padding:8px 12px; border-bottom:1px solid var(--line); white-space:nowrap; }
td:last-child { white-space:normal; }
th { color:var(--muted); font-weight:600; }
tr:last-child td { border-bottom:0; }
.num { text-align:right; font-variant-numeric:tabular-nums; }
.badge { font-weight:700; font-size:12px; }
.ok .badge, .ok b { color:var(--ok); }   .bg-ok { background:var(--ok); }
.warning .badge, .warning b { color:var(--warning); } .bg-warning { background:var(--warning); }
.critical .badge, .critical b { color:var(--critical); } .bg-critical { background:var(--critical); }
.unknown .badge, .unknown b { color:var(--unknown); } .bg-unknown { background:var(--unknown); }
.empty { padding:16px; color:var(--muted); }
footer { margin-top:32px; color:var(--muted); font-size:12px; }
</style>
</head>
<body>
<main>
<header>
  <div>
    <h1>Supervision - $(html_escape "$HOST_NAME")</h1>
    <div class="meta">Dernier relevé : $NOW_ISO · actualisation toutes les ${CFG[HTML_REFRESH]} s</div>
  </div>
  <span class="global bg-${GLOBAL_STATUS,,}">$GLOBAL_STATUS</span>
</header>
<section class="cards">
  <div class="card ok">OK<b>${COUNT[OK]}</b></div>
  <div class="card warning">WARNING<b>${COUNT[WARNING]}</b></div>
  <div class="card critical">CRITICAL<b>${COUNT[CRITICAL]}</b></div>
  <div class="card unknown">UNKNOWN<b>${COUNT[UNKNOWN]}</b></div>
</section>
<h2>État courant</h2>
<div class="wrap"><table>
<thead><tr><th>Statut</th><th>Type</th><th>Contrôle</th><th class="num">Valeur</th><th>Détail</th></tr></thead>
<tbody>
$current
</tbody></table></div>
$logins
<h2>Derniers incidents (${CFG[HTML_HISTORY]} au plus)</h2>
<div class="wrap">$(if [[ -n $history ]]; then
        printf '<table>\n<thead><tr><th>Horodatage</th><th>Statut</th><th>Type</th><th>Contrôle</th><th class="num">Valeur</th><th>Détail</th></tr></thead>\n<tbody>\n%s\n</tbody></table>' "$history"
    else
        printf '<p class="empty">Aucun incident dans l'"'"'historique conservé.</p>'
    fi)</div>
<footer>Généré par $PROG $VERSION · historique : $(html_escape "${CFG[CSV_FILE]}") (rétention ${CFG[RETENTION_DAYS]} jours)</footer>
</main>
</body>
</html>
EOF
    chmod 644 -- "$TMP_PATH"
    mv -f -- "$TMP_PATH" "$file"
    log INFO "page HTML générée : $file"
}

###############################################################################
# Synthèse et programme principal
###############################################################################

# Ligne de synthèse au format Nagios (statut, compteurs, données de performance).
print_summary() {
    printf 'SUPERVISION %s - %d OK, %d WARNING, %d CRITICAL, %d UNKNOWN | %s\n' \
        "$GLOBAL_STATUS" "${COUNT[OK]}" "${COUNT[WARNING]}" "${COUNT[CRITICAL]}" \
        "${COUNT[UNKNOWN]}" "${PERFDATA[*]}"
}

main() {
    trap cleanup EXIT
    trap 'on_signal INT' INT
    trap 'on_signal TERM' TERM

    parse_args "$@"
    load_config "$CONFIG_FILE"
    validate_config
    setup_logging
    acquire_lock

    printf -v NOW_EPOCH '%(%s)T' -1
    printf -v NOW_ISO '%(%Y-%m-%dT%H:%M:%S%z)T' "$NOW_EPOCH"
    HOST_NAME=$(uname -n)
    log INFO "début de la supervision ($PROG $VERSION, configuration $CONFIG_FILE)"

    if [[ -z $ONLY_SERVICE ]]; then
        check_disks
        check_memory
        check_load
        if [[ ${CFG[GPU_CHECK]} == yes ]]; then
            check_gpus
        fi
        if [[ ${CFG[LOGIN_CHECK]} == yes ]]; then
            check_login_sessions
            check_login_history
            check_login_failures
        fi
    fi
    check_services

    load_previous_state
    process_alerts
    write_csv
    purge_csv
    write_state
    generate_html

    print_summary
    log INFO "fin de la supervision : état global $GLOBAL_STATUS"
    exit "${EXITCODE[$GLOBAL_STATUS]}"
}

main "$@"

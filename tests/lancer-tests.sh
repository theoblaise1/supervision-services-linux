#!/usr/bin/env bash
#
# lancer-tests.sh - Jeu de tests automatisés de supervision.sh
#
# Usage : tests/lancer-tests.sh
# Prérequis : bash, curl, python3 (petit serveur HTTP de test), flock.
# systemctl, docker, nvidia-smi, who, last, journalctl et logger sont remplacés par des simulacres (mocks)
# placés en tête du PATH : les tests ne touchent pas au système.
# Code de retour : 0 si tous les tests passent, 1 sinon.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "$0")/.." && pwd)
SCRIPT=$ROOT/supervision.sh
WORK=$(mktemp -d)
HTTP_PID=""

PASS=0
FAIL=0
SKIP=0
RC=0

cleanup() {
    if [[ -n $HTTP_PID ]]; then kill "$HTTP_PID" 2>/dev/null || true; fi
    rm -rf -- "$WORK"
}
trap cleanup EXIT

###############################################################################
# Outils de test
###############################################################################

ok() { PASS=$((PASS + 1)); printf '  \e[32mOK\e[0m    %s\n' "$1"; }
ko() { FAIL=$((FAIL + 1)); printf '  \e[31mECHEC\e[0m %s\n' "$1"; }
skip() { SKIP=$((SKIP + 1)); printf '  \e[33mSAUTE\e[0m %s\n' "$1"; }
section() { printf '\n\e[1m%s\e[0m\n' "$1"; }

# run ARGS... : exécute le script, stdout -> $WORK/out, stderr -> $WORK/err, code -> RC
run() {
    set +e
    "$SCRIPT" "$@" >"$WORK/out" 2>"$WORK/err"
    RC=$?
    set -e
}

assert_rc() {
    if ((RC == $1)); then ok "$2 (code $RC)"; else ko "$2 (attendu $1, obtenu $RC)"; fi
}
assert_grep() { # fichier motif libellé
    if grep -qE -- "$2" "$1" 2>/dev/null; then ok "$3"; else ko "$3 (motif « $2 » absent de ${1##*/})"; fi
}
assert_no_grep() {
    if grep -qE -- "$2" "$1" 2>/dev/null; then ko "$3 (motif « $2 » présent dans ${1##*/})"; else ok "$3"; fi
}
assert_file() { if [[ -s $1 ]]; then ok "$2"; else ko "$2 ($1 absent)"; fi; }
assert_no_file() { if [[ -e $1 ]]; then ko "$2 ($1 présent)"; else ok "$2"; fi; }
assert_empty() { if [[ ! -s $1 ]]; then ok "$2"; else ko "$2 (${1##*/} non vide)"; fi; }

# Réinitialise le répertoire de données entre deux scénarios.
reset_data() {
    rm -rf -- "$WORK/data"
    mkdir -p "$WORK/data"
    : >"$WORK/syslog"
}

# make_conf FICHIER [CLE=valeur...] : configuration de test, surchargeable.
# Les SERVICE passés en argument remplacent les services par défaut.
make_conf() {
    local file=$1 arg has_service=0
    shift
    for arg in "$@"; do [[ $arg == SERVICE=* ]] && has_service=1; done
    {
        cat <<EOF
DISK_PATHS=/
DISK_WARN=100
DISK_CRIT=100
MEM_WARN=100
MEM_CRIT=100
LOAD_WARN=1000
LOAD_CRIT=1000
RESP_WARN_MS=5000
RESP_CRIT_MS=10000
HTTP_TIMEOUT=3
CSV_FILE=$WORK/data/releves.csv
STATE_FILE=$WORK/data/etat
LOG_FILE=$WORK/data/log/supervision.log
LOCK_FILE=$WORK/data/supervision.lock
HTML_FILE=$WORK/data/www/index.html
RETENTION_DAYS=30
HTML_HISTORY=20
HTML_REFRESH=60
ALERT_SYSLOG=yes
ALERT_WEBHOOK=
EOF
        if ((!has_service)); then
            printf '%s\n' "SERVICE=web|http|$URL_OK" \
                "SERVICE=apache|systemd|apache2" \
                "SERVICE=agent|docker|agent-ia"
        fi
        printf '%s\n' "$@"
    } >"$file"
}

###############################################################################
# Environnement de test : mocks et serveur HTTP local
###############################################################################

mkdir -p "$WORK/bin" "$WORK/www"
echo "ok" >"$WORK/www/index.html"

# Faux systemctl : les unités listées dans MOCK_ACTIVE_UNITS sont « active ».
cat >"$WORK/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
[[ $1 == is-active ]] || exit 1
unit=${!#}
for u in ${MOCK_ACTIVE_UNITS-apache2}; do
    if [[ $u == "$unit" ]]; then echo active; exit 0; fi
done
echo inactive
exit 3
EOF

# Faux docker : MOCK_DOCKER="conteneur:état:santé ..." ; MOCK_DOCKER_DOWN=1 = démon arrêté.
cat >"$WORK/bin/docker" <<'EOF'
#!/usr/bin/env bash
if [[ ${MOCK_DOCKER_DOWN:-0} == 1 ]]; then
    echo "Cannot connect to the Docker daemon at unix:///var/run/docker.sock." >&2
    exit 1
fi
name=${!#}
for entry in ${MOCK_DOCKER-agent-ia:running:healthy}; do
    IFS=: read -r c state health <<<"$entry"
    if [[ $c == "$name" ]]; then echo "$state $health"; exit 0; fi
done
echo "Error: No such object: $name" >&2
exit 1
EOF

# Faux nvidia-smi : MOCK_GPU="idx;nom;util;mem_utilisée;mem_totale;temp ..." ;
# MOCK_GPU_DOWN=1 = pilote absent.
cat >"$WORK/bin/nvidia-smi" <<'EOF'
#!/usr/bin/env bash
if [[ ${MOCK_GPU_DOWN:-0} == 1 ]]; then
    echo "NVIDIA-SMI has failed because it couldn't communicate with the NVIDIA driver." >&2
    exit 9
fi
for entry in ${MOCK_GPU-0;RTX;10;4000;12000;45 1;RTX;5;3000;12000;50}; do
    IFS=';' read -r i n u m t c <<<"$entry"
    echo "$i, $n, $u, $m, $t, $c"
done
EOF

# Faux who / last / journalctl (dernières connexions et échecs SSH).
# MOCK_SSH_FAILS=N : N échecs dans le journal ; MOCK_JOURNAL_RESTRICTED=1 : journal non lisible.
cat >"$WORK/bin/who" <<'EOF'
#!/usr/bin/env bash
echo "theo     pts/0        Nov 17 19:10 (192.168.1.178)"
EOF
cat >"$WORK/bin/last" <<'EOF'
#!/usr/bin/env bash
cat <<'L'
theo     pts/1        192.168.1.25     2026-11-17T20:16:40+00:00   still logged in
reboot   system boot  0.0.0.0          2026-11-17T19:09:22+00:00   still running
theo     pts/0        192.168.1.178    2026-11-17T19:21:24+00:00 - 2026-11-17T19:24:27+00:00  (00:03)
theo     tty2         0.0.0.0          2026-11-16T08:00:00+00:00 - crash                      (01:02)

wtmp begins Wed Oct 28 20:41:25 2026
L
EOF
cat >"$WORK/bin/journalctl" <<'EOF'
#!/usr/bin/env bash
if [[ ${MOCK_JOURNAL_RESTRICTED:-0} == 1 ]]; then
    echo "Hint: You are currently not seeing messages from other users and the system." >&2
    exit 0
fi
echo "Accepted password for theo from 192.168.1.25 port 42344 ssh2"
for ((i = 0; i < ${MOCK_SSH_FAILS:-0}; i++)); do
    echo "Failed password for root from 203.0.113.9 port $((40000 + i)) ssh2"
done
EOF

# Faux logger : écrit dans un fichier au lieu de syslog.
cat >"$WORK/bin/logger" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\${!#}" >>"$WORK/syslog"
EOF

chmod +x "$WORK/bin/"*
export PATH="$WORK/bin:$PATH"

PORT=$((20000 + RANDOM % 20000))
python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$WORK/www" >/dev/null 2>&1 &
HTTP_PID=$!
for _ in $(seq 50); do
    if curl -s -o /dev/null "http://127.0.0.1:$PORT/"; then break; fi
    sleep 0.1
done
URL_OK="http://127.0.0.1:$PORT/"
URL_404="http://127.0.0.1:$PORT/absent"
URL_DOWN="http://127.0.0.1:$((PORT + 1))/"
CONF=$WORK/test.conf
DATA=$WORK/data

printf 'Tests de %s (serveur HTTP de test sur le port %s)\n' "${SCRIPT##*/}" "$PORT"

###############################################################################
section "1. Interface et options"
###############################################################################
reset_data
run -h
assert_rc 0 "-h affiche l'aide"
assert_grep "$WORK/err" "^Usage" "l'aide est écrite sur stderr"
assert_empty "$WORK/out" "rien sur stdout avec -h"

run -V
assert_rc 0 "-V affiche la version"
assert_grep "$WORK/out" "supervision.sh [0-9]+\.[0-9]+" "la version est sur stdout"

run -z
assert_rc 3 "option inconnue refusée"
assert_grep "$WORK/err" "option inconnue" "message d'erreur explicite"

run -c
assert_rc 3 "-c sans argument refusé"

make_conf "$CONF"
run -c "$CONF" argument-en-trop
assert_rc 3 "argument positionnel inattendu refusé"

###############################################################################
section "2. Validation de la configuration"
###############################################################################
run -c "$WORK/inexistant.conf"
assert_rc 3 "fichier de configuration absent"
assert_grep "$WORK/err" "introuvable" "message : configuration introuvable"

make_conf "$CONF" "FOO=bar"
run -c "$CONF"
assert_rc 3 "clé inconnue refusée"

make_conf "$CONF" "DISK_WARN=abc"
run -c "$CONF"
assert_rc 3 "seuil non numérique refusé"

make_conf "$CONF" "MEM_WARN=150"
run -c "$CONF"
assert_rc 3 "pourcentage > 100 refusé"

make_conf "$CONF" "DISK_WARN=95" "DISK_CRIT=90"
run -c "$CONF"
assert_rc 3 "seuil d'avertissement > seuil critique refusé"
assert_grep "$WORK/err" "inférieur ou égal" "message : ordre des seuils"

make_conf "$CONF" "SERVICE=x|ftp|truc"
run -c "$CONF"
assert_rc 3 "type de service inconnu refusé"

make_conf "$CONF" "SERVICE=x|http|$URL_OK" "SERVICE=x|http|$URL_OK"
run -c "$CONF"
assert_rc 3 "service en double refusé"

make_conf "$CONF" "SERVICE=x|http|ftp://hote"
run -c "$CONF"
assert_rc 3 "URL non http(s) refusée"

make_conf "$CONF"
sed -i '/^CSV_FILE=/d' "$CONF"
run -c "$CONF"
assert_rc 3 "paramètre obligatoire manquant"

make_conf "$CONF" "HTML_REFRESH=\$(touch $WORK/injection)"
run -c "$CONF"
assert_no_file "$WORK/injection" "la configuration n'est jamais exécutée"

###############################################################################
section "3. Exécution nominale"
###############################################################################
reset_data
make_conf "$CONF"
run -c "$CONF"
assert_rc 0 "tous les contrôles OK -> code 0"
assert_grep "$WORK/out" "^SUPERVISION OK - " "synthèse Nagios sur stdout"
assert_grep "$WORK/out" "^OK +http +web +[0-9]+ ms" "temps de réponse HTTP mesuré"
assert_grep "$WORK/out" "^OK +systemd +apache" "unité systemd active"
assert_grep "$WORK/out" "^OK +docker +agent .*healthy" "conteneur Docker sain"
assert_grep "$WORK/out" "^OK +disk +/ " "occupation disque relevée"
assert_grep "$WORK/out" "^OK +memory +ram" "mémoire relevée"
assert_grep "$WORK/out" "^OK +load +cpu" "charge relevée"
assert_grep "$WORK/out" "\| .*'http_web'=[0-9]+ms;5000;10000" "données de performance"
assert_no_grep "$WORK/out" "\[(INFO|DEBUG|WARN|ERROR)\]" "aucun message de journal sur stdout"
assert_no_grep "$WORK/err" "^SUPERVISION" "aucune donnée sur stderr"
assert_grep "$WORK/err" "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}[+-][0-9]{4} \[INFO\]" "journal horodaté avec niveau"
assert_file "$DATA/releves.csv" "fichier CSV créé"
assert_grep "$DATA/releves.csv" "^epoch,horodatage,hote,type,nom,statut,valeur,unite,detail$" "en-tête CSV"
if (($(wc -l <"$DATA/releves.csv") == 7)); then ok "6 relevés + en-tête dans le CSV"; else ko "nombre de lignes CSV incorrect"; fi
assert_file "$DATA/www/index.html" "page HTML générée"
assert_grep "$DATA/www/index.html" "bg-ok\">OK<" "statut global OK dans la page"
assert_file "$DATA/log/supervision.log" "journal fichier écrit"
assert_file "$DATA/etat" "état mémorisé pour le prochain passage"
if compgen -G "$DATA/.supervision.*" >/dev/null || compgen -G "$DATA/www/.supervision.*" >/dev/null; then
    ko "fichiers temporaires supprimés"
else
    ok "fichiers temporaires supprimés"
fi
run -c "$CONF"
if (($(wc -l <"$DATA/releves.csv") == 13)); then ok "2e passage : relevés ajoutés à la suite"; else ko "historisation cumulative"; fi

run -c "$CONF" -v
assert_grep "$WORK/err" "\[DEBUG\]" "-v active les messages DEBUG"

###############################################################################
section "4. Détection des anomalies et codes de retour"
###############################################################################
reset_data
make_conf "$CONF" "SERVICE=web|http|$URL_DOWN"
run -c "$CONF"
assert_rc 2 "service HTTP injoignable -> CRITICAL (2)"
assert_grep "$WORK/out" "^CRITICAL +http +web .*connexion refusée" "cause affichée"

reset_data
make_conf "$CONF" "SERVICE=web|http|$URL_404"
run -c "$CONF"
assert_rc 1 "réponse HTTP 404 -> WARNING (1)"

reset_data
make_conf "$CONF" "SERVICE=web|http|$URL_OK" "RESP_WARN_MS=0"
run -c "$CONF"
assert_rc 1 "temps de réponse au-dessus du seuil -> WARNING"

reset_data
make_conf "$CONF" "DISK_WARN=0"
run -c "$CONF"
assert_rc 1 "seuil disque d'avertissement franchi -> WARNING"

reset_data
make_conf "$CONF" "MEM_WARN=0" "MEM_CRIT=0"
run -c "$CONF"
assert_rc 2 "seuil mémoire critique franchi -> CRITICAL"

reset_data
make_conf "$CONF" "LOAD_WARN=0" "LOAD_CRIT=0"
run -c "$CONF"
assert_rc 2 "seuil de charge critique franchi -> CRITICAL"

reset_data
make_conf "$CONF" "DISK_PATHS=/chemin/inexistant"
run -c "$CONF"
assert_rc 3 "chemin disque inexistant -> UNKNOWN"

reset_data
make_conf "$CONF"
MOCK_ACTIVE_UNITS="" run -c "$CONF"
assert_rc 2 "unité systemd inactive -> CRITICAL"

reset_data
MOCK_DOCKER="agent-ia:running:unhealthy" run -c "$CONF"
assert_rc 2 "conteneur unhealthy -> CRITICAL"

reset_data
MOCK_DOCKER="agent-ia:running:starting" run -c "$CONF"
assert_rc 1 "conteneur en démarrage -> WARNING"

reset_data
MOCK_DOCKER="agent-ia:exited:none" run -c "$CONF"
assert_rc 2 "conteneur arrêté -> CRITICAL"

reset_data
MOCK_DOCKER="" run -c "$CONF"
assert_rc 2 "conteneur inexistant -> CRITICAL"

reset_data
MOCK_DOCKER_DOWN=1 run -c "$CONF"
assert_rc 3 "démon Docker inaccessible -> UNKNOWN"

reset_data
make_conf "$CONF" "SERVICE=web|http|$URL_DOWN" "SERVICE=agent|docker|agent-ia" "DISK_WARN=0"
MOCK_DOCKER_DOWN=1 run -c "$CONF"
assert_rc 2 "agrégation : CRITICAL l'emporte sur WARNING et UNKNOWN"

###############################################################################
section "4 bis. GPU NVIDIA (nvidia-smi)"
###############################################################################
GPU_CONF=("GPU_CHECK=yes" "GPU_MEM_WARN=90" "GPU_MEM_CRIT=98" "GPU_TEMP_WARN=80" "GPU_TEMP_CRIT=90")
reset_data
make_conf "$CONF"
run -c "$CONF"
assert_no_grep "$WORK/out" "^[A-Z]+ +gpu " "GPU_CHECK absent : aucun contrôle GPU"

reset_data
make_conf "$CONF" "${GPU_CONF[@]}"
run -c "$CONF"
assert_rc 0 "GPU nominaux -> code 0"
assert_grep "$WORK/out" "^OK +gpu +gpu0-vram +33 %" "VRAM du GPU 0 relevée (4000/12000 Mio = 33 %)"
assert_grep "$WORK/out" "^OK +gpu +gpu1-temp +50 " "température du GPU 1 relevée"
assert_grep "$WORK/out" "'gpu_gpu0-vram'=33%;90;98" "données de performance GPU"

reset_data
make_conf "$CONF" "${GPU_CONF[@]}"
MOCK_GPU="0;RTX;99;11000;12000;45" run -c "$CONF"
assert_rc 1 "VRAM au-dessus du seuil d'avertissement -> WARNING"

reset_data
make_conf "$CONF" "${GPU_CONF[@]}"
MOCK_GPU="0;RTX;99;4000;12000;93" run -c "$CONF"
assert_rc 2 "température critique -> CRITICAL"
assert_grep "$WORK/out" "^CRITICAL +gpu +gpu0-temp" "le GPU en surchauffe est identifié"

reset_data
make_conf "$CONF" "${GPU_CONF[@]}"
MOCK_GPU_DOWN=1 run -c "$CONF"
assert_rc 3 "pilote NVIDIA inaccessible -> UNKNOWN"

make_conf "$CONF" "GPU_CHECK=yes"
run -c "$CONF"
assert_rc 3 "GPU_CHECK=yes sans seuils refusé"

make_conf "$CONF" "GPU_CHECK=yes" "GPU_MEM_WARN=90" "GPU_MEM_CRIT=98" "GPU_TEMP_WARN=95" "GPU_TEMP_CRIT=90"
run -c "$CONF"
assert_rc 3 "seuils de température GPU inversés refusés"

make_conf "$CONF" "GPU_CHECK=peut-etre"
run -c "$CONF"
assert_rc 3 "GPU_CHECK invalide refusé"

###############################################################################
section "4 ter. Dernières connexions et échecs SSH"
###############################################################################
LOGIN_CONF=("LOGIN_CHECK=yes" "LOGIN_HISTORY=10" "LOGIN_WINDOW_H=24" "LOGIN_FAILED_WARN=5" "LOGIN_FAILED_CRIT=20")
reset_data
make_conf "$CONF"
run -c "$CONF"
assert_no_grep "$WORK/out" "^[A-Z]+ +login " "LOGIN_CHECK absent : aucun contrôle des connexions"

reset_data
make_conf "$CONF" "${LOGIN_CONF[@]}"
run -c "$CONF"
assert_rc 0 "connexions nominales -> code 0"
assert_grep "$WORK/out" "^OK +login +sessions +1 .*theo@192\.168\.1\.178" "sessions ouvertes relevées (who)"
assert_grep "$WORK/out" "^OK +login +derniere .*theo depuis 192\.168\.1\.25 \(pts/1\)" "dernière connexion relevée (last)"
assert_grep "$WORK/out" "^OK +login +echecs-ssh +0 " "aucun échec SSH"
assert_grep "$DATA/www/index.html" "Dernières connexions" "section « Dernières connexions » dans la page"
assert_grep "$DATA/www/index.html" "<td>tty2</td><td>local</td>" "connexion locale affichée comme « local »"
assert_no_grep "$DATA/www/index.html" "system boot|<td>reboot</td>" "les redémarrages sont exclus de la liste"

reset_data
make_conf "$CONF" "LOGIN_CHECK=yes" "LOGIN_HISTORY=1" "LOGIN_WINDOW_H=24" "LOGIN_FAILED_WARN=5" "LOGIN_FAILED_CRIT=20"
run -c "$CONF"
if (($(grep -c '<td>pts/\|<td>tty' "$DATA/www/index.html") == 1)); then ok "LOGIN_HISTORY limite le nombre de connexions affichées"; else ko "LOGIN_HISTORY non respecté"; fi

reset_data
make_conf "$CONF" "${LOGIN_CONF[@]}"
MOCK_SSH_FAILS=6 run -c "$CONF"
assert_rc 1 "6 échecs SSH (seuil 5) -> WARNING"
assert_grep "$WORK/out" "^WARNING +login +echecs-ssh +6 .*dont 6 depuis 203\.0\.113\.9" "adresse la plus active identifiée"

reset_data
make_conf "$CONF" "${LOGIN_CONF[@]}"
MOCK_SSH_FAILS=25 run -c "$CONF"
assert_rc 2 "25 échecs SSH (seuil 20) -> CRITICAL"

reset_data
make_conf "$CONF" "${LOGIN_CONF[@]}"
MOCK_JOURNAL_RESTRICTED=1 run -c "$CONF"
assert_rc 3 "journal système non lisible -> UNKNOWN (pas de faux 0)"

make_conf "$CONF" "LOGIN_CHECK=yes"
run -c "$CONF"
assert_rc 3 "LOGIN_CHECK=yes sans paramètres refusé"

make_conf "$CONF" "LOGIN_CHECK=yes" "LOGIN_HISTORY=10" "LOGIN_WINDOW_H=24" "LOGIN_FAILED_WARN=30" "LOGIN_FAILED_CRIT=20"
run -c "$CONF"
assert_rc 3 "seuils d'échecs SSH inversés refusés"

###############################################################################
section "5. Mode simulation (-n)"
###############################################################################
reset_data
make_conf "$CONF" "SERVICE=web|http|$URL_DOWN"
run -n -c "$CONF"
assert_rc 2 "les contrôles sont effectués en simulation"
assert_grep "$WORK/err" "mode simulation" "le mode simulation est annoncé"
assert_no_file "$DATA/releves.csv" "aucun CSV écrit"
assert_no_file "$DATA/www/index.html" "aucune page HTML écrite"
assert_no_file "$DATA/etat" "aucun état écrit"
assert_no_file "$DATA/log/supervision.log" "aucun journal fichier écrit"
assert_empty "$WORK/syslog" "aucune alerte diffusée vers syslog"

###############################################################################
section "6. Verrou d'instance unique"
###############################################################################
reset_data
make_conf "$CONF"
# Le shell de test tient le verrou, comme le ferait une instance en cours.
exec {TEST_FD}>>"$DATA/supervision.lock"
flock -n "$TEST_FD"
run -c "$CONF"
assert_rc 3 "deuxième instance refusée -> UNKNOWN"
assert_grep "$WORK/err" "autre instance" "message : instance déjà en cours"
exec {TEST_FD}>&-
run -c "$CONF"
assert_rc 0 "le verrou est libéré après la fin de l'autre instance"

###############################################################################
section "7. Alertes sur changement d'état"
###############################################################################
reset_data
make_conf "$CONF" "SERVICE=web|http|$URL_OK"
run -c "$CONF"
assert_no_grep "$WORK/err" "\[ALERT\]" "état initial OK : pas d'alerte"

make_conf "$CONF" "SERVICE=web|http|$URL_DOWN"
run -c "$CONF"
assert_grep "$WORK/err" "\[ALERT\] ALERTE http:web : OK -> CRITICAL" "passage OK -> CRITICAL alerté"
assert_grep "$WORK/syslog" "ALERTE http:web" "alerte copiée dans syslog"

run -c "$CONF"
assert_no_grep "$WORK/err" "\[ALERT\]" "état inchangé : pas de nouvelle alerte (anti-spam)"

make_conf "$CONF" "SERVICE=web|http|$URL_OK"
run -c "$CONF"
assert_grep "$WORK/err" "\[ALERT\] RETABLI http:web : CRITICAL -> OK" "retour à la normale alerté"

reset_data
make_conf "$CONF" "SERVICE=web|http|$URL_DOWN" "ALERT_WEBHOOK=$URL_OK"
run -c "$CONF"
assert_rc 2 "un webhook en échec n'interrompt pas la supervision"
assert_grep "$WORK/err" "\[WARN\] échec de l'envoi de l'alerte vers le webhook" "échec du webhook journalisé"

###############################################################################
section "8. Rétention de l'historique"
###############################################################################
reset_data
make_conf "$CONF" "RETENTION_DAYS=7"
{
    echo "epoch,horodatage,hote,type,nom,statut,valeur,unite,detail"
    echo '1000000000,2001-09-09T01:46:40+0000,test,http,web,OK,5,ms,"ancien"'
    echo "$(($(date +%s) - 86400)),hier,test,http,web,OK,5,ms,\"recent\""
} >"$DATA/releves.csv"
run -n -c "$CONF"
assert_grep "$WORK/err" "1 relevé\(s\) de plus de 7 jours seraient purgés" "simulation : purge annoncée"
assert_grep "$DATA/releves.csv" "ancien" "simulation : rien n'est supprimé"
run -c "$CONF"
assert_no_grep "$DATA/releves.csv" "ancien" "relevé de plus de 7 jours purgé"
assert_grep "$DATA/releves.csv" "recent" "relevé récent conservé"
assert_grep "$DATA/releves.csv" "^epoch," "en-tête conservé"

###############################################################################
section "9. Option -s (un seul service)"
###############################################################################
reset_data
make_conf "$CONF"
run -s apache -c "$CONF"
assert_rc 0 "-s apache"
assert_grep "$WORK/out" "systemd +apache" "le service demandé est contrôlé"
assert_no_grep "$WORK/out" "^OK +(http|docker|disk|memory|load) " "les autres contrôles sont ignorés"
run -s inconnu -c "$CONF"
assert_rc 3 "-s avec un service absent de la configuration"

###############################################################################
section "10. Page HTML"
###############################################################################
reset_data
make_conf "$CONF" "SERVICE=web|http|$URL_DOWN"
run -c "$CONF"
assert_grep "$DATA/www/index.html" "bg-critical\">CRITICAL<" "statut global CRITICAL dans la page"
assert_grep "$DATA/www/index.html" "Derniers incidents" "section historique des incidents"
assert_grep "$DATA/www/index.html" "connexion refus" "l'incident apparaît dans l'historique"
assert_grep "$DATA/www/index.html" "http-equiv=\"refresh\" content=\"60\"" "rafraîchissement configurable"

###############################################################################
section "11. Qualité"
###############################################################################
if command -v shellcheck >/dev/null 2>&1; then
    if shellcheck "$SCRIPT" >"$WORK/sc" 2>&1; then
        ok "ShellCheck : aucune remarque sur supervision.sh"
    else
        ko "ShellCheck : remarques sur supervision.sh"
        cat "$WORK/sc"
    fi
else
    skip "ShellCheck non installé"
fi
if bash -n "$SCRIPT"; then ok "syntaxe bash valide (bash -n)"; else ko "syntaxe bash"; fi
if [[ $(tail -n 1 "$SCRIPT") == 'main "$@"' ]]; then
    ok 'main "$@" en dernière ligne'
else
    ko 'main "$@" en dernière ligne'
fi

###############################################################################
printf '\n\e[1mBilan : %d réussi(s), %d échec(s), %d sauté(s)\e[0m\n' "$PASS" "$FAIL" "$SKIP"
((FAIL == 0))

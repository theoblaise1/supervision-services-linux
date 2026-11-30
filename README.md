# supervision.sh : supervision de services auto-hébergés

**Auteur :** Théo BLAISE, BTS SIO, EPSI
**Module :** SYSE336 Administration Linux Shell (projet fil rouge, TP3)
**Sujet :** variante validée du sujet « Collecte de métriques »

## Ce que fait le script

`supervision.sh` surveille un serveur domestique qui héberge Home Assistant,
AdGuard Home, un serveur llama.cpp et un agent IA sous Docker. À chaque passage, il :

1. **vérifie la disponibilité de chaque service** selon son type :
   - `http` : code de réponse et **temps de réponse** (en ms), via `curl` ;
   - `systemd` : état de l'unité (`systemctl is-active`) ;
   - `docker` : état du conteneur et de son *healthcheck* (`docker inspect`) ;
2. **relève l'état de l'hôte** : occupation des disques, mémoire utilisée, charge
   moyenne par cœur et, en option, **mémoire vidéo et température de chaque GPU
   NVIDIA** (`GPU_CHECK=yes`, via `nvidia-smi`) et **dernières connexions** :
   sessions ouvertes, historique des connexions, échecs d'authentification SSH
   (`LOGIN_CHECK=yes`, via `who`, `last` et `journalctl`) ;
3. **compare chaque mesure aux seuils** d'avertissement et critiques du fichier de
   configuration ;
4. **historise** les relevés dans un fichier CSV, avec une **politique de rétention**
   (purge des relevés anciens) ;
5. **alerte** lors d'un **changement d'état** (franchissement d'un seuil, retour à la
   normale) : journal, syslog/journald et, en option, un webhook (ntfy, Home
   Assistant…). Une alerte n'est émise qu'une fois par changement, ce qui évite d'en
   recevoir une toutes les 5 minutes ;
6. **génère une page HTML de synthèse** servie par Apache (état courant et derniers
   incidents, rafraîchissement automatique) ;
7. **renvoie un code de retour Nagios/Centreon** (OK / WARNING / CRITICAL / UNKNOWN)
   et une ligne de synthèse avec données de performance, exploitables par un outil de
   supervision.

## Arborescence du rendu

```
projet-blaise/
├── supervision.sh                    # le script
├── supervision.conf                  # configuration de référence, commentée
├── README.md                         # ce document
├── journal-tests.md                  # ce qui a été testé et les résultats
├── exemples/                         # exécutions réelles (voir « Exemple de sortie »)
│   ├── configurations/
│   │   ├── poste.conf                # services du poste (sorties 01 à 06)
│   │   └── poste-complet.conf        # + GPU, connexions, page Apache (sortie 07)
│   ├── sorties/                      # sorties complètes, commande et code de retour
│   │   ├── 01-simulation.txt
│   │   ├── 02-premier-passage.txt
│   │   ├── 03-second-passage.txt
│   │   ├── 04-un-seul-service.txt
│   │   ├── 05-donnees-seules.txt
│   │   ├── 06-retablissement-apache.txt
│   │   └── 07-passage-complet.txt
│   ├── captures/
│   │   ├── page-apache-version1.png  # page générée pendant l'incident Apache
│   │   └── page-apache-version2.png  # page servie par Apache (version 1.2.0)
│   └── donnees/                      # CSV, état, journal et page HTML produits
├── systemd/
│   ├── supervision.service           # unité oneshot
│   └── supervision.timer             # déclenchement toutes les 5 minutes
└── tests/
    ├── lancer-tests.sh               # jeu de tests automatisés
    └── resultats.txt                 # sortie de la dernière campagne
```

## Prérequis

| Élément | Utilisation |
|---|---|
| Linux avec systemd, `bash` ≥ 4.4 | interpréteur, planification |
| `curl` | contrôles HTTP, webhook |
| `util-linux` (`flock`, `logger`), `coreutils`, `gawk` ou `mawk` | verrou, syslog, calculs |
| `docker` (CLI) | uniquement pour les services de type `docker` |
| `nvidia-smi` (pilote NVIDIA) | uniquement si `GPU_CHECK=yes` |
| `who`, `last` (util-linux), `journalctl` | uniquement si `LOGIN_CHECK=yes`. Lecture du journal système : root, ou membre du groupe `adm` ou `systemd-journal` |
| Apache (ou tout serveur web) | pour publier la page HTML |
| `shellcheck`, `python3` | uniquement pour le jeu de tests |

Le script lit `/proc/meminfo` et `/proc/loadavg` : il est prévu pour Linux.

## Installation

En root sur le serveur supervisé :

```bash
# 1. Script et documentation
install -m 755 supervision.sh /usr/local/bin/supervision.sh
install -d /opt/supervision && install -m 644 README.md /opt/supervision/

# 2. Configuration (à adapter : services, seuils, chemins)
install -d -m 755 /etc/supervision
install -m 640 supervision.conf /etc/supervision/supervision.conf

# 3. Vérification sans rien écrire (mode simulation)
supervision.sh -n

# 4. Planification
install -m 644 systemd/supervision.service systemd/supervision.timer /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now supervision.timer
```

La page est écrite dans `HTML_FILE` (par défaut `/var/www/html/supervision/index.html`),
donc consultable à l'adresse `http://<serveur>/supervision/`.

### Planification

**systemd (méthode retenue).** `supervision.timer` déclenche `supervision.service`
2 minutes après le démarrage puis toutes les 5 minutes. Le service est de type
`oneshot`. `SuccessExitStatus=1 2` indique qu'un WARNING ou un CRITICAL est un résultat
de supervision normal : seul UNKNOWN (3) marque l'unité en échec. Le service est durci
(`ProtectSystem=strict`, écriture limitée à ses répertoires).

```bash
systemctl list-timers supervision.timer   # prochaine exécution
journalctl -u supervision.service -n 50   # journal des derniers passages
```

**Alternative cron** (si systemd n'est pas disponible), dans `/etc/cron.d/supervision` :

```
# m   h dom mon dow user command
*/5   * *   *   *   root /usr/local/bin/supervision.sh -c /etc/supervision/supervision.conf >/dev/null 2>&1
```

Le journal reste disponible dans `LOG_FILE`. Le verrou empêche deux passages de se
chevaucher.

## Utilisation

```
Usage : supervision.sh [-c FICHIER] [-n] [-v] [-s SERVICE] [-V] [-h]
```

| Option | Rôle |
|---|---|
| `-c FICHIER` | fichier de configuration (défaut : `$SUPERVISION_CONF`, sinon `/etc/supervision/supervision.conf`) |
| `-n` | **mode simulation** : les contrôles (en lecture seule) sont effectués, mais rien n'est écrit (CSV, HTML, état, journal) et aucune alerte n'est diffusée. Les purges qui auraient lieu sont annoncées |
| `-v` | mode verbeux : messages `DEBUG` |
| `-s SERVICE` | ne contrôle que ce service (pas de métriques hôte, pas de régénération HTML) |
| `-V` | version |
| `-h` | aide (sur stderr) |

Exemples :

```bash
supervision.sh -n -v                 # essai complet sans effet de bord
supervision.sh -s home-assistant     # contrôle ponctuel d'un service
supervision.sh -c ./test.conf        # autre configuration
supervision.sh 2>/dev/null           # données seules (sans le journal)
```

### Sorties

- **stdout : données.** Une ligne par contrôle (`STATUT TYPE NOM VALEUR UNITÉ DÉTAIL`),
  puis une ligne de synthèse au format des plugins Nagios :
  `SUPERVISION <ÉTAT> - n OK, n WARNING, ... | 'label'=valeur;seuil_w;seuil_c ...`
- **stderr : diagnostics.** Journal horodaté au format ISO 8601 avec niveau :
  `2026-11-17T20:15:02+0100 [INFO] message`. Niveaux : `DEBUG` (avec `-v`), `INFO`,
  `WARN`, `ERROR`, `ALERT`. Le journal est aussi ajouté à `LOG_FILE` (sauf en simulation).

## Configuration

Le fichier est au format `CLE=valeur`. Il est **lu et validé, jamais exécuté**
(contrairement à un `source`) : une clé inconnue, une valeur invalide ou un seuil
d'avertissement supérieur au seuil critique sont refusés avec le code 3. Aucune valeur
métier n'est codée dans le script : tous les paramètres ci-dessous sont obligatoires,
sauf `ALERT_WEBHOOK` et les sections GPU et connexions : `GPU_CHECK` et `LOGIN_CHECK`
valent `no` s'ils sont absents ; s'ils valent `yes`, les paramètres de leur section
deviennent obligatoires.

| Clé | Exemple | Description |
|---|---|---|
| `DISK_PATHS` | `/ /var` | systèmes de fichiers surveillés |
| `DISK_WARN` / `DISK_CRIT` | `80` / `90` | seuils d'occupation disque (%) |
| `MEM_WARN` / `MEM_CRIT` | `85` / `95` | seuils de mémoire utilisée (%) |
| `LOAD_WARN` / `LOAD_CRIT` | `1.5` / `3.0` | seuils de charge 1 min **par cœur** |
| `RESP_WARN_MS` / `RESP_CRIT_MS` | `1000` / `3000` | seuils de temps de réponse HTTP (ms) |
| `HTTP_TIMEOUT` | `5` | délai maximal d'une requête (s) |
| `SERVICE` | `nom\|type\|cible` | un service par ligne, répétable (voir ci-dessous) |
| `CSV_FILE` | `/var/lib/supervision/releves.csv` | historique des relevés |
| `STATE_FILE` | `/var/lib/supervision/etat` | état du passage précédent (pour les alertes) |
| `LOG_FILE` | `/var/log/supervision/supervision.log` | journal |
| `LOCK_FILE` | `/run/lock/supervision.lock` | verrou d'instance unique |
| `HTML_FILE` | `/var/www/html/supervision/index.html` | page de synthèse |
| `RETENTION_DAYS` | `30` | conservation des relevés (0 = illimitée) |
| `HTML_HISTORY` | `50` | nombre d'incidents affichés sur la page |
| `HTML_REFRESH` | `60` | rafraîchissement de la page (s) |
| `ALERT_SYSLOG` | `yes` | copie des alertes dans syslog/journald |
| `ALERT_WEBHOOK` | *(vide)* | URL appelée en POST JSON à chaque alerte |
| `GPU_CHECK` | `yes` | contrôle des GPU NVIDIA par `nvidia-smi` (`yes`/`no`, défaut `no`) |
| `GPU_MEM_WARN` / `GPU_MEM_CRIT` | `90` / `98` | seuils de mémoire vidéo utilisée (%), par carte |
| `GPU_TEMP_WARN` / `GPU_TEMP_CRIT` | `80` / `90` | seuils de température (°C), par carte |

| `LOGIN_CHECK` | `yes` | contrôle des connexions (`yes`/`no`, défaut `no`) |
| `LOGIN_HISTORY` | `10` | nombre de dernières connexions affichées sur la page |
| `LOGIN_WINDOW_H` | `24` | fenêtre de comptage des échecs SSH (heures) |
| `LOGIN_FAILED_WARN` / `LOGIN_FAILED_CRIT` | `5` / `20` | seuils d'échecs d'authentification SSH sur cette fenêtre |

Pour chaque carte, le contrôle GPU produit deux relevés : `gpuN-vram` (mémoire vidéo en %,
avec l'utilisation du GPU dans le détail) et `gpuN-temp` (température en °C). Si
`nvidia-smi` est absent ou ne joint pas le pilote, le relevé est UNKNOWN.

Le contrôle des connexions produit trois relevés :

| Relevé | Source | Contenu | Seuils |
|---|---|---|---|
| `login/sessions` | `who` | nombre de sessions ouvertes et liste `utilisateur@origine` | informatif |
| `login/derniere` | `last` (wtmp) | dernière connexion : utilisateur, origine, terminal, date | informatif |
| `login/echecs-ssh` | `journalctl` (sshd) | nombre de lignes `Failed … for` sur `LOGIN_WINDOW_H` heures et adresse la plus active | `LOGIN_FAILED_WARN` / `LOGIN_FAILED_CRIT` |

La page HTML affiche en plus un tableau des `LOGIN_HISTORY` dernières connexions
(redémarrages exclus). Si le journal système n'est pas lisible par l'utilisateur qui lance
le script, `echecs-ssh` est UNKNOWN plutôt qu'un faux 0.

Types de services :

| Type | Cible | OK | WARNING | CRITICAL | UNKNOWN |
|---|---|---|---|---|---|
| `http` | URL | 2xx/3xx sous le seuil | 4xx, ou temps > `RESP_WARN_MS` | injoignable, 5xx, ou temps > `RESP_CRIT_MS` | — |
| `systemd` | unité | `active` | `activating`, `reloading` | `inactive`, `failed`… | `systemctl` absent |
| `docker` | conteneur | `running` (sain ou sans healthcheck) | `starting`, `restarting` | `unhealthy`, arrêté, introuvable | démon inaccessible |

## Codes de retour

Ils suivent la convention des plugins Nagios / Centreon, ce qui permet d'appeler le
script directement depuis un outil de supervision.

| Code | État | Signification |
|---|---|---|
| `0` | OK | tous les contrôles sont nominaux |
| `1` | WARNING | au moins un seuil d'avertissement franchi |
| `2` | CRITICAL | au moins un seuil critique franchi ou un service indisponible |
| `3` | UNKNOWN | contrôle impossible, erreur d'usage (option invalide), configuration invalide ou instance déjà en cours |

Lorsque plusieurs états coexistent, le plus grave l'emporte :
CRITICAL > WARNING > UNKNOWN > OK.

## Fonctionnement interne

| Exigence | Mise en œuvre |
|---|---|
| Mode strict | `set -euo pipefail` ; gardes explicites sur chaque commande qui peut échouer « normalement » (`curl`, `docker`, `systemctl`, `df`), qui produisent un résultat UNKNOWN ou CRITICAL au lieu d'arrêter le script |
| Structure | une fonction par responsabilité (`parse_args`, `load_config`, `validate_config`, `check_http`, `write_csv`, `purge_csv`, `generate_html`…), `main "$@"` en dernière ligne |
| Interface | 6 options via `getopts`, aide sur stderr, mode simulation `-n` |
| Configuration | fichier `CLE=valeur` analysé ligne à ligne (pas de `source`), validé entièrement avant toute action |
| Journalisation | `log NIVEAU message` horodaté ; données sur stdout, diagnostics sur stderr |
| Robustesse | `trap cleanup EXIT` (fichiers temporaires, verrou), `trap` sur INT/TERM, verrou `flock -n`, écritures atomiques (fichier temporaire puis `mv`) pour le CSV purgé, l'état et la page HTML, codes de retour normalisés |
| Sécurité | configuration jamais exécutée, échappement HTML et JSON, `--` avant les arguments utilisateur, `LC_ALL=C` pour des calculs reproductibles |
| Qualité | 0 remarque ShellCheck (version 0.11.0) sur le script et le jeu de tests |
| Planification | `supervision.service` + `supervision.timer` (alternative cron documentée) |

## Tests

```bash
tests/lancer-tests.sh
```

Le jeu de tests est autonome : il lance un petit serveur HTTP local et remplace
`systemctl`, `docker`, `nvidia-smi`, `who`, `last`, `journalctl` et `logger` par des
simulacres placés en tête du `PATH`, ce qui permet de provoquer chaque situation
(conteneur `unhealthy`, démon Docker arrêté, GPU en surchauffe, attaque SSH…) sans
toucher au système. Dernière campagne : **118 tests réussis, 0 échec**. Le détail et les résultats figurent dans
[`journal-tests.md`](journal-tests.md).

## Exemple de sortie

Exécutions réelles du 17 novembre 2026 sur un poste Pop!_OS (2 × RTX 3060) qui fait
tourner llama.cpp et Ollama. Elles racontent un incident complet : Apache est absent,
le script le détecte et alerte une seule fois, puis Apache est installé et le script
constate le rétablissement. Chaque fichier de [`exemples/sorties/`](exemples/sorties/)
contient la commande, la sortie complète (stdout et stderr) et le code de retour.

| Sortie | Version | Ce qu'elle montre | Code |
|---|---|---|---|
| [`01-simulation.txt`](exemples/sorties/01-simulation.txt) | 1.0.0 | `-n` : contrôles effectués, rien n'est écrit, alerte non diffusée | 2 |
| [`02-premier-passage.txt`](exemples/sorties/02-premier-passage.txt) | 1.0.0 | apache2 inactif : CRITICAL, alerte, CSV et HTML écrits | 2 |
| [`03-second-passage.txt`](exemples/sorties/03-second-passage.txt) | 1.0.0 | état inchangé : pas de nouvelle alerte | 2 |
| [`04-un-seul-service.txt`](exemples/sorties/04-un-seul-service.txt) | 1.0.0 | `-s llama-cpp` : un seul contrôle | 0 |
| [`05-donnees-seules.txt`](exemples/sorties/05-donnees-seules.txt) | 1.0.0 | `2>/dev/null` : uniquement les données | 2 |
| [`06-retablissement-apache.txt`](exemples/sorties/06-retablissement-apache.txt) | 1.0.0 | Apache installé : alerte de rétablissement | 0 |
| [`07-passage-complet.txt`](exemples/sorties/07-passage-complet.txt) | 1.2.0 | GPU, dernières connexions, page publiée et vérifiée via Apache | 0 |

Les sorties 01 à 06 ont été enregistrées avec la version 1.0.0, quand la configuration
s'appelait `exemples/exemple.conf` (aujourd'hui
[`configurations/poste.conf`](exemples/configurations/poste.conf)) et surveillait
encore nfs-server. Elles sont conservées telles quelles.

### 1. Détection de l'incident (sortie 02)

```
$ ./supervision.sh -c exemples/exemple.conf
2026-11-17T19:46:08+0000 [INFO] début de la supervision (supervision.sh 1.0.0, configuration exemples/exemple.conf)
OK       disk    /                       6 %   occupation du système de fichiers
OK       disk    /home                   6 %   occupation du système de fichiers
OK       memory  ram                    21 %   mémoire utilisée
OK       load    cpu                  0.01     charge 1 min 0.11 sur 12 cœur(s)
OK       http    llama-cpp               0 ms  HTTP 200 (http://127.0.0.1:8080/health)
OK       http    ollama                  0 ms  HTTP 200 (http://127.0.0.1:11434/)
OK       systemd ssh                     -     unité ssh : active
OK       systemd tailscale               -     unité tailscaled : active
OK       systemd nfs                     -     unité nfs-server : active
CRITICAL systemd apache                  -     unité apache2 : inactive
2026-11-17T19:46:08+0000 [ALERT] ALERTE systemd:apache : OK -> CRITICAL (unité apache2 : inactive)
2026-11-17T19:46:08+0000 [INFO] 10 relevé(s) ajouté(s) à exemples/donnees/releves.csv
2026-11-17T19:46:08+0000 [INFO] page HTML générée : exemples/donnees/index.html
SUPERVISION CRITICAL - 9 OK, 0 WARNING, 1 CRITICAL, 0 UNKNOWN | 'disk_/'=6%;80;90 'disk_/home'=6%;80;90 'memory_ram'=21%;85;95 'load_cpu'=0.01;1.5;3.0 'http_llama-cpp'=0ms;1000;3000 'http_ollama'=0ms;1000;3000
2026-11-17T19:46:08+0000 [INFO] fin de la supervision : état global CRITICAL
[code de retour : 2]
```

Au passage suivant (sortie 03), apache2 est toujours inactif : aucune nouvelle alerte.

![Page pendant l'incident](exemples/captures/page-apache-version1.png)

### 2. Rétablissement (sortie 06)

```
OK       systemd apache                  -     unité apache2 : active
2026-11-17T20:07:12+0000 [ALERT] RETABLI systemd:apache : CRITICAL -> OK (unité apache2 : active)
...
SUPERVISION OK - 10 OK, 0 WARNING, 0 CRITICAL, 0 UNKNOWN | ...
[code de retour : 0]
```

### 3. Passage complet : GPU, connexions et publication par Apache (sortie 07)

[`poste-complet.conf`](exemples/configurations/poste-complet.conf) active le contrôle des
GPU et des connexions, écrit la page dans `/var/www/html/supervision/index.html` et ajoute
un contrôle `http` de cette page (`page-web`) : le script vérifie lui-même qu'elle est servie.

```
$ ./supervision.sh -c exemples/configurations/poste-complet.conf
...
OK       gpu     gpu0-vram              73 %   NVIDIA GeForce RTX 3060 : VRAM 8955/12288 Mio, utilisation 0 %
OK       gpu     gpu0-temp              55     NVIDIA GeForce RTX 3060 : température 55 °C
OK       gpu     gpu1-vram              68 %   NVIDIA GeForce RTX 3060 : VRAM 8343/12288 Mio, utilisation 0 %
OK       gpu     gpu1-temp              57     NVIDIA GeForce RTX 3060 : température 57 °C
OK       login   sessions                3     3 session(s) ouverte(s) : theo@192.168.1.178, theo@192.168.1.25
OK       login   derniere                -     theo depuis 192.168.1.25 (pts/2) le 2026-11-17T20:16:40+00:00, en cours
OK       login   echecs-ssh              0     0 échec(s) d'authentification SSH sur 24 h
...
OK       http    page-web                0 ms  HTTP 200 (http://127.0.0.1/supervision/)
OK       systemd apache                  -     unité apache2 : active
2026-11-17T20:45:17+0000 [INFO] page HTML générée : /var/www/html/supervision/index.html
SUPERVISION OK - 17 OK, 0 WARNING, 0 CRITICAL, 0 UNKNOWN | ... 'gpu_gpu0-vram'=73%;90;98 ... 'login_echecs-ssh'=0;5;20 ...
[code de retour : 0]

$ curl -sI http://127.0.0.1/supervision/
HTTP/1.1 200 OK
Server: Apache/2.4.58 (Ubuntu)
Content-Type: text/html
```

Page consultée à l'adresse `http://<serveur>/supervision/` :

![Page servie par Apache](exemples/captures/page-apache-version2.png)

### Données produites

[`exemples/donnees/`](exemples/donnees/) contient l'historique `releves.csv`, le fichier
d'état `etat`, le journal `supervision.log` et la page `index.html`. Une ligne du CSV :

```
1794944768,2026-11-17T19:46:08+0000,pop-os,systemd,apache,CRITICAL,,,"unité apache2 : inactive"
```

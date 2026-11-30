# Journal des tests : supervision.sh

**Auteur :** Théo BLAISE, SYSE336 Administration Linux Shell
**Date de la dernière campagne :** 17 novembre 2026
**Version testée :** supervision.sh 1.2.0 (contrôle GPU NVIDIA en 1.1.0, dernières connexions en 1.2.0)

## Environnement

| Élément | Version |
|---|---|
| Système | Pop!_OS 24.04 LTS (base Ubuntu 24.04) |
| Bash | 5.2.21 |
| curl | 8.5.0 |
| awk | mawk 1.3.4 |
| ShellCheck | 0.11.0 |
| Python | 3 (sert uniquement au serveur HTTP de test) |

## 1. Tests automatisés (`tests/lancer-tests.sh`)

### Principe

Le jeu de tests est **autonome et sans effet sur le système** :

- un serveur HTTP local (`python3 -m http.server`) est lancé sur un port aléatoire. Il
  fournit une URL qui répond 200, une URL qui répond 404 et une URL sans serveur
  (connexion refusée) ;
- `systemctl`, `docker`, `nvidia-smi`, `who`, `last`, `journalctl` et `logger` sont remplacés par des **simulacres** placés en tête du
  `PATH`. Des variables d'environnement pilotent leur comportement : unité inactive,
  conteneur `unhealthy`, `starting` ou arrêté, démon Docker injoignable… Le faux `logger`
  écrit dans un fichier, ce qui permet de vérifier ce qui aurait été envoyé à syslog ;
- chaque scénario part d'un répertoire de données vide (`reset_data`) et d'une
  configuration générée (`make_conf`), avec des seuils neutres que chaque test surcharge ;
- le répertoire de travail temporaire est supprimé par un `trap` à la fin.

Lancement :

```bash
tests/lancer-tests.sh       # code 0 si tout passe, 1 sinon
```

### Résultat de la campagne

**118 tests réussis, 0 échec, 0 sauté.** Sortie complète : [`tests/resultats.txt`](tests/resultats.txt).

| # | Domaine | Tests | Ce qui est vérifié | Résultat |
|---|---|---|---|---|
| 1 | Interface et options | 9 | `-h` (aide sur stderr, rien sur stdout, code 0), `-V`, option inconnue, `-c` sans argument, argument positionnel en trop (code 3) | OK |
| 2 | Validation de la configuration | 12 | fichier absent, clé inconnue, seuil non numérique, pourcentage > 100, seuil d'avertissement > seuil critique, type de service inconnu, service en double, URL non http(s), clé obligatoire manquante, **non-exécution** de `$(…)` placé dans la configuration | OK |
| 3 | Exécution nominale | 22 | code 0, une ligne par contrôle sur stdout, synthèse Nagios et données de performance, séparation stdout/stderr, format horodaté du journal, CSV (en-tête, 6 relevés, ajout au passage suivant), page HTML, journal fichier, fichier d'état, absence de fichiers temporaires résiduels, `-v` → `DEBUG` | OK |
| 4 | Anomalies et codes de retour | 15 | HTTP injoignable → 2, HTTP 404 → 1, temps de réponse > seuil → 1, disque / mémoire / charge au-delà des seuils → 1 ou 2, chemin disque inexistant → 3, unité inactive → 2, conteneur `unhealthy` / arrêté / inexistant → 2, `starting` → 1, démon Docker arrêté → 3, **agrégation** (CRITICAL l'emporte sur WARNING et UNKNOWN) | OK |
| 4 bis | GPU NVIDIA (`nvidia-smi`) | 12 | sans `GPU_CHECK` aucun contrôle GPU ; GPU nominaux → 0, VRAM (4000/12000 Mio = 33 %) et température relevées, données de performance ; VRAM > seuil → 1 ; température critique → 2 et carte identifiée ; pilote inaccessible → 3 ; `GPU_CHECK=yes` sans seuils, seuils inversés, valeur invalide → refusés (3) | OK |
| 4 ter | Dernières connexions | 15 | sans `LOGIN_CHECK` aucun contrôle ; sessions (`who`), dernière connexion (`last`), 0 échec SSH → 0 ; tableau « Dernières connexions » dans la page, connexion locale affichée « local », redémarrages exclus, limite `LOGIN_HISTORY` ; 6 échecs (seuil 5) → 1 avec l'adresse la plus active ; 25 échecs (seuil 20) → 2 ; journal non lisible → 3 (pas de faux 0) ; paramètres manquants ou seuils inversés refusés (3) | OK |
| 5 | Mode simulation `-n` | 7 | les contrôles ont lieu (code 2 obtenu), le mode est annoncé, **aucun** CSV, HTML, état ni journal n'est écrit, aucune alerte n'est envoyée à syslog | OK |
| 6 | Verrou d'instance unique | 3 | une seconde instance est refusée (code 3, message explicite), puis acceptée une fois le verrou libéré | OK |
| 7 | Alertes sur changement d'état | 7 | pas d'alerte si l'état initial est OK, alerte OK → CRITICAL (journal + syslog), **pas de répétition** si l'état est inchangé, alerte de rétablissement CRITICAL → OK, un webhook en échec est journalisé sans interrompre la supervision | OK |
| 8 | Rétention de l'historique | 5 | en simulation, la purge est annoncée mais rien n'est supprimé ; en réel, le relevé de plus de `RETENTION_DAYS` jours est purgé, le relevé récent et l'en-tête sont conservés | OK |
| 9 | Option `-s` | 4 | seul le service demandé est contrôlé ; un service absent de la configuration est refusé (code 3) | OK |
| 10 | Page HTML | 4 | statut global, section « Derniers incidents », présence de l'incident, rafraîchissement configurable | OK |
| 11 | Qualité | 3 | **ShellCheck : 0 remarque**, `bash -n`, `main "$@"` en dernière ligne | OK |

Extrait de la sortie (fin de campagne) :

```
11. Qualité
  OK    ShellCheck : aucune remarque sur supervision.sh
  OK    syntaxe bash valide (bash -n)
  OK    main "$@" en dernière ligne

Bilan : 118 réussi(s), 0 échec(s), 0 sauté(s)
```

## 2. Tests manuels complémentaires

| Test | Commande / procédure | Attendu | Obtenu |
|---|---|---|---|
| Exécution réelle sur le poste | `./supervision.sh -c exemples/configurations/poste.conf` (llama.cpp, Ollama, ssh, tailscaled, nfs-server, apache2) | relevés réels, CRITICAL pour apache2 qui n'est pas démarré, code 2 | conforme, voir [`exemples/sorties/`](exemples/sorties/) |
| Anti-répétition des alertes | deux passages successifs | alerte au 1er passage seulement | conforme (`sorties/02-premier-passage.txt` puis `sorties/03-second-passage.txt`) |
| Données seules | `./supervision.sh -c … 2>/dev/null` | aucune ligne de journal sur la sortie | conforme (`sorties/05-donnees-seules.txt`) |
| Rétablissement réel | installation et démarrage d'Apache, puis `./supervision.sh -c exemples/configurations/poste.conf` | alerte `RETABLI systemd:apache : CRITICAL -> OK`, code 0 | conforme (`sorties/06-retablissement-apache.txt`) |
| Publication par Apache | `./supervision.sh -c exemples/configurations/poste-complet.conf` puis `curl -sI http://127.0.0.1/supervision/` | page écrite dans `/var/www/html/supervision/`, servie en HTTP 200, contrôle `page-web` OK | conforme (`sorties/07-passage-complet.txt`, `captures/page-apache-version2.png`) |
| GPU réels | `./supervision.sh -c exemples/configurations/poste-complet.conf` sur 2 × RTX 3060 avec llama.cpp chargé | 4 relevés GPU (VRAM 73 % et 68 %, 55 et 57 °C), état OK | conforme (`sorties/07-passage-complet.txt`, `captures/page-apache-version2.png`) |
| Connexions réelles | même commande, 3 sessions SSH ouvertes depuis 2 postes | 3 sessions, dernière connexion theo depuis 192.168.1.25, 0 échec SSH sur 24 h, tableau des 10 dernières connexions sur la page | conforme (`sorties/07-passage-complet.txt`, `captures/page-apache-version2.png`) |
| Interruption par signal | `kill -TERM` pendant une requête HTTP vers un serveur qui ne répond jamais | message `WARN signal TERM reçu`, code 3, aucun fichier temporaire restant | conforme (voir la remarque ci-dessous) |
| Unités systemd | `systemd-analyze verify systemd/supervision.service systemd/supervision.timer` | aucune erreur de syntaxe | seule remarque : `/usr/local/bin/supervision.sh` absent, ce qui est normal avant l'installation |
| Option invalide | `./supervision.sh -x` | message d'erreur et aide sur stderr, code 3 | conforme |
| Page HTML | ouverture de `exemples/donnees/index.html` dans Firefox | page lisible, état global, incidents | conforme (`captures/page-apache-version1.png`) |

## 3. Anomalies trouvées et corrigées

| Anomalie | Détection | Correction |
|---|---|---|
| ShellCheck 0.11 : SC1003 sur l'échappement de `\` dans `json_escape` | test « Qualité » | réécriture sans guillemets simples : `${s//\\/\\\\}`. Résultat vérifié : `a\b"c` donne `a\\b\"c` |
| ShellCheck 0.11 : SC2329 « fonction jamais appelée » sur `cleanup` et `on_signal` | test « Qualité » | faux positif, car ces fonctions sont appelées par `trap`. Directive `# shellcheck disable=SC2329` ajoutée localement, avec sa justification |
| ShellCheck : SC2016 dans `lancer-tests.sh` (`$(…)` entre guillemets simples, volontaire) | analyse du jeu de tests | écriture équivalente entre guillemets doubles avec `\$` |

## 4. Limites connues

- **Délai de prise en compte d'un signal :** bash n'exécute un `trap` qu'à la fin de la
  commande au premier plan. Si un `curl` est en cours, l'arrêt intervient donc au plus
  tard après `HTTP_TIMEOUT` secondes. Pendant le test, le signal est arrivé à
  19:47:39 et a été traité à 19:47:57, avec `HTTP_TIMEOUT=20`. Le délai est borné par la
  configuration et le nettoyage a bien eu lieu.
- La charge et la mémoire sont lues dans `/proc` : le script est réservé à Linux.
- Le temps de réponse est arrondi à la milliseconde. Un service local très rapide
  affiche donc `0 ms`.

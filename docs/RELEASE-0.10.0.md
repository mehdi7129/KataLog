# KataLog 0.10.0 · build 33

Publiée le **18 décembre 2026** depuis le commit [`1d3b813`](https://github.com/mehdi7129/KataLog/commit/1d3b8133a0d0cb1bc87fc0a2c7287d0c8c3e5933).
[Archives et empreintes](#archives-publiées) · [Mise à jour par Sparkle](#mise-à-jour-par-sparkle)

**Compatibilité** — macOS 27.x sur Apple Silicon. Le moteur d’analyse est
inclus. Les Mac Intel et les Mac sous macOS 15 ou 26 peuvent télécharger
[la version 0.9.0](https://github.com/mehdi7129/KataLog/releases/tag/v0.9.0).

[Télécharger le DMG](https://github.com/mehdi7129/KataLog/releases/download/v0.10.0/KataLog-0.10.0-macOS-arm64.dmg) · [Release](https://github.com/mehdi7129/KataLog/releases/tag/v0.10.0) ·
[Installer](../README.md#installer) · [Mettre à jour](UPDATING.md#passage-à-0100) ·
[Changelog](../CHANGELOG.md)

## Retrouver le moteur en cause

1. Ouvrir un vol dans **Historique**, puis **Synthèse → Moteurs**.
2. Choisir **Références du log** pour voir la correspondance de ce vol.
3. Ouvrir les messages du moteur pour lire les occurrences horodatées.
   Dans **Alertes**, développer le groupe pour retrouver chaque observation.

Le nœud CAN 111 à l’index 1 illustre l’importance du fichier source.

| Valeur de `UAVCAN1_M_ID` dans le log | Référence affichée |
| --- | --- |
| 6902 | Moteur E02 |
| 7002 | Moteur F02 |
| 7102 | Moteur G02 |
| 0, paramètre absent ou données contradictoires | Référence moteur indéterminée |

Par exemple, si le log contient `UAVCAN1_M_ID = 7002` et relie le nœud 111 à
l’index 1 et à la fonction 102, une alerte peut apparaître ainsi.

> **Moteur F02** · CAN 111 · index 1 · fonction 102 · `UAVCAN1_M_ID = 7002`
>
> `[uavcan:111:] Torqeedo: err:7 motor high current`

Ces exemples supposent que l’index et le nœud sont reliés sans ambiguïté.
KataLog vérifie les indices ESC, les fonctions et les relevés du fichier
avant de lire le paramètre correspondant parmi `UAVCAN0_M_ID` à `UAVCAN3_M_ID`. L’alias
du drone peut changer sans modifier cette correspondance. Le texte d’origine,
le code et les détails disponibles restent consultables. Les relevés binaires
et les messages sur le même incident sont présentés séparément pour éviter
un double comptage. La référence indique le moteur signalé par le firmware.
La cause physique d’un défaut reste à vérifier sur l’appareil.

Sur un ancien log, rendre la source accessible et rouvrir la fiche.
Le [contrat d’import](IMPORT-CONTRACT.md) précise les contrôles d’identité.

## Collecte et bibliothèque

- [Grands logs](../README.md#reprendre-un-grand-log) et fichiers en cours
  d’écriture, reprise de téléchargement, vérification de la copie.
- [Vider la file](../README.md#vider-la-file-de-téléchargement) tout en conservant
  les copies vérifiées.
- [Alias et horaires de vol](../README.md#retrouver-un-log-dans-le-finder)
  pour les nouvelles copies. Les anciens fichiers gardent leur nom.
- Sauvegarde et restauration des copies GCS et USB en attente d’analyse.

## Vérifications

Sur macOS 27.x, les premières suites locales du build 33 ont réussi avec 570 tests Swift,
753 tests Python, corpus privé compris, et 19 tests JavaScript. Les vérifications
d’interface couvrent plusieurs moteurs dans un vol, le même nœud dans plusieurs
vols, les paramètres absents, dupliqués ou contradictoires et le filtrage
des messages. Les données réelles restent hors du dépôt.

La [procédure de distribution](RELEASING.md) décrit les vérifications du
package, du manifeste, des téléchargements et du flux de mise à jour. Le banc
USB utilise un pseudo-terminal. Il ne mesure ni le débit ni la compatibilité
d’un contrôleur physique.

## Qualification de la branche

La [PR nº 54](https://github.com/mehdi7129/KataLog/pull/54) a été contrôlée sur le commit [ce734d2](https://github.com/mehdi7129/KataLog/commit/ce734d233f4081cfdc9e9adba0b1687200aa5de8).
Les [suites publiques et le package ARM64](https://github.com/mehdi7129/KataLog/actions/runs/50306135878) ont réussi sous macOS 27.0.1 avec 570 tests Swift, 752 tests Python et 19 tests JavaScript. Le cas Python nécessitant le corpus privé a été exécuté sur le Mac de validation. Les sept contrôles du package de test ont réussi.

Le [banc de mise à jour](https://github.com/mehdi7129/KataLog/actions/runs/50306375729) couvre l’installation et la relance, le rejet des archives et des flux modifiés, un téléchargement interrompu et un fichier manquant. Les cinq scénarios ont réussi sur des applications jetables.

### Mesures de capacité

Le [banc GitHub](https://github.com/mehdi7129/KataLog/actions/runs/50306136012) et le banc local utilisent chacun une bibliothèque synthétique de 50 000 logs, cinq millions de messages et 500 identités. Les temps ci-dessous sont les p95 en millisecondes, première requête comprise. Avec cinq répétitions, le p95 correspond au maximum mesuré.

| Requête | GitHub · macOS 27.0.1 | Mac local · macOS 27.2.1 |
| --- | ---: | ---: |
| Vue d’ensemble | 252,8 | 296,9 |
| Un contrôleur | 220,7 | 313,0 |
| Groupes | 38,2 | 67,1 |
| Famille d’alertes | 182,9 | 275,9 |
| Recherche | 172,1 | 236,0 |
| Messages | 37,5 | 74,8 |
| Carte | 38,2 | 31,5 |
| Registre des drones | 81,8 | 241,5 |

Lors de ces deux mesures, les huit requêtes passent sous les 500 ms. Le test SQL
respecte aussi son plafond de 512 Mio de mémoire résidente, avec un pic de
511,5 Mio sur le runner GitHub et de 288,9 Mio en local. La marge sur le runner
est faible. La création initiale de l’index précède ces requêtes et a demandé
respectivement 153,9 s et 645,3 s. Ces durées varient selon le Mac et son cache.

Le test Swift de la **file GCS** est distinct du banc SQL. Pour 50 000 demandes
réparties entre 500 appareils fictifs, l’intervalle maximal entre deux
exécutions de la tâche témoin sur le `MainActor` est de 146,8 ms. Le processus de test atteint 577,6 Mio
de mémoire résidente. Ce scénario ne fait aucune requête réseau et ne mesure
donc pas le débit d’une flotte physique.

### Variabilité observée pendant la publication du flux

Le contrôle de la [documentation et du flux signé](https://github.com/mehdi7129/KataLog/commit/af06229ef0fc18067dac32de9b56b2eae9291079)
a reproduit des dépassements sur GitHub. Ce commit conserve le moteur, les requêtes
SQL et le banc du tag publié. Les quatre tentatives ci-dessous ont échoué.
Les mesures initiales restent valables pour leurs exécutions respectives.
Elles ne garantissent pas une consultation en moins de 500 ms dans toutes les conditions.

| Exécution | Vue d’ensemble · p95 (ms) | Un contrôleur · p95 (ms) | Pic (Mio) | Bilan SQL |
| --- | ---: | ---: | ---: | --- |
| [GitHub · 1](https://github.com/mehdi7129/KataLog/actions/runs/50383678366/attempts/1) | 503,97 | 510,02 | 465,34 | Échec · latence |
| [GitHub · 2](https://github.com/mehdi7129/KataLog/actions/runs/50383678366/attempts/2) | 850,74 | 696,34 | 466,69 | Échec · latence |
| [GitHub · 3](https://github.com/mehdi7129/KataLog/actions/runs/50383678366/attempts/3) | 265,36 | 251,52 | 512,17 | Échec · mémoire |
| [GitHub · 4](https://github.com/mehdi7129/KataLog/actions/runs/50383678366/attempts/4) | 709,44 | 482,07 | 462,30 | Échec · latence |
| Mac local · tag publié | 117,70 | 110,25 | 441,88 | Réussi |

Pour les six requêtes absentes du tableau, le p95 est resté sous 500 ms
à chaque essai. Lors du troisième essai, le pic de mémoire a dépassé le
plafond de 176 Kio. Les contrôles d’identité des résultats et les huit tests
Swift ciblés ont réussi lors des quatre passages sur GitHub.
Les durées et la mémoire varient entre machines. La cause de ces écarts reste inconnue.
Les seuils de 500 ms et 512 Mio ont été conservés sur toutes les exécutions.

Sur une bibliothèque synthétique de même taille, une comparaison locale des
requêtes avant et après l’ajout des références moteur a produit les mêmes
données sur neuf réponses, deuxième page des messages comprise. Seules les
heures de génération et de vérification de disponibilité des sources diffèrent.
Ce contrôle de contenu est distinct de la mesure des temps de réponse.

### Environnement du test de capacité

Lors d’un [cinquième contrôle GitHub](https://github.com/mehdi7129/KataLog/actions/runs/50392511869/attempts/1),
la première consultation du registre a pris **748 ms**. Les quatre suivantes
ont pris moins de 35 ms. Les sept autres requêtes, les contrôles d’identité
et les huit tests Swift ont réussi. Le pic de mémoire est de 473,28 Mio.
Le contrôle SQL reste en échec.

Ces cinq essais GitHub utilisaient le Python de la machine de test
(3.13.17 avec SQLite 3.50.4). Le moteur livré contient CPython 3.13.15 avec
SQLite 3.53.1. Cet écart rend les mesures difficiles à comparer.
Il ne permet pas d’expliquer à lui seul les dépassements.

Pour tester la version embarquée de SQLite, le [workflow de capacité](../.github/workflows/capacity.yml)
lance désormais le même script de mesure avec le Python qui sert à construire
le moteur. Les données, les huit requêtes, les cinq répétitions, les contrôles
d’identité et les plafonds restent inchangés. Chaque exécution crée sa propre
bibliothèque. Les résultats avec cet environnement figurent dans les
[notes de la release](https://github.com/mehdi7129/KataLog/releases/tag/v0.10.0).
Cette évolution du test ne change aucune archive publiée.

## Test d’annulation USB

Sur le [premier essai du commit fusionné](https://github.com/mehdi7129/KataLog/actions/runs/50314220699/attempts/1),
les sept contrôles du package ont réussi. Le banc USB a ensuite échoué lors
d’une annulation simulée. Le processus a renvoyé le code `1` au lieu de `130`.
Le journal ne contient pas le message JSON associé. La cause reste indéterminée.
Cette tentative ne sert pas à distribuer l’application.

Sur le Mac de validation, la compilation locale du même arbre a passé
40 interruptions en MAVLink 1 et 40 en MAVLink 2. Le test a varié le délai entre
la détection de la requête de données et l’envoi de `SIGTERM` de 0 à 800 ms.
Chaque essai a produit `cancelled=true`, le code `130` et aucune copie partielle.
Le port a pu être rouvert après chaque série. Les deux scénarios complets
avec transfert, contrôle du SHA-256, cache et annulation ont également réussi.

La [deuxième tentative sur GitHub](https://github.com/mehdi7129/KataLog/actions/runs/50314220699/attempts/2)
a reconstruit le paquet depuis le même commit, avec les mêmes critères.
Les deux protocoles ont réussi avec 14 blocs perdus puis récupérés par transfert,
un SHA-256 conforme, une annulation reconnue et le port libéré. Les résultats
des suites Swift, Python et JavaScript du premier passage restent valides.
Ce second paquet a servi à la première série de contrôles des archives signées.

Une série sur l’app signée issue du paquet GitHub a reproduit
les 80 interruptions du banc local. Ces deux premières séries ont donné le code
attendu lors des 160 interruptions simulées sur le Mac de validation. Ces essais
n’expliquent pas l’échec initial et ne couvrent aucun appareil physique.

## Archives publiées

Le [tag annoté `v0.10.0`](https://github.com/mehdi7129/KataLog/tree/v0.10.0) désigne exactement le commit
`1d3b8133a0d0cb1bc87fc0a2c7287d0c8c3e5933`. Le contenu des 402 fichiers de l’archive de sources
correspond à l’arbre Git du tag. Les cinq fichiers ci-dessous ont été vérifiés
après téléchargement anonyme. Le fichier `SHA256SUMS.txt` couvre les quatre
autres fichiers.

| Fichier | Octets | SHA-256 |
| --- | ---: | --- |
| [KataLog-0.10.0-macOS-arm64.dmg](https://github.com/mehdi7129/KataLog/releases/download/v0.10.0/KataLog-0.10.0-macOS-arm64.dmg) | 22 580 610 | `cd925d2830aff74be35853f6f61dff6ac03e51f8a5c8a2f8e687ea14b986fad8` |
| [KataLog-0.10.0-macOS-arm64.zip](https://github.com/mehdi7129/KataLog/releases/download/v0.10.0/KataLog-0.10.0-macOS-arm64.zip) | 22 788 946 | `1aa56703a53d13960582aaf02085962621dc4dbaec78a957817d5258cbade513` |
| [KataLog-0.10.0-source.zip](https://github.com/mehdi7129/KataLog/releases/download/v0.10.0/KataLog-0.10.0-source.zip) | 3 013 032 | `9206cf594a813488a499cee11737bb443602201d55861611bd48053479c8d7c7` |
| [KataLog-build-content.json](https://github.com/mehdi7129/KataLog/releases/download/v0.10.0/KataLog-build-content.json) | 35 023 | `c714b3da9b7d7e843765c795db70b4750ab07b8d19885a91adeb16320798f05c` |
| [SHA256SUMS.txt](https://github.com/mehdi7129/KataLog/releases/download/v0.10.0/SHA256SUMS.txt) | 379 | `ffcf4e064ce3cb128cf511ba929bf389f957a4bc745c66b33fc4477fa5df273a` |

### Vérification des installateurs

Apple a accepté l’app et le DMG. Les tickets sont agrafés à l’app, à son
moteur et au DMG. Après éjection, les fichiers et liens de l’app copiée
depuis le DMG correspondent à ceux de l’app extraite du ZIP.

Une [première exécution](https://github.com/mehdi7129/KataLog/actions/runs/50351298895) a été interrompue.
Une instance a réussi le test de lancement avec arrêt par signal. GitHub a
annulé le second job après 15 minutes sans lui attribuer de runner. Aucune
étape n’y a démarré. Les [deux premiers essais](https://github.com/mehdi7129/KataLog/actions/runs/50354413455/attempts/1)
de la [nouvelle exécution](https://github.com/mehdi7129/KataLog/actions/runs/50354413455/attempts/2)
ont rencontré la même absence de runner. Les jobs concernés ont été relancés
avec les mêmes empreintes. Au [troisième essai](https://github.com/mehdi7129/KataLog/actions/runs/50354413455/attempts/3),
les deux tests natifs ont réussi. Les instances ont rapporté le même
`IOPlatformUUID`, ce qui a bloqué l’attestation. Une [autre exécution](https://github.com/mehdi7129/KataLog/actions/runs/50361000127)
a manqué d’un second runner.

Le [correctif de la procédure](https://github.com/mehdi7129/KataLog/pull/55) vérifie les affectations
GitHub et les sessions de démarrage. Lorsque les empreintes de plateforme
sont identiques, les deux étapes de test doivent aussi se chevaucher.
Les reçus retenus proviennent d’une seule tentative. Le code de l’app
n’a pas changé. Les [tests de la correction](https://github.com/mehdi7129/KataLog/actions/runs/50363911525)
et le [contrôle de capacité](https://github.com/mehdi7129/KataLog/actions/runs/50363911627) ont réussi
avant fusion. Deux essais ont dû être relancés faute de machine disponible.
La [compilation du tag](https://github.com/mehdi7129/KataLog/actions/runs/50374820986/attempts/1) a validé les 570 tests Swift, 757 tests
Python publics et 19 tests d’interaction Node.js.
La suite complète a aussi réussi localement, avec **758 tests Python**.
Ce total comprend cinq nouveaux tests de la procédure d’attestation et le
test réservé aux neuf ULogs de référence. Les empreintes des neuf originaux
sont restées identiques.

Au [premier essai du paquet final signé](https://github.com/mehdi7129/KataLog/actions/runs/50381508722),
les deux instances ont validé les dix contrôles de distribution. Un des
deux tests USB simulés a ensuite retrouvé le même écart de code de sortie
sur une annulation. L’autre a réussi. La sortie d’erreur était vide et
le test n’a pas conservé la sortie standard du processus. La cause de cet
écart intermittent reste inconnue. Ce passage ne sert pas à la promotion.

Les 80 interruptions ont été répétées sur le paquet final notarisé.
Les trois séries locales totalisent **240 annulations simulées réussies**.
Deux bancs locaux ont également exécuté la séquence complète en parallèle,
l’un depuis le ZIP, l’autre depuis le DMG. Chaque banc a vérifié le transfert, la copie
en cache, l’annulation et la réouverture du port avec MAVLink 1 et 2.
KataLog a refusé la collecte lorsque l’identité du contrôleur simulé avait
changé ou que celui-ci se déclarait armé.

La [qualification des archives signées](https://github.com/mehdi7129/KataLog/actions/runs/50382239034/attempts/1)
a exécuté l’app après éjection sur deux instances Apple Silicon distinctes.
Les attestations GitHub des deux conteneurs ont été vérifiées avec le commit,
le workflow et le prédicat `signed-distribution/v1` de cette livraison.

| Instance native | macOS | Distribution | USB simulé | Fermeture de l’app |
| --- | --- | ---: | --- | --- |
| Mac A | 27.0.1 | 10/10 | MAVLink 1 et 2 | `SIGTERM`, fermeture normale non vérifiée |
| Mac B | 27.0.1 | 10/10 | MAVLink 1 et 2 | `SIGTERM`, fermeture normale non vérifiée |

Le banc de lancement vérifie l’initialisation de la bibliothèque et l’intégrité
SQLite. Un arrêt par signal limite ce contrôle au démarrage. Les deux passages
du même test sous macOS 27.2.1 sur le Mac de validation se sont terminés par
une fermeture normale avec un code de sortie nul.

Un premier essai local a laissé « Tous les clients » actif alors que le test
attendait un client précis. Il s’est arrêté avant toute requête de collecte.
Après sélection explicite du client de test, le scénario a abouti.

Sur le Mac de validation, trois contrôleurs simulés ont proposé le même
chemin distant. **Tout collecter** a conservé trois copies distinctes, les
alias choisis, l’horodatage GPS et le client après redémarrage. Même en
permutant les alias, la fiche de chaque log a affiché la référence issue de
son propre paramètre sur le nœud 111.

## Mise à jour par Sparkle

Sur une copie isolée de la 0.9.0 (build 28), Sparkle 2.10.0 a accepté le flux
et le ZIP signés, installé le build 33 et relancé son programme de test.
L’app mise à jour a ensuite ouvert deux fois une ancienne bibliothèque
synthétique. Les empreintes des cinq ULogs, les deux demandes terminées,
les cinq associations au client, l’alias et la note ont été conservés.

Sur dix versions de macOS comparées avec `SUStandardVersionComparator`, seules
les versions 27.x sont éligibles. Une seconde vérification Ed25519 avec
CryptoKit et la clé publique embarquée a accepté le flux signé et son ZIP.
La même vérification a rejeté chaque copie dont un octet avait été modifié.

Le [flux stable Apple Silicon](../updates/stable/appcast.xml) annonce le ZIP
ci-dessus pour les versions 27.x de macOS. Son empreinte SHA-256 est
`2f4701916d2ab56ac7b263055255dde4627ac7eb2bcd4aa490f4bb5a82a3dc90`.
Le [flux Intel](../updates/stable-intel/appcast.xml) conserve le build 28.
Les résultats du contrôle des adresses publiques après fusion du flux
sont consignés dans les [notes de version](https://github.com/mehdi7129/KataLog/releases/tag/v0.10.0).

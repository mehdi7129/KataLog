<img src="assets/icon/KataLog.iconset/icon_128x128@2x.png" width="96" height="96" alt="Icône KataLog">

# KataLog

**Récupérez, classez et comprenez vos logs PX4 sur Mac.**

KataLog réunit les fichiers ULog de vos drones et AquaDrones dans une bibliothèque
locale. Importez un dossier, récupérez les logs depuis une GCS Drotek ou branchez
un contrôleur PX4 en USB, puis consultez les vols, messages, trajectoires et rapports.

**Candidate 0.11.0 · build 35 · macOS 27.x · Apple Silicon · GPL-3.0-only**

La [comparaison des régimes moteur](#comparer-les-régimes-moteur) permet de lire
quatre régimes au même instant, y compris sur un log de plusieurs heures.
La version publique proposée ci-dessous reste la 0.10.0.

[**Télécharger le DMG 0.10.0**](https://github.com/mehdi7129/KataLog/releases/download/v0.10.0/KataLog-0.10.0-macOS-arm64.dmg) ·
[Mac Intel ou macOS 15/26](#installer) ·
[Guide utilisateur](docs/README.md) · [Nouveautés](CHANGELOG.md) ·
[Contribuer](CONTRIBUTING.md)

## Nouveautés de la 0.10.0

- **[Moteurs Aqua](#identifier-un-moteur-aqua)**. Dans la synthèse du vol, repérez le moteur concerné, par exemple **E02**, puis ouvrez ses messages. KataLog indique quand le log ne permet pas de l’identifier.
- **[Collecte GCS](#reprendre-un-grand-log)**. Reprenez un grand log, attendez la fin de son écriture ou [videz la file](#vider-la-file-de-téléchargement) en conservant les copies vérifiées.
- **[Alias et horaires](#retrouver-un-log-dans-le-finder)**. Retrouvez le nom du drone sur la carte et dans le nom des nouvelles copies, avec l’heure du vol lorsqu’elle est connue.

## Installer

| Version | Mac compatible | Disponibilité |
| --- | --- | --- |
| 0.10.0 · build 33 | Apple Silicon sous macOS 27.x | [DMG arm64](https://github.com/mehdi7129/KataLog/releases/download/v0.10.0/KataLog-0.10.0-macOS-arm64.dmg) · [Notes de version](https://github.com/mehdi7129/KataLog/releases/tag/v0.10.0) |
| 0.9.0 · build 28 | Apple Silicon sous macOS 15 ou 26 | [DMG arm64](https://github.com/mehdi7129/KataLog/releases/download/v0.9.0/KataLog-0.9.0-macOS-arm64.dmg) |
| 0.9.0 · build 28 | Intel sous macOS 15 ou 26 | [DMG x86_64](https://github.com/mehdi7129/KataLog/releases/download/v0.9.0/KataLog-0.9.0-macOS-x86_64.dmg) |

Dans le menu **Pomme → À propos de ce Mac**, regardez la version de macOS et la
puce. Une puce Apple M1 ou plus récente correspond à **Apple Silicon**.

Quittez KataLog, ouvrez le DMG, glissez **KataLog.app** dans **Applications**,
éjectez le disque, puis lancez l’app. Les distributions stables sont signées
Developer ID et notarisées par Apple. Le moteur Python est inclus.

La première ouverture crée une bibliothèque vide. Remplacer l’app lors d’une mise
à jour conserve les analyses, clients, notes, favoris et réglages existants.

[Contrôles de la version 0.10.0](docs/RELEASE-0.10.0.md) ·
[Empreintes SHA-256](https://github.com/mehdi7129/KataLog/releases/download/v0.10.0/SHA256SUMS.txt) ·
[Toutes les versions](https://github.com/mehdi7129/KataLog/releases)

## Récupérer les logs

### Depuis un dossier

Cliquez sur **Importer**, choisissez un dossier contenant des `.ulg`, puis
**Référencer les fichiers** ou **Copier vers mes archives**. KataLog parcourt les
sous-dossiers et reconnaît les fichiers déjà analysés. Conservez les originaux
ou archivez-les pour pouvoir recalculer leurs analyses plus tard. L’import
accepte les fichiers réguliers sous le dossier sélectionné, avec un plafond de
1 Gio par fichier. Chaque import accepte jusqu’à 32 Gio de tailles logiques et 32 Gio de lectures cumulées, archivage et vérifications compris. Le parcours est limité à 200 000 entrées et à une heure. Si une limite est atteinte, les analyses déjà validées sont conservées. Importez les sous-dossiers séparément.

### Depuis une GCS Drotek

Dans **Collecte GCS**, connectez votre GCS et choisissez le dossier de destination.
Utilisez **Tout collecter**, ou ouvrez **Voir les logs** pour sélectionner les
fichiers de chaque drone. Vous pouvez consulter un autre appareil et ajouter ses
logs à la file pendant un téléchargement. Chaque demande conserve son appareil,
son client destinataire et son dossier. Vous pouvez choisir un autre client
pour les demandes suivantes pendant le transfert en cours.

Les transferts peuvent avancer sur plusieurs drones, avec un fichier à la fois
par drone. Le protocole Drotek historique utilise MQTT et HTTP sur un réseau
local de confiance. Si la GCS ou la passerelle prend en charge TLS, activez
**Exiger une GCS authentifiée**, choisissez son autorité de certification et
renseignez son nom et ses ports. KataLog vérifie le certificat pour MQTT et HTTPS.

#### Retrouver un log dans le Finder

Donnez un alias au drone avec **Identifier**. Si le drone est reconnu et que le
GPS fournit une heure fiable, la copie prend un nom comme
`AQUA_2__2024-02-29__23_59_59.ulg`. Le nom indique le début de
l’enregistrement en UTC, comme la fiche détaillée. La liste **Historique**
et le Finder affichent le même instant dans le fuseau du Mac, parfois le lendemain.

Dans **Voir les logs**, le nom de la carte reste visible au-dessus du nom
sur ce Mac. Changer l’alias s’applique aux prochains téléchargements et laisse
les copies précédentes en place. [Cas sans GPS ou sans alias](docs/GCS-COLLECTION.md#nom-et-date-des-copies).

Pour un ancien log, ouvrez sa fiche dans **Historique**, puis choisissez
**Exporter ce log**. Les exports JSON et HTML proposent le même nom avec
l’alias actuel et la date du vol. Le JSON conserve le nom du fichier source
et l’heure à laquelle vous avez produit le rapport.

#### Reprendre un grand log

**Si le drone enregistre encore**, la taille affichée peut augmenter. KataLog
met à jour la demande et vérifie de nouveau la taille après 15 secondes.
Laissez cette demande dans la file. Si le fichier a disparu ou si sa taille a diminué,
cliquez sur **Actualiser** dans **Voir les logs**.

**Si la GCS interrompt la copie** (par exemple avec le code 2), vous pouvez
lire le fichier directement sur la carte du drone depuis le Mac.

1. Dans **Collecte GCS**, connectez la GCS et ouvrez **Voir les logs** sur
   le drone PX4 compatible et désarmé.
2. Activez **Téléchargement direct**. Saisissez l’IPv4 privée du **drone**,
   sans numéro de port.
3. Cliquez sur **En direct** en face du fichier. Pour plusieurs logs, cochez-les
   et choisissez **Ajouter à la file**. Si la file est en pause, cliquez sur
   **Reprendre**.

Le passage de la GCS au mode direct lance une nouvelle copie depuis la carte.
Si la liaison directe se coupe, KataLog reprend au dernier bloc enregistré.
Au-delà de 64 Mio, la première moitié de la progression du fichier indique
la copie et la seconde la comparaison octet par octet avec le drone.
Cette vérification peut aussi reprendre après une coupure. Après un redémarrage
de KataLog, ressaisissez l’adresse du drone pour reprendre en direct.

Le mode direct utilise MAVFTP sans chiffrement sur TCP 5760. Réservez-le à un
réseau local de confiance. Si vous activez **Exiger une GCS authentifiée**,
KataLog masque le mode direct. **Tout collecter** continue de passer par la GCS.

| Opération | Limite par fichier |
| --- | --- |
| Téléchargement via la GCS | 8 Gio |
| Téléchargement direct par le réseau | 4 Gio moins un octet |
| Analyse dans KataLog | 1 Gio |

Les fichiers vérifiés de plus de 1 Gio restent dans le dossier de collecte.

#### Vider la file de téléchargement

Dans **Collecte GCS**, cliquez sur **Arrêter** si une collecte est en cours.
Attendez la fin des opérations locales, puis choisissez **Vider la file** dans
**Progression globale** et confirmez. Cela retire les demandes en attente,
arrêtées ou en échec pour **tous les drones**. Les fichiers vérifiés et les
copies partielles restent sur le Mac. Les originaux restent sur les drones.

Pour reprendre plus tard les mêmes demandes, utilisez **Mettre en pause**.
Les transferts actifs se terminent. **Reprendre** relance la file.

[Collecte réseau, reprise et limites](docs/GCS-COLLECTION.md)

### En USB direct

Dans la section **USB direct** de la collecte :

1. Branchez le contrôleur PX4 désarmé avec un câble USB de données. Fermez sa
   connexion dans QGroundControl pour libérer le port serial.
2. Actualisez les ports, choisissez le port du contrôleur, puis **Lire les logs**.
3. Cochez les fichiers et cliquez sur **Ajouter à la file**.

La copie passe directement du contrôleur au Mac, sans la GCS ni son réseau.
Les originaux restent sur la carte SD. Le protocole utilisé est le téléchargement
de logs MAVLink ; le firmware doit l’exposer sur le port USB choisi.

Pour préparer plusieurs appareils avec un seul câble, mettez la file en pause,
branchez chaque appareil et ajoutez ses logs. Rebranchez ensuite un appareil,
lisez son inventaire et choisissez **Reprendre cet appareil**. Les demandes des
autres appareils restent en attente. Une coupure conserve la demande ; la reprise
USB recommence le fichier incomplet. Si la copie a été vérifiée et que
l’analyse était demandée, **Reprendre l’analyse** utilise cette copie sans
rebrancher le contrôleur. Le mode copie seule laisse le fichier disponible
sans déclencher d’analyse. Si la copie a disparu, sélectionnez une copie au même SHA ou reconnectez le contrôleur d’origine pour réparer le même job.

Le transfert est vérifié par identité de contrôleur, métadonnées, couverture des
octets, signature ULog et empreinte locale SHA-256. Les essais automatisés couvrent
les trames MAVLink 1/2, pertes et déconnexions sur un port serial simulé.
**Le débit et la compatibilité avec le firmware Aqua installé restent à confirmer
sur matériel réel.** L’USB supprime la dépendance au réseau ; il ne garantit pas
à lui seul un téléchargement plus rapide.

[Guide USB et dépannage](docs/USB-COLLECTION.md)

Une sauvegarde complète inclut les copies vérifiées de la file GCS et USB,
y compris celles qui attendent encore une analyse. La restauration garde les
files en pause et relie ces demandes aux fichiers vérifiés du ZIP.

## Explorer et partager

| Vue ou fonction | Ce qu’elle permet |
| --- | --- |
| Historique et clients | Retrouver un log, filtrer les appareils et organiser les analyses par client. |
| Fiches de log | Lire la synthèse, les messages, les notes et les courbes batterie, moteurs, GNSS et EKF. |
| Moteurs Aqua | Voir quel moteur a signalé une anomalie et retrouver ses messages. |
| Alertes | Filtrer les messages et consulter leur sens, les vérifications proposées, les limites et les sources. |
| Carte | Voir le nom attribué au drone, suivre les trajectoires et rechercher par lieu, coordonnées ou rayon. |
| Comparaison | Comparer le firmware et les paramètres de deux logs d’un même contrôleur. |
| Favoris | Enregistrer les filtres utilisés régulièrement. |
| Rapports | Exporter un HTML autonome, un JSON ou imprimer le rapport en PDF. |
| Conservation | Archiver les sources, sauvegarder et restaurer la bibliothèque, réassocier des fichiers déplacés. |

Pour nommer un Aqua, choisir **Identifier** dans **Collecte GCS** ou dans
**Drones** si le drone est hors ligne. La carte et l’historique reprennent ce nom
pour les anciens logs du même contrôleur dès que KataLog peut confirmer le lien.
Aucun réimport n’est nécessaire.

### Identifier un moteur Aqua

Dans **Historique**, ouvrir le log puis consulter **Synthèse → Moteurs**.
**Voir les messages** isole les observations du moteur choisi. **Références du log**
affiche les paramètres qui justifient chaque référence, même pour un moteur sans
alerte. Dans **Messages**, on peut aussi chercher une référence comme `E02`.

Sur un même nœud CAN 111, l’index 1 peut porter **E02**, **F02** ou **G02**.
KataLog consulte `UAVCAN1_M_ID` dans le fichier ouvert. Renommer le drone ne
change donc jamais la référence d’un moteur. Si les données manquent ou se
contredisent, la fiche indique **Référence moteur indéterminée** et conserve
les détails disponibles. Ouvrir une ancienne fiche avec sa source locale permet
de compléter les références.

Dans **Alertes**, chaque groupe affiche les références présentes dans la
sélection et le nombre de messages qui restent sans attribution lorsque
seule une partie a pu être identifiée. Ouvrir le groupe pour voir le détail
de chaque occurrence.

### Comparer les régimes moteur

1. Dans **Historique**, ouvrez un log, puis **Courbes → Mesures → Moteurs · tr/min**.
   Le mode avancé est facultatif. Vous pouvez aussi cliquer sur un moteur dans
   **Synthèse → Moteurs** ou ouvrir son régime à partir d’une alerte.
2. Cochez une à quatre voies de la même instance, même sans alerte. **Tous**
   réunit les voies disponibles dans cette limite. KataLog mémorise la sélection
   par log. Un raccourci ciblé ouvre en priorité le moteur demandé.
3. Survolez le graphique pour lire les valeurs ensemble. Cliquez pour fixer
   l’instant, utilisez **←** et **→** pour parcourir les relevés enregistrés, puis
   **Libérer** ou **Échap** pour reprendre le survol. **Séparées** conserve le temps et l’échelle
   verticale communs quand deux tracés se confondent.
4. Utilisez **Zoom** autour du curseur, saisissez les bornes en secondes ou
   revenez à **Tout le log**. Le choix des moteurs conserve la fenêtre et
   l’instant. Le tableau, la carte, les messages et les détails techniques
   complètent le graphique.

Exemple fictif avec deux moteurs de l’instance 2, puis ajout d’un troisième
au même instant.

| Temps relatif | J10 | J13 | J11 ajouté |
| --- | ---: | ---: | ---: |
| 12,250000 s | −120 tr/min | 0 tr/min | — |
| 12,500000 s | −80 tr/min | 45 tr/min | 60 tr/min |

**Lire les cartes.** Le grand nombre donne le régime à l’heure du curseur.
**Min** et **Max** indiquent les valeurs extrêmes enregistrées pour ce moteur
dans la fenêtre visible. **Échelle auto** arrondit les graduations autour de
zéro pour toutes les courbes. Par exemple, si les mesures vont de −835 à
+912 tr/min, l’axe affiche ±920 tr/min. Ces graduations ne donnent aucune
limite mécanique. Un régime négatif indique une rotation inverse selon la
[définition PX4](https://docs.px4.io/v1.16/en/msg_docs/EscReport.html).

Le zéro est une mesure. Le tiret signale une valeur indisponible. KataLog lit
`esc_status[instance].esc[i].esc_rpm` avec le signe d’origine, un facteur de 1
et l’horloge commune `esc_status.timestamp`. L’instance du topic et l’index
`i` de la voie sont indépendants. Le nombre de voies renseignées tient compte
de `esc_count`. Si l’identifiant UAVCAN, la fonction, le nœud et les indications
exploitables de `esc_mot_id` ne permettent pas une attribution sûre, la voie
reste consultable sous son numéro ESC avec le motif de l’incertitude.
Si une ancienne analyse hors ligne ne distingue pas les voies renseignées,
rétablissez l’accès au fichier ULog original puis rouvrez sa fiche. KataLog
vérifie les voies et conserve la révision précédente.

Pour une horloge régulière à 4 Hz, un relevé distant de plus de 187,5 ms ne
peut pas servir de lecture au curseur. La limite est de 75 % de la période
médiane, plafonnée à 2 s. Une voie inactive, un temps qui recule ou un saut
supérieur à 1,75 fois la période médiane (au plus 10 s) coupe le tracé.
Le curseur ne franchit pas ces coupures pour chercher une valeur.

Les repères **Alertes Torqeedo** affichent séparément l’heure du signalement
et celle du relevé réel le plus proche, s’il existe. Chaque occurrence binaire
`torqeedo_error` peut être rapprochée d’un seul message de même index, nœud
et code à 50 ms près. Les autres messages identifiés complètent la chronologie.
Une série de relevés ESC consécutifs en défaut et une demande de redémarrage
sont présentées à part. Elles ne prouvent ni une cause mécanique ni le succès
d’un redémarrage.

**Distinguer le tracé du relevé.** Les courbes partagent **2 048 points de
tracé au total**. La réduction privilégie les frontières et les extrema par
segment et signale les pertes. Le curseur utilise les relevés d’origine de
la fenêtre, à leur heure réelle, sans interpolation ni relecture du fichier
à chaque mouvement. Un point au curseur peut donc s’écarter du trait qui
relie deux points conservés. **Zoom** permet de voir le détail du passage.

Quand l’horloge est ambiguë ou que l’index du curseur dépasse 8 Mio,
KataLog indique **Curseur limité au tracé**. Réduisez la fenêtre pour
retrouver les mesures rapprochées. Une nouvelle fenêtre relit la source
vérifiée si elle n’est pas déjà en cache. **Exporter le relevé** conserve les
points du tracé, les instants des repères et la provenance en HTML autonome
et en JSON. L’index du curseur reste en mémoire et ne figure dans aucun export.
Gardez le fichier ULog pour consulter d’autres fenêtres hors cache.

### Comprendre les observations

Les thèmes clair, sombre et système sont disponibles. Le **mode avancé** donne
accès aux événements, paramètres, topics et mesures détaillées.

Les explications d’alertes distinguent les définitions documentées, les
interprétations et les codes encore inconnus. Une observation dans un log ne
suffit pas à établir une cause de panne. La couverture dépend des données
présentes et, pour les événements binaires, du dictionnaire exact du firmware.

[Guide complet](docs/README.md) · [Catalogue des alertes](research/alerts/README.md)

## Mettre à jour

Ouvrez **Réglages → Mises à jour → Rechercher une mise à jour**, puis choisissez
**Installer et redémarrer**. Terminez les imports, collectes et exports en cours.
Le flux signé tient compte de votre processeur et de votre version de macOS.
Le flux Intel reste sur la 0.9.0. Vous pouvez aussi remplacer
manuellement l’app avec le DMG correspondant à votre Mac.

[Conservation des données et mises à jour](docs/UPDATING.md)

## Données et confidentialité

La bibliothèque et ses classements sont stockés sur le Mac. KataLog lit les ULogs
sources sans les modifier et ne pilote pas les appareils. La collecte contacte
la GCS configurée, le drone choisi en mode direct ou le port USB indiqué.
Apple Maps et la recherche d’adresses
utilisent le réseau ; les mises à jour sont hébergées sur GitHub.

Un rapport peut contenir identifiants, positions GPS, chemins et notes. Le mode
partage retire les notes personnelles, mais n’anonymise pas toutes les autres
données. Vérifiez le périmètre et le contenu avant de transmettre un fichier.

Ce dépôt contient des fixtures synthétiques. Les logs, bibliothèques et captures
de flotte réels restent hors du dépôt public.

[Import et conservation](docs/IMPORT-CONTRACT.md) ·
[Diagnostic local](docs/DIAGNOSTICS.md)

## Développer

Prérequis : Mac Apple Silicon sous macOS 27.x, Xcode 27 avec Swift 6.4, Python 3.13 et Node.js 22 pour les tests
HTML. Swift Package Manager gère les dépendances Swift. Les dépendances Python
sont épinglées avec leurs hashes.

```sh
bash .paradev/setup.sh
source .venv/bin/activate
python tools/run-python-tests.py --summary reports/python-tests.json
python tools/run-swift-tests.py --summary reports/swift-tests.json
node --test Tests/test_report_interaction.cjs
```

Paradev exécute ce setup à la création du workspace. Aucun serveur de développement,
Docker ou service externe n’est nécessaire. Les builds de distribution sont
natifs à l’architecture de la machine qui les compile.

[Contribution et builds](CONTRIBUTING.md) ·
[Banc USB sans matériel](docs/USB-COLLECTION.md#banc-sans-matériel) ·
[Signature et distribution](docs/RELEASING.md)

## Licence

KataLog est distribué sous **GPL-3.0-only**, sans garantie.

[Licence](LICENSE) · [Licences des dépendances](docs/DEPENDENCIES-LICENSES.md)

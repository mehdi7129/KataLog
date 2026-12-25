# Mettre à jour KataLog

## Depuis la version 0.7.0

Ouvrez **Réglages → Mises à jour → Rechercher une mise à jour**, ou la commande
du menu de l’app. Lorsqu’une nouvelle version est proposée, choisissez de la
télécharger puis **Installer et redémarrer**. La bibliothèque, les identités et
le dossier de collecte sont conservés. Terminez ou arrêtez les opérations avant
l’installation ; KataLog attend si un import, une collecte ou un export est en cours.

Activez **Rechercher automatiquement les mises à jour** si vous souhaitez être
prévenu des nouvelles versions. Ce choix est conservé au redémarrage. L’app
ne télécharge ni n’installe silencieusement : vous gardez le choix du moment.

Les utilisateurs de **0.5.x et 0.6.x** installent directement la dernière
release une première fois par DMG : leurs builds n’activent pas le flux public.
Ensuite les mises à jour se font depuis l’app. KataLog Preview reste une app de
review indépendante.

## Passage à 0.11.0

La [0.11.0 (build 35)](https://github.com/mehdi7129/KataLog/releases/tag/v0.11.0) conserve la cible macOS 27.x sur Apple Silicon.
[Consulter les contrôles de cette version](RELEASE-0.11.0.md).
Les analyses et les choix de mesures existants restent disponibles. La
[comparaison moteur](../README.md#comparer-les-régimes-moteur) est accessible
dans **Historique → fiche du log → Courbes → Mesures → Moteurs · tr/min**.

Pour charger les régimes d’une ancienne analyse, rendez l’ULog d’origine
accessible puis rouvrez sa fiche. La vérification de la source et la lecture
des mesures se font à la demande. Le curseur fonctionne ensuite en mémoire
sur le passage chargé. Aucun réglage du drone ou du moteur ne change.

## Passage à 0.10.0

La version **0.10.0 (build 33)** cible exclusivement macOS 27.x sur Apple Silicon. Sparkle vérifie les bornes de version du système avant de proposer la mise à jour. Le DMG est réservé à cette même cible. La [0.9.0](https://github.com/mehdi7129/KataLog/releases/tag/v0.9.0) reste disponible pour macOS 15, macOS 26 et les Mac Intel.

Pour compléter les [références moteur](../README.md#identifier-un-moteur-aqua)
d’une analyse existante, ouvrez sa fiche avec le fichier source accessible.
KataLog contrôle le contenu du fichier avant de l’associer à l’analyse.
Les copies existantes gardent leur nom et leur emplacement.

Les imports collectés vérifient le SHA avant l’écriture en bibliothèque. Une
sauvegarde complète conserve les copies vérifiées GCS et USB qui attendent
l’analyse. Après restauration, la reprise des collectes reste explicite.

## Passage à 0.9.0

La version **0.9.0 (build 28)** ajoute la collecte USB MAVLink et les packages
natifs Intel, tout en conservant les fonctions de la 0.8.8. La sélection de logs
sur un autre appareil reste disponible pendant une collecte réseau.

Le parseur **1.4.1** et la projection SQLite **8** restent inchangés. Les analyses,
notes, favoris, clients, réglages et sources sont conservés. La nouvelle file USB
est incluse dans les sauvegardes et reprend uniquement sur demande.

Choisir le DMG **arm64** pour Apple Silicon, **x86_64** pour Intel. Chaque app
utilise un flux Sparkle propre à son architecture : le flux ARM historique reste
au même emplacement, le flux Intel est distinct. La première installation Intel
se fait par DMG. Aucune installation de Rosetta n’est nécessaire.

[Utiliser l’USB et connaître les limites des essais](USB-COLLECTION.md).

## Passage à 0.8.8

La version **0.8.8 (build 27)** simplifie les explications des messages et
précise le rôle des commandes de show et de LED. Les vérifications courtes
se déplient, puis les références techniques dans un second volet. Le catalogue
v3 distingue **209 définitions documentées**, **108 sens déduits** et **5 fiches
non résolues**. Les codes non décodés restent clairement identifiés.

Depuis la 0.8.7, le parseur **1.4.1** et la projection **8** sont inchangés.
Les nouvelles fiches s’appliquent aux messages déjà importés, sans réimport
ni migration. La bibliothèque, les notes, les favoris, les clients, les réglages
et les fichiers sources sont conservés. La [recette 0.8.8](RELEASE-0.8.8.md)
consigne les contrôles et leurs limites.

Télécharger la [dernière version stable](https://github.com/mehdi7129/KataLog/releases/latest)
ou rechercher une mise à jour depuis l’app. Le flux signé build **27** est
préparé depuis le build **26** ; après publication et vérification des archives,
son activation passe par la fusion du flux et le contrôle canonique servi.

## Passage à 0.8.7

La version **0.8.7 (build 26)** enrichit les explications des messages : sens,
contrôles, limites et sources, avec un niveau de preuve propre à chaque fiche.
Ces explications sont disponibles pour les messages déjà importés, sans réimport.

Le parseur passe de **1.4.0 à 1.4.1** pour renouveler les anciens détails et
appliquer la correction des dictionnaires d’événements compressés. À la prochaine
ouverture du détail, KataLog utilise la source locale accessible dont le SHA-256
correspond au log. Si la source est absente, l’ancien détail est conservé et
reste signalé comme ancien. Si la liste des événements était déjà ouverte,
utilisez **Actualiser** après avoir ouvert le détail du log. La projection
SQLite **8**, les analyses précédentes,
clients, notes, réglages et ULogs sont conservés ; aucun réimport global n’est lancé.

Le package signé et notarisé réussit ses neuf contrôles de distribution.
La [recette 0.8.7](RELEASE-0.8.7.md) consigne la consultation native des fiches,
les exports et les contrôles de conservation depuis 0.8.6. Le flux signé build
**26** est préparé depuis le build **25**. Son activation et son contrôle
canonique suivent la publication et la vérification des quatre archives.
Un cycle d’installation Sparkle en production reste distinct de ces contrôles.

## Passage à 0.8.6

La version **0.8.6 (build 25)** ajoute les filtres favoris, la comparaison de
deux logs du même contrôleur, les notes personnelles de logs et de drones, le
contrôle d’espace avant collecte et le suivi de la dernière sauvegarde vérifiée.
Les exports HTML et JSON décrivent les mêmes détails disponibles ou absents.
Un clic rapide sur la génération après un changement d’options ne réutilise
plus l’ancien aperçu : il doit correspondre à la configuration courante.
Voir les [parcours et limites](WORKFLOW-IMPROVEMENTS.md).

Depuis 0.8.5, le parseur **1.4.0** et la projection SQLite **8** sont inchangés.
Aucun réimport n’est requis. Les analyses, clients, attributions, identités,
dossiers et réglages sont conservés. Les notes ajoutent des champs facultatifs
aux annotations existantes ; elles restent locales et sont incluses dans les
sauvegardes et les exports privés, puis retirées des rapports partagés.

L’indication de dernière sauvegarde commence avec les sauvegardes ou
restaurations réalisées en 0.8.6. Une absence d’historique ne rend pas les
anciennes archives invalides. Le compteur mesure les nouveaux logs, sans
compter les modifications de notes/réglages ni vérifier la présence actuelle
du fichier de sauvegarde.

La [recette 0.8.6](RELEASE-0.8.6.md) consigne le package final et la
conservation des données depuis 0.8.5, vérifiée par remplacement manuel dans
une bibliothèque isolée. Ce contrôle ne constitue pas un cycle d’installation
Sparkle. L’activation du flux build **25** passe par la fusion de sa PR de
publication, après vérification des archives finales ; le flux effectivement
servi doit ensuite être contrôlé séparément.
Le [DMG 0.8.6](https://github.com/mehdi7129/KataLog/releases/download/v0.8.6/KataLog-0.8.6-macOS-arm64.dmg)
est disponible depuis le **14 octobre 2026** ; les quatre assets téléchargés
sans authentification correspondent aux fichiers qualifiés.

## Passage à 0.8.5

La version **0.8.5 (build 24)** conserve un clic sur **Connecter** effectué
pendant la fermeture de l’ancienne découverte GCS. Les clics répétés sont
regroupés ; Annuler, Arrêter, la fermeture et le changement d’hôte invalident
la demande. La terminaison, la restauration et la réinitialisation attendent
la fin de cette découverte.

Elle reprend les améliorations de 0.8.4 : accès à un log précis, progression
et débit par trajet, 1 à 4 drones simultanés et choix du nombre de tentatives.
Le réglage par défaut reste 2 drones et des réessais réseau sans limite ; un
seul fichier est transféré à la fois par drone. Pause et Arrêter restent disponibles.

Le parseur **1.4.0** et la projection SQLite **8** restent inchangés depuis
0.8.3/0.8.4. Aucun réimport ni nouvelle migration n’est nécessaire. Bibliothèque,
analyses, clients, attributions, identités, dossiers et réglages sont conservés.

La reprise GCS → Mac exige un ETag fort et un support HTTP Range cohérent.
Une copie Drone → GCS peut encore repartir du début. Après fermeture de l’app,
relancez les inventaires incomplets avec **Tout collecter**. Le maintien éveillé
n’empêche ni la fermeture du capot ni la mise en veille explicite.

La [recette 0.8.5](RELEASE-0.8.5.md) consigne la qualification et ses limites.
Le [DMG 0.8.5](https://github.com/mehdi7129/KataLog/releases/download/v0.8.5/KataLog-0.8.5-macOS-arm64.dmg)
est disponible ; les quatre assets de la release ont été vérifiés en accès
anonyme. Son flux stable proposait le build **24**, préparé depuis le build
**22**. Avant la préparation de 0.8.6, le build 24 effectivement servi a été
revérifié sans authentification. Les preuves historiques restent dans sa recette.

## Release 0.8.4 conservée

La [release 0.8.4](https://github.com/mehdi7129/KataLog/releases/tag/v0.8.4),
build **23**, est publique. Son tag et ses quatre assets restent immuables.
Ce build n’a jamais été activé dans le flux stable. Les preuves propres à cette
version restent dans [sa recette historique](RELEASE-0.8.4.md) ; elles ne
qualifient pas les nouvelles archives 0.8.5.

## Passage à 0.8.3

La version **0.8.3 (build 22)** apporte des corrections de fiabilité et de
réactivité sans modifier les fonctions ni les parcours. Elle conserve le
parseur **1.4.0** et la projection SQLite **8** ; depuis 0.8.2, aucun réimport,
nouveau téléchargement GCS ni nouvelle migration n’est nécessaire. Les données,
attributions, identités, dossiers et réglages restent conservés.

La [recette 0.8.3](RELEASE-0.8.3.md) consigne la qualification du package et ses
limites. Le [DMG 0.8.3](https://github.com/mehdi7129/KataLog/releases/download/v0.8.3/KataLog-0.8.3-macOS-arm64.dmg)
est disponible. Lors de la publication de 0.8.3, le XML stable versionné
proposait le build 22 ; ses signatures et celles du ZIP public ont été
vérifiées localement avec l’outil officiel Sparkle. Le flux était resté sur
ce build pendant la préparation du build 24.

## Passage à 0.8.2

Le correctif **0.8.2 (build 21)** rétablit la consultation de l’historique lorsque
les informations sur les sources rendent une page trop volumineuse. Il permet
également de charger et de réessayer la lecture des clients indépendamment de
l’historique. La qualification de l’app est consignée dans
[RELEASE-0.8.2.md](RELEASE-0.8.2.md). La version est distribuée par DMG et par le
flux stable signé depuis le **7 octobre 2026**. Depuis 0.7.0, elle peut être
installée avec **Réglages → Mises à jour → Rechercher une mise à jour**.

Depuis 0.8.1, le parseur et la projection SQLite restent inchangés. Les analyses,
clients, attributions, identités et réglages sont conservés. Aucun réimport,
nouveau téléchargement GCS ni réinitialisation n’est nécessaire pour appliquer
ce correctif. La préparation d’un index ou une restauration attend désormais
l’arrêt de la lecture des clients avant de remplacer ou modifier la bibliothèque.

## Changements introduits en 0.8.1

Les changements de **0.8.1 (build 20)** sont inclus lors d’une mise à jour directe
vers 0.8.8. Le [suivi de qualification 0.8.1](RELEASE-0.8.1.md) conserve les
résultats de la Preview approuvée et des contrôles de ce package stable.

La bibliothèque stable, les identités, les clients, les réglages et les dossiers
choisis sont conservés. La projection SQLite passe de 7 à 8, avec conservation
des résumés canoniques et sauvegarde de migration. Les anciennes analyses restent
consultables ; une réanalyse reste explicite et aucun nouveau téléchargement GCS
n’est requis. La bibliothèque de KataLog Preview reste indépendante et n’est pas
transférée automatiquement à KataLog stable.

La carte peut désormais représenter tous les logs géolocalisés du périmètre,
y compris ceux qui dépassaient l’ancienne limite d’affichage de 80 logs.

## Passage depuis une version antérieure à 0.8.0

Les changements introduits en 0.8.0 sont également inclus lors d’une mise à jour
directe vers 0.8.8. La [recette 0.8.0](RELEASE-0.8.0.md) conserve les résultats
de cette release.

La mise à jour conserve la bibliothèque stable, les identifications et les dossiers
choisis. Les logs existants apparaissent dans **Sans client** : ils ne sont pas
attribués automatiquement à une organisation. Créez vos clients dans le sélecteur
**Tous les clients**, puis attribuez les logs voulus en lot. Un log déjà connu
conserve son attribution lors d’un réimport ou d’une nouvelle collecte.

La première recherche géographique peut lire les sources accessibles pour mettre
en cache les trajectoires complètes. Les trajectoires non vérifiables sont
signalées ; elles ne sont pas assimilées à des logs hors de la zone recherchée.
Aucun nouveau téléchargement GCS n’est nécessaire pour cette migration.

Le vidage de bibliothèque et la réinitialisation sont des actions séparées,
confirmées dans les réglages ; une mise à jour ne les déclenche pas. Elles
conservent les fichiers `.ulg`. Voir [les effets précis](CLIENTS-BENTO.md#nettoyage).

## Installation manuelle

Téléchargez le nouveau DMG depuis la page Releases officielle, ouvrez-le, puis
glissez **KataLog.app** dans **Applications** et acceptez le remplacement de
l’ancienne app. Fermez KataLog avant ce remplacement. La bibliothèque, les
numéros de drones, les profils clients, les filtres et le dossier de collecte restent dans
Application Support et ne sont pas contenus dans l’app.

Les versions **0.5.x et 0.6.x** utilisent cette procédure. Leurs flux de mise
à jour étaient désactivés ; elles n’imposent pas d’installer les versions
intermédiaires une par une.

### Package de review indépendant

**KataLog Preview.app** s’installe à côté de KataLog. Les nouvelles Previews
utilisent un dossier `KataLogPreview-VERSION` distinct sous Application Support ;
les anciennes variantes gardent leur dossier dédié. La bibliothèque de la Preview
n’est pas transférée automatiquement à la version stable. Glisser cette Preview
dans Applications ne met pas à jour KataLog. Son flux de mise à jour est désactivé.

## Intégration présente dans les sources

Sparkle **2.10.0** est épinglé dans SwiftPM et XcodeGen. Le pipeline embarque le
framework, son updater et ses services XPC, puis signe les composants imbriqués
avant l’app. Les nouvelles versions de KataLog sont qualifiées sur **macOS 27.x** et **Apple Silicon**.

Les builds sont configurés avec le canal **disabled** par défaut : aucun flux ni
clé ne sont embarqués et aucune recherche distante n’est démarrée. Le service
présente alors la procédure manuelle. L’intégration locale ne signifie pas
qu’un flux public est disponible ni qu’une mise à jour réelle a été publiée.

Un build activé exige un flux HTTPS et sa clé publique Ed25519. Le flux et
l’archive doivent être signés. La signature est vérifiée avant extraction ;
l’expiration permettant un repli vers un flux non signé est désactivée. Les recherches automatiques sont désactivées par défaut et activables par
l’utilisateur depuis les réglages. L’installation automatique, le profil
système et le JavaScript des notes de version restent désactivés.

La recherche et l’installation sont refusées pendant les imports, collectes,
exports ou opérations de stockage. Si le redémarrage devient nécessaire alors
qu’une opération a commencé, Sparkle attend que l’app soit disponible. La
configuration du canal ne se change pas pendant l’utilisation.

## Préparer un flux local

Les commandes suivantes préparent des fichiers locaux ; elles ne publient
rien. Utilisez les outils du SDK officiel Sparkle 2.10.0 résolu par SwiftPM.
Gardez les clés privées dans le Keychain ou dans un fichier extérieur au dépôt
et au dossier de préparation. Seule la clé publique entre dans Info.plist.

Les deux canaux utilisent des comptes de signature distincts :

- `katalog-sparkle-staging` pour les essais ;
- `katalog-sparkle-stable` pour les versions publiques.

Un flux stable contient des versions sans tag de canal. Le flux de staging
utilise le tag `staging`, accepté uniquement par les builds de staging. Des URLs
séparées sont nécessaires pour les deux canaux. Le flux stable KataLog est servi
par [GitHub Raw pour ARM](https://raw.githubusercontent.com/mehdi7129/KataLog/main/updates/stable/appcast.xml).
Le [flux Intel historique](https://raw.githubusercontent.com/mehdi7129/KataLog/main/updates/stable-intel/appcast.xml)
reste sur la version 0.9.0. Un éventuel flux de staging doit être créé et vérifié
séparément avant activation.

### Configurer un build de staging

```bash
KATALOG_VERSION=0.11.0 KATALOG_BUILD_NUMBER=35 \
KATALOG_UPDATE_CHANNEL=staging \
KATALOG_UPDATE_FEED_URL=https://updates.example.org/updates/staging/appcast.xml \
KATALOG_UPDATE_PUBLIC_KEY='<cle-publique-base64>' \
bash tools/build-app.sh
```

`updates.example.org` est un exemple, pas un serveur KataLog. Fournissez un vrai
endpoint et une clé validée avant de construire un build activé.

### Préparer un brouillon avec une archive ZIP existante

```bash
python3 tools/update-feed.py prepare \
  --archive dist/KataLog-0.11.0-macOS-arm64.zip \
  --archive-url https://updates.example.org/KataLog-0.11.0-macOS-arm64.zip \
  --output /private/tmp/katalog-update-draft \
  --release-notes /private/tmp/katalog-release-notes.txt \
  --channel staging --architecture arm64 --previous-build 33 --draft
```

Le brouillon est nommé `appcast.draft.xml` et reste non signé. Pour préparer un
flux signé, retirez `--draft` et ajoutez `--sign-update` avec le chemin de l’outil
officiel. `--previous-build` est obligatoire pour un flux signé ; utilisez `0`
uniquement pour son premier build. Le compte Keychain correspondant au canal doit déjà exister ; l’outil
de préparation ne crée aucune clé. L’archive activée doit embarquer sa clé
publique et le même canal. Une seed exportée par Sparkle peut être fournie avec
`--ed-key-file` ; sa clé publique est vérifiée avant signature.

Adapter `--previous-build` au dernier build vérifié du canal réellement utilisé.
Sur le canal stable Apple Silicon, la 0.11.0 succède à la 0.10.0 (**33 → 35**).
Le build 34 était réservé aux essais locaux. Le flux stable précédent
est passé de la 0.9.0 à la 0.10.0 (**28 → 33**).
La transition historique de 0.8.5 était **22 → 24** :
le build 23 de 0.8.4 n’a pas été servi. L’exemple de staging ne prouve pas
l’existence d’un serveur de staging ni une mise à jour installée.

La préparation refuse les builds qui n’augmentent pas par rapport à
`--previous-build`, une URL qui ne porte pas le nom exact du ZIP, les clés qui
ne correspondent pas, une configuration de sécurité affaiblie et un dossier de
sortie contenant déjà un flux. Les notes sont intégrées au feed signé et les
chemins personnels évidents sont refusés. Le manifeste local conserve la
version, le SHA-256, les octets et `uploaded: false`, sans chemin de clé privée.

## Vérifications avant publication

La signature EdDSA du feed ne remplace pas Developer ID ni la notarisation.
Le DMG et le ZIP doivent provenir du **même bundle final signé et notarisé**.
Le pipeline public reste soumis aux contrôles de
[publication](PUBLICATION.md) et de [distribution](RELEASING.md#qualifier-les-fichiers-finaux).

KataLog est sous **GPL-3.0-only**. Chaque release binaire doit proposer son
code source correspondant, identifié par le tag exact, avec l’archive de
sources, les scripts et instructions de build et les notices des dépendances.
Les clés privées, credentials et données utilisateurs restent hors des archives
de sources. Voir [les licences de distribution](DEPENDENCIES-LICENSES.md).

La CI utilise uniquement des runners GitHub standard, gratuits lorsque le dépôt
est public. Tant qu’il reste privé, ses jobs sont ignorés, même sur lancement
manuel ; les tests et builds locaux restent disponibles. Publier le dépôt ne
publie pas une release, un appcast ou une mise à jour de l’app.

Avant activation publique, qualifier un cycle staging complet : proposition de
version, refus d’une mauvaise signature de feed et d’archive, téléchargement
interrompu, refus d’un downgrade, attente pendant une collecte, installation et
relancement avec bibliothèque et dossier de collecte conservés. Répéter le
cycle sur deux instances natives Apple Silicon distinctes sous macOS 27.x. Les tests
unitaires et les signatures locales
constituent des preuves logicielles ; ils ne remplacent pas cette recette
d’installation.

Pour la 0.7.0, le [banc d’installation SDK](https://github.com/mehdi7129/KataLog/actions/runs/36877469286)
a réussi ses cinq recettes sur macOS 15 et 27 : installation et relancement,
flux et archive modifiés, téléchargement interrompu et archive absente.
Il utilise des apps jetables, une clé de test éphémère et un flux loopback signé.
Les fichiers de la bibliothèque et du dossier de collecte synthétiques sont conservés.
Les archives publiques et leur flux HTTPS sont contrôlés séparément par SHA-256
et avec l’outil de vérification officiel Sparkle.

Pour la 0.8.3, le [banc SDK du candidat](https://github.com/mehdi7129/KataLog/actions/runs/37923450954)
réussit à nouveau ces cinq recettes sur macOS 15.7.9 et 27.0.1 : remplacement et
relancement, feed modifié, archive modifiée, téléchargement interrompu et asset
absent. Les six fichiers synthétiques restent inchangés dans chaque essai.
Ce banc utilise des apps ad hoc jetables et une clé éphémère sur HTTP loopback ;
il ne remplace pas un cycle réel 0.8.2 → 0.8.3 dans KataLog. Les cas de payload
altéré constatent une erreur SDK et l’absence d’installation, sans asserter un
code d’erreur de signature précis. Les JSON sont conservés dans les logs du run ;
ce workflow ne téléverse pas d’artifacts séparés.

Sources : [Sparkle 2.10.0](https://github.com/sparkle-project/Sparkle/releases/tag/2.10.0),
[sécurité et configuration](https://sparkle-project.org/documentation/customization/),
[publication des mises à jour](https://sparkle-project.org/documentation/publishing/).

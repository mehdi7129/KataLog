# Distribution macOS hors App Store

La [version 0.11.0, build 35](https://github.com/mehdi7129/KataLog/releases/tag/v0.11.0) a été publiée le **25 décembre 2026**
pour **macOS 27.x sur Apple Silicon (arm64)**. Le moteur Python est embarqué.
La [recette de distribution](RELEASE-0.11.0.md#archives-publiées) relie le tag,
les archives et les attestations GitHub. Le flux Sparkle des Mac Apple Silicon
est `updates/stable/appcast.xml`. Le flux Intel conserve le build 28.
La [recette 0.10.0](RELEASE-0.10.0.md) décrit le build 33, son prédécesseur sur ARM.

La version **0.9.0, build 28** est publiée le **14 novembre 2026**, après
**0.8.8, build 27**. Sa [recette](RELEASE-0.9.0.md) consigne les binaires natifs
signés et notarisés, les six téléchargements publics vérifiés et les limites
mesurées. Le contrôle des feeds canoniques après fusion de leur activation est
consigné dans les [notes de release](https://github.com/mehdi7129/KataLog/releases/tag/v0.9.0).

Pour une prochaine livraison, revérifier le dernier build public avant de choisir
la version et les transitions de feed. Les tags et assets publiés restent immuables.
La [recette 0.8.8](RELEASE-0.8.8.md) conserve uniquement ses résultats historiques.

## Préparer le candidat

1. Fixer version/build dans `tools/build-app.sh`, `tools/package-smoke.sh` et
   `project.yml`, puis exécuter `xcodegen generate`.
2. Exécuter les suites Swift, Python et Node décrites dans [CONTRIBUTING](../CONTRIBUTING.md).
   Le corpus privé est facultatif et reste hors dépôt ; son absence est signalée.
3. Contrôler `tools/check-publication.py --include-untracked`, le diff, l’historique,
   les auteurs et les assets. Aucun log réel, identifiant de flotte, secret ou chemin
   personnel ne doit être ajouté aux sources ou aux rapports publics.
4. Qualifier le commit exact sur deux instances Apple Silicon distinctes sous macOS 27.x. Conserver les
   rapports, l’architecture effective, la version de macOS et les SHA des archives.
   Une compilation croisée ou une inspection des en-têtes ne qualifie pas le runtime.

Le [plan et sa double vérification](PLAN-USB-INTEL-RELEASE.md) décrivent les décisions
USB/Intel. Le [banc USB](USB-COLLECTION.md#banc-sans-matériel) ne contacte aucun matériel.

### Mesurer la capacité avec le moteur de distribution

[Le workflow de capacité](../.github/workflows/capacity.yml) prépare le même
CPython et les mêmes dépendances que le bundle via `tools/build-engine.sh`.
Le test SQL s’exécute avec le Python de cet environnement. Il mesure les
requêtes sur la bibliothèque synthétique, sans inclure le lancement de la
partie graphique ni le temps de construction du moteur.

Pour comparer deux mesures, conserver les rapports `engine-runtime.json`
(versions et empreintes du moteur), `context.json` (machine et interpréteur)
et `library.json` (version SQLite, mémoire, identités et durées).
Le manifeste du moteur peut être comparé à celui de l’app dans
`Contents/Helpers/KataLogEngine.app/Contents/Resources/runtime-manifest.json`.
Conserver aussi les échecs et indiquer l’environnement de chaque résultat.

## Construire nativement

Sur un Mac Apple Silicon.

```sh
KATALOG_ARCH="$(uname -m)" bash tools/build-app.sh
```

Le script refuse une architecture différente de celle du processus natif et une
exécution sous Rosetta. Il compile Swift et le moteur Python pour cette architecture.
CPython portable, wheels et outils PyInstaller sont épinglés avec SHA-256 ; les
caches et builds s’effectuent hors du Bureau, dans `/private/tmp` par défaut.
Aucun Python global n’est modifié. `KATALOG_ENGINE_BUILD_DIR`, `KATALOG_BUILD_DIR`
et `KATALOG_DIST_DIR` permettent de choisir des dossiers séparés.

Le helper est dans `Contents/Helpers/KataLogEngine.app`, ses composants natifs dans
Frameworks et ses données dans Resources. Les versions, architecture, licences et
hashes des sources sont embarqués. Un `KATALOG_ENGINE_PATH` préconstruit doit
correspondre exactement aux sources, dépendances et architecture attendues.

Les sorties sont `KataLog-VERSION-macOS-ARCH.zip` et `LOCAL-APP-PATH.txt` dans le
dossier de distribution. Les exécutables propres à KataLog et le helper sont natifs
à l’architecture ; le framework Sparkle peut être universel. Le vérificateur inspecte
chaque Mach-O, ses dépendances, son minimum macOS et sa cohérence avec le manifeste.
Les anciennes sorties locales sont conservées dans des dossiers `previous-build.*`.

Par défaut, l’app est signée ad hoc avec les updates désactivées. Une candidate
stable exige avant signature :

```sh
KATALOG_UPDATE_CHANNEL=stable \
KATALOG_UPDATE_FEED_URL=URL_DU_FLUX_DE_L_ARCHITECTURE \
KATALOG_UPDATE_PUBLIC_KEY="$(cat updates/stable/public-key.txt)" \
KATALOG_SIGN_IDENTITY='Developer ID Application: NOM (TEAMID)' \
  bash tools/build-app.sh
```

La clé privée reste dans le Trousseau local. Une CI de build n’en a pas besoin.
Les workflows peuvent produire une archive ad hoc avec les métadonnées stables ;
cette archive est récupérée et signée localement après contrôle de son SHA et de
son commit. Signer une copie de travail sur le Mac de distribution.

```sh
python3 tools/sign-bundle.py --app /chemin/KataLog.app \
  --identity 'Developer ID Application: NOM (TEAMID)'
```


## Notariser l’app et le DMG

Vérifier le certificat Developer ID et un profil `notarytool` déjà validé dans le
Trousseau. S’il manque, son titulaire crée le profil localement avec
`xcrun notarytool store-credentials NOM_DU_PROFIL`, sans saisir les secrets dans une
conversation, un script ou un workflow. Ne pas soumettre tant que le profil échoue.

1. Archiver l’app signée avec `ditto -c -k --norsrc --keepParent`, puis soumettre le
   ZIP avec `xcrun notarytool submit ARCHIVE --keychain-profile PROFIL --wait`.
   Conserver son SHA-256, sa longueur, la réponse Apple et le journal du même UUID.
2. Exiger **Accepted**. Agrafer les tickets au helper puis à l’app avec `xcrun stapler staple`.
   Vérifier les tickets, `codesign --verify --deep --strict` et Gatekeeper.
3. Recréer le ZIP final après stapling. Aucune signature Sparkle ni checksum final
   ne doit précéder cette opération.
4. Créer le DMG à partir de cette même app :

```sh
KATALOG_APP_PATH=/chemin/KataLog.app \
KATALOG_DMG_PYTHON=python3.13 \
KATALOG_SIGN_IDENTITY='Developer ID Application: NOM (TEAMID)' \
KATALOG_NOTARY_PROFILE=NOM_DU_PROFIL \
  bash tools/build-dmg.sh
```

Le DMG porte automatiquement le suffixe de l’architecture de l’app. Ses outils
Python sont installés avec hashes dans un venv temporaire. Le script construit
sur un volume local, vérifie la copie montée, signe, notarise, agrafe et valide
l’image avant de copier ses octets vers la destination. Le reçu conserve les octets et le SHA-256
soumis à Apple puis ceux de l’image agrafée. Pour une image Developer ID, le
helper sera exécuté après contrôle de provenance et des tickets dans le smoke final. Un DMG existant n’est
jamais remplacé. `KATALOG_DMG_PATH` permet un autre chemin.

Aucun attribut FinderInfo n’est ajouté au bundle signé. Cet attribut peut invalider
la signature stricte.

## Qualifier les fichiers finaux

Sur un Mac Apple Silicon.

```sh
python3 tools/verify-distribution.py --app /chemin/KataLog.app \
  --dmg dist/KataLog-VERSION-macOS-ARCH.dmg \
  --report reports/verification-distribution-ARCH.json --require-notarized

python3 tools/verify-usb-runtime.py --app /chemin/KataLog.app \
  --bench-python /chemin/venv/bin/python3 \
  --report reports/verification-usb-ARCH.json
```

Le premier contrôle vérifie signatures, tickets, symlinks, metadata, licences,
Mach-O et contenu des archives Python, puis exécute le moteur avec HOME isolé et
sans Python externe : import, cache et collecte GCS localhost. Le second teste le
helper réellement embarqué sur un pseudo-terminal : MAVLink 1/2, blocs perdus,
SHA exact, cache, mauvais UID, appareil armé, SIGTERM et libération du port.

`--skip-runtime` du vérificateur est réservé à une inspection depuis l’autre
architecture. Le résultat `inspection-passed` n’est pas une qualification native.
Les workflows conservent la preuve de l’exécution native finale séparément.

Le workflow de build sur `main` atteste le ZIP ad hoc et le manifeste de contenu
Apple Silicon. Récupérer l’archive et le fichier `KataLog-build-content.json` du
job de packaging macOS 27 au même commit. Contrôler leur attestation avant la
signature locale. Garder la clé Developer ID et le profil Apple dans le Trousseau.

Ajouter le manifeste original au draft avec les ZIP et DMG finaux. La qualification
`verify-signed` vérifie son attestation depuis le commit exact de `main` et lie
son empreinte aux deux archives sélectionnées. Elle compare les deux bundles au
manifeste avant exécution. Le calcul conserve les octets Mach-O jusqu’au début
de la signature embarquée et exclut son enveloppe, sa réservation en mémoire
dans `__LINKEDIT` et les tickets Apple. Il vérifie les bornes, le segment en
lecture seule et la disposition de chaque tranche universelle. Le résultat ne
dépend pas de la manière dont la version locale de `codesign` retire la signature.

Le téléchargement du draft est isolé dans un job dédié. Les tests exécutent les
binaires sur deux instances Apple Silicon distinctes sous macOS 27.x avec `permissions: {}`. Après réussite
des deux smokes, un job sans exécution des binaires atteste les ZIP et DMG finaux
avec le prédicat de promotion `signed-distribution/v1`. Il conserve le lien avec
l’attestation du build et les deux reçus natifs. Chaque résumé contient la
version de macOS mesurée sur le runner, son architecture, son UUID de session
de démarrage, une empreinte d’instance issue de son UUID matériel ou virtuel
et propre au run, le commit et la tentative. Le contrôle de promotion
recalcule les tailles et les SHA des deux conteneurs et exige les reçus
de deux instances distinctes arm64 sous macOS 27.x pour ces octets. Archiver le prédicat signé,
les fichiers `summary.json` et `native-host.json` au-delà de la rétention CI.

Avant activation, vérifier l’attestation de promotion des deux téléchargements
avec le dépôt, le workflow, le commit qualifié et le type de prédicat exacts.

```sh
for fichier in "$ZIP_FINAL" "$DMG_FINAL"; do
  gh attestation verify "$fichier" --repo mehdi7129/KataLog \
    --signer-workflow mehdi7129/KataLog/.github/workflows/ci.yml \
    --signer-digest "$COMMIT_QUALIFIE" --source-digest "$COMMIT_QUALIFIE" \
    --source-ref refs/heads/main --deny-self-hosted-runners \
    --predicate-type https://github.com/mehdi7129/KataLog/attestations/signed-distribution/v1 \
    --format json > "$fichier.promotion.json" || exit 1
done
```

### Vérifier les deux instances macOS

Les deux jobs [`xcode-27`](https://github.blog/changelog/2026-10-15-xcode-27-runner-image-generally-available/)
vérifient l’architecture native, l’absence de Rosetta et la version du système.
Chaque [runner hébergé par GitHub](https://docs.github.com/en/actions/concepts/runners/github-hosted-runners)
exécute ce test dans une machine virtuelle. Le job Linux d’attestation consulte
l’[API des jobs GitHub](https://docs.github.com/en/rest/actions/workflow-jobs)
pour la tentative exacte. Les deux jobs doivent avoir réussi sur `main` au
commit attendu, avec des identifiants de runner et de session de démarrage distincts.

Deux machines virtuelles peuvent présenter la même empreinte de
`IOPlatformUUID`. Dans ce cas, les intervalles des deux **étapes de test
natives** doivent se chevaucher strictement. Un redémarrage successif sur
la même machine ne satisfait pas ce contrôle. Les identifiants de jobs, de
runners et les heures UTC des étapes figurent dans `hostedAssignments` du
prédicat signé. Les deux jobs macOS gardent `permissions: {}`.

Pour rejouer la vérification, télécharger les reçus et conserver la réponse
GitHub à côté des archives de validation. Passer ce JSON à
`tools/qualify-promotion.py` avec `--github-jobs`.

```sh
gh api "repos/mehdi7129/KataLog/actions/runs/$RUN_ID/attempts/$ATTEMPT/jobs?per_page=100" > hosted-jobs.json
```

Si une des deux machines manque ou si les contrôles doivent être rejoués,
relancer les deux tests ensemble. Les reçus de tentatives différentes ne
peuvent pas être combinés.

Vérifier le fichier XML définitif avec `python3 tools/update-feed.py verify-platform --feed "$FEED_LOCAL" --build 35`. L’entrée du build 35 doit fixer `hardwareRequirements=arm64`, `minimumSystemVersion=27.0` et `maximumSystemVersion=28a0`. Le comparateur de Sparkle 2.10.0 classe cette borne juste avant la version numérique 28 et au-dessus des versions numériques 27.x. Une modification de l’XML impose de signer et vérifier à nouveau le flux.

Essayer la mise à jour Sparkle réelle depuis des copies arm64 des versions
0.9.0 (build 28) et 0.10.0 (build 33), avec des bibliothèques synthétiques isolées. Servir le feed
signé de recette et le ZIP exact de promotion. Consigner le SHA du ZIP reçu,
le build après relance, les jobs, clients, annotations et SHA des ULogs relus.

Copier également l’app depuis le DMG, éjecter celui-ci et tester l’interface avec
une bibliothèque synthétique isolée. Vérifier collecte, ajout de plusieurs appareils,
import et conservation après redémarrage. Ne jamais prendre la bibliothèque réelle
comme fixture. Un essai CI sur pseudo-terminal couvre le protocole USB simulé.

## Publier puis activer les mises à jour

Committer les sources et docs qualifiées. Créer un tag annoté correspondant à cet
arbre exact ; une fusion peut changer le SHA du commit, mais pas son arbre qualifié.
Publier le DMG arm64, le ZIP arm64, le manifeste de build, les sources
correspondantes et `SHA256SUMS`.
Calculer les hashes après tous les staplings. Vérifier les téléchargements publics,
leurs signatures et la concordance des sources avec le tag. Ne remplacer aucun asset.

Le flux `updates/stable/appcast.xml` sert les nouvelles mises à jour Apple Silicon.
Le flux Intel historique reste associé à la 0.9.0.

Préparer et signer le ZIP et le flux avec `tools/update-feed.py prepare`, en
indiquant `--architecture arm64`, l’URL immuable et le build servi auparavant.
Utiliser l’outil officiel `sign_update` et la clé du Trousseau ; ne pas exporter de clé
privée dans le dépôt. Publier les feeds uniquement après vérification des assets.

Après fusion, télécharger chaque flux canonique sans authentification et vérifier
ses octets, sa signature, son build, sa clé publique et son enclosure. La signature
d’un fichier local ne prouve pas que GitHub sert ce fichier. Conserver les archives
encore référencées et consigner les résultats dans la recette de release.

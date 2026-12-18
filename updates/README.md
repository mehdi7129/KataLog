# Mises à jour de KataLog

La [version **0.10.0 (build 33)**](../docs/RELEASE-0.10.0.md) cible les Mac **Apple Silicon** sous **macOS 27.x exclusivement**. Le moteur Python est embarqué.

Sur Apple Silicon, ouvrez **Réglages → Mises à jour → Rechercher une mise à jour**
ou téléchargez le DMG `arm64` de la
[dernière release](https://github.com/mehdi7129/KataLog/releases/latest).
Une version antérieure à 0.7.0 se met à jour avec le DMG. La Preview possède
une bibliothèque indépendante et son updater est désactivé.

## Flux stable Apple Silicon

Le [flux canonique](https://raw.githubusercontent.com/mehdi7129/KataLog/main/updates/stable/appcast.xml)
correspond à [stable/appcast.xml](stable/appcast.xml). Il utilise la
[clé publique Ed25519](stable/public-key.txt) embarquée dans l’app et requiert
`arm64`. Sparkle télécharge le ZIP signé. Le DMG sert à l’installation manuelle.

La [release 0.9.0](https://github.com/mehdi7129/KataLog/releases/tag/v0.9.0)
reste la dernière version pour Intel. Son [flux historique](stable-intel/appcast.xml)
et ses assets restent disponibles. La [recette 0.9.0](../docs/RELEASE-0.9.0.md)
consigne les résultats et les limites de cette version.

## Préparer et activer le flux

Suivre la [procédure de release](../docs/RELEASING.md) et les
[contrôles de l’updater](../docs/UPDATING.md#vérifications-avant-publication).
La préparation utilise les outils officiels de Sparkle 2.10.0 et le compte
`katalog-sparkle-stable` du Trousseau. La clé privée y reste stockée.

1. Publier les assets qualifiés, puis comparer leurs tailles et SHA-256 après
   téléchargement sans authentification.
2. Relever le numéro de build du flux canonique. Préparer le nouveau flux avec
   `tools/update-feed.py prepare --architecture arm64 --previous-build NUMÉRO`
   à partir du ZIP public. Vérifier la version, le build, les deux bornes de macOS,
   l’URL, la taille et la clé embarquée.
3. Vérifier le XML et son ZIP avec `sign_update --account katalog-sparkle-stable --verify`.
   Pour le ZIP, fournir la valeur `edSignature` de son enclosure. Conserver les
   empreintes des fichiers vérifiés.
4. Fusionner le XML signé sans le reformater. Télécharger le flux canonique
   sans authentification, comparer ses octets et revérifier sa signature et
   celle du ZIP public qu’il désigne.

La régénération du XML exige une nouvelle vérification du flux effectivement
servi. Les archives et tags déjà publiés restent immuables.

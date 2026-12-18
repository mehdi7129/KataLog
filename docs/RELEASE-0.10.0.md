# KataLog 0.10.0 · build 33

**Compatibilité** — macOS 27.x sur Apple Silicon. Le moteur d’analyse est
inclus. Les Mac Intel et les Mac sous macOS 15 ou 26 peuvent télécharger
[la version 0.9.0](https://github.com/mehdi7129/KataLog/releases/tag/v0.9.0).

[Versions publiées](https://github.com/mehdi7129/KataLog/releases) ·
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

Ces exemples supposent que l’index et le nœud sont reliés sans ambiguïté.
KataLog vérifie les indices ESC, les fonctions et les relevés du fichier
avant d’utiliser son paramètre `UAVCAN0_M_ID` à `UAVCAN3_M_ID`. L’alias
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

Sur macOS 27.x, les suites locales du build 33 ont réussi avec 570 tests Swift,
753 tests Python, corpus privé compris, et 19 tests JavaScript. Les vérifications
d’interface couvrent plusieurs moteurs dans un vol, le même nœud dans plusieurs
vols, les paramètres absents, dupliqués ou contradictoires et le filtrage
des messages. Les données réelles restent hors du dépôt.

La [procédure de distribution](RELEASING.md) décrit les vérifications du
package, du manifeste, des téléchargements et du flux de mise à jour. Le banc
USB utilise un pseudo-terminal. Il ne mesure ni le débit ni la compatibilité
d’un contrôleur physique.

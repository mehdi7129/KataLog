# Identifier les drones

## Numérotation locale

Depuis 0.5.0, un opérateur peut saisir un numéro depuis la flotte GCS, le registre
ou une fiche de log. Le numéro reste éditable et disponible au redémarrage,
même pour un drone sans log. Les numéros sont des chaînes : les zéros initiaux
sont conservés.

Cette numérotation est une annotation locale. Elle ne change ni l'ULog ni son
identité source et n'autorise pas un drone à être collecté.

## Retrouver le nom d’un Aqua sur la carte

Dans **Collecte GCS**, choisir **Identifier** sur le drone et enregistrer son
nom. La liste de la **Carte**, la fiche de vol et l’historique utilisent le
même nom. Hors ligne, ouvrir **Drones** et choisir **Identifier** sur la ligne
du drone ou **Modifier** s’il a déjà un nom. L’option **Retirer le numéro**
rétablit le nom source s’il est connu.

Certains Aqua n’enregistrent pas le champ `dance_status.uuid`. Dans ce cas,
à l’ouverture de la bibliothèque ou à l’import, KataLog compare le SHA-256 et
la taille de l’ULog avec ceux d’une copie intégralement reçue et vérifiée dans
la file GCS. Pour le matériel `SYSTORK_AQUADRONE`, le champ `sys_uuid` doit
contenir le préfixe `000600000000` suivi des douze octets de l’UUID GCS en
ordre inverse. Le nom du dossier ou du fichier ne sert jamais de preuve.

KataLog conserve le lien dans l’index local et l’applique aux autres logs du
même contrôleur quand celui-ci correspond à un seul UUID. Une identité rejetée
ou des preuves contradictoires interdisent ce rapprochement. La fiche distingue
un lien par la collecte, un lien par le contrôleur et un UUID enregistré dans
le log. Les analyses et les fichiers d’origine restent intacts.

## Clés et rapprochement

- Utiliser un UUID GCS prouvé lorsqu'il est disponible ; sinon conserver l'identité ULog.
- Conserver les identifiants source et la provenance de chaque association.
- Deux contrôleurs portant le même numéro ne sont jamais fusionnés automatiquement.
- Une contradiction entre identités est signalée ; elle ne crée pas de lien implicite.
- Une série de batterie, un MAV_SYS_ID ou un numéro de vol n'est pas une série de drone.

Aucun rapprochement automatique avec une base de stock n'est livré. Il faudrait
une clé commune vérifiée et une confirmation explicite en cas d'ambiguïté.
Un remplacement de contrôleur demandera une association datée au drone physique.

Les annotations sont conservées dans `annotations.json`, hors du dépôt. Les
exemples et fixtures publics emploient exclusivement des identités synthétiques.
Voir le [contrat d'import](IMPORT-CONTRACT.md) et le [roadmap actuelle](ROADMAP.md).

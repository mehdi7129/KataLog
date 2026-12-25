# KataLog 0.11.0 · build 35

[**Télécharger le DMG**](https://github.com/mehdi7129/KataLog/releases/download/v0.11.0/KataLog-0.11.0-macOS-arm64.dmg) · [Installer](../README.md#installer) · [Mettre à jour](UPDATING.md#passage-à-0110) · [Changelog](../CHANGELOG.md)

Version publiée le 25 décembre 2026 à 21 h 52 UTC depuis le commit [`4a1be2f`](https://github.com/mehdi7129/KataLog/commit/4a1be2f2e51033b93fcd30510de842cfc1a48ea8).
Elle nécessite macOS 27.x sur Apple Silicon. Le moteur Python est intégré.
La [0.9.0](https://github.com/mehdi7129/KataLog/releases/tag/v0.9.0) reste disponible pour Intel et macOS 15 ou 26.

## Lire plusieurs régimes

Dans **Historique → fiche du log → Courbes → Mesures → Moteurs · tr/min**,
sélectionnez jusqu’à quatre voies. Les courbes partagent la même horloge et la
même échelle. Le clic fixe un instant, les flèches parcourent les mesures et
**Libérer** réactive le survol. La réouverture conserve la sélection et permet
de déplacer immédiatement le curseur.

**Min** et **Max** indiquent les extrêmes enregistrés pour chaque moteur
dans la fenêtre. Les graduations de l’axe s’adaptent aux courbes choisies.
Un vrai zéro reste visible. Un tiret indique une absence de mesure exploitable.
Les alertes horodatées, les périodes de défaut ESC et les demandes de
redémarrage sont distinguées. Le graphique ne détermine aucun seuil mécanique.

Le tracé et les exports sont limités à 2 048 points au total. Pour les longues
fenêtres, le curseur consulte un index temporaire des relevés d’origine.
Si la chronologie est ambiguë ou que l’index dépasse 8 Mio, l’app
indique que la lecture se limite au tracé. Réduisez la fenêtre pour relire le
passage à partir de l’ULog. [Exemples et limites](../README.md#comparer-les-régimes-moteur).

## Vérifications

- [Tests de la branche](https://github.com/mehdi7129/KataLog/actions/runs/51842864886/attempts/3) et [build du commit publié](https://github.com/mehdi7129/KataLog/actions/runs/51848818636). Sur ce dernier, 583 tests Swift, 776 tests Python et 19 tests Node ont réussi. Les données de terrain restent hors CI.
- Les quinze sélections possibles avec quatre moteurs ont été vérifiées localement sur une minute et sur un log entier. Le test du curseur Swift a comparé les horodatages et les régimes à une lecture indépendante du fichier source, y compris aux limites des lacunes.
- Les contrôles ont aussi couvert la navigation, les extrema et la relecture des exports HTML et JSON. Avant signature, les essais visuels du même code ont couvert les deux dispositions, les deux thèmes et les fenêtres étroites et larges.
- Avant signature, un banc GCS local a simulé trois contrôleurs et vérifié les alias, les références par log, les fichiers et le client après redémarrage. Après signature, le moteur embarqué a réussi les essais GCS en local. Après éjection du DMG, l’app a ouvert deux fois la bibliothèque de test. Une autre bibliothèque a permis de vérifier que les transferts interrompus attendent une action de l’utilisateur. Le banc USB a exercé MAVLink 1 et 2 sur pseudo-terminal. Ces essais ne couvrent pas le matériel physique.

## Mesures de capacité

[Mesures GitHub](https://github.com/mehdi7129/KataLog/actions/runs/51842864797/attempts/3) et contrôle local avec le Python de
distribution. La bibliothèque synthétique contient 50 000 logs et 5 millions de
messages. Le tableau indique le plus grand 95e centile parmi huit requêtes sur
index préparé, première demande comprise, et le pic de mémoire du processus.
Les seuils sont de 500 ms et 512 Mio.

| Exécution | Durée au 95e centile | Pic mémoire |
| --- | ---: | ---: |
| GitHub | 458,0 ms | 461,9 Mio |
| Mac local | 140,8 ms | 501,7 Mio |

Ces mesures excluent l’indexation initiale du calcul des latences. Les temps
observés peuvent varier selon la machine et la charge.

### Résultats des tentatives précédentes

Lors du [premier essai ayant obtenu un Mac](https://github.com/mehdi7129/KataLog/actions/runs/51842864797/attempts/2), la première consultation d’un drone a pris 683,4 ms.
Les quatre suivantes sont restées sous 137 ms. Les sept autres requêtes,
les identités des résultats, les huit tests Swift ciblés et le contrôle de
mémoire ont réussi. Le pic était de 462,2 Mio. Cette tentative a échoué.

La [tentative suivante](https://github.com/mehdi7129/KataLog/actions/runs/51842864797/attempts/3)
a utilisé le même commit et les mêmes seuils. Le 95e centile pour un drone
a été de 446,4 ms. La requête la plus lente était alors la vue d’ensemble.
Un contrôle local séparé, avec le Python du moteur et des bibliothèques
synthétiques neuves, a mesuré 133,2 ms pour un drone sur le commit précédant
la fusion et 125,1 ms sur le build 35. Le code des requêtes et celui du
benchmark sont identiques. Ces essais ne permettent pas d’expliquer le
dépassement ni de garantir une latence constante.

GitHub n’a affecté aucun Mac au premier essai du [banc de capacité](https://github.com/mehdi7129/KataLog/actions/runs/51842864797/attempts/1)
et du [banc Sparkle](https://github.com/mehdi7129/KataLog/actions/runs/51842843070/attempts/1),
ni aux deux premiers essais de packaging de la branche.
Ces exécutions sans machine ne comptent pas comme validations.

## Archives publiées

Le [tag annoté v0.11.0](https://github.com/mehdi7129/KataLog/tree/v0.11.0) identifie la source livrée.
Les cinq fichiers de la [release GitHub](https://github.com/mehdi7129/KataLog/releases/tag/v0.11.0)
ont été retéléchargés sans authentification et comparés aux fichiers qualifiés.

| Fichier | Octets | SHA-256 |
| --- | ---: | --- |
| [KataLog-0.11.0-macOS-arm64.dmg](https://github.com/mehdi7129/KataLog/releases/download/v0.11.0/KataLog-0.11.0-macOS-arm64.dmg) | 22975877 | `9fc7e8f8bc16e5265a2bb669727ba4fa181457c878872271eb4067f89f575b7f` |
| [KataLog-0.11.0-macOS-arm64.zip](https://github.com/mehdi7129/KataLog/releases/download/v0.11.0/KataLog-0.11.0-macOS-arm64.zip) | 23197241 | `69517413f630550a1a7fba1c8eea4de4a7c0dbbb30b6b98b5f6421e43d60bed6` |
| [KataLog-0.11.0-source.zip](https://github.com/mehdi7129/KataLog/releases/download/v0.11.0/KataLog-0.11.0-source.zip) | 3068653 | `a2ef518eff06eaa23327eb03a567ccaf61d49d84786ad89a92fbc0f50c64b95b` |
| [KataLog-build-content.json](https://github.com/mehdi7129/KataLog/releases/download/v0.11.0/KataLog-build-content.json) | 35145 | `f994c6aa0f7d2ef9551c7a61e6734c027640ec9d52f1286d633f34273f7a9e06` |
| [SHA256SUMS.txt](https://github.com/mehdi7129/KataLog/releases/download/v0.11.0/SHA256SUMS.txt) | 379 | `a08f86004878cbc8f57df16bc507bd05bfc4f5fab817a330764b1342180db8e5` |

Le build GitHub atteste son ZIP initial et le manifeste de contenu. Après
signature Developer ID et notarisation Apple, l’application et le moteur
portent leurs tickets. Le DMG est lui aussi signé, notarisé et agrafé.
La copie extraite du ZIP et celle copiée depuis le DMG contiennent les
mêmes fichiers et liens symboliques. Le manifeste relie les deux copies
au build initial en tenant compte des signatures et tickets.

La [qualification du ZIP et du DMG](https://github.com/mehdi7129/KataLog/actions/runs/51851994864/attempts/1)
a utilisé deux instances macOS 27.x Apple Silicon. Les reçus natifs ont
été rapprochés des jobs GitHub, des empreintes et du prédicat signé
`signed-distribution/v1`. [Procédure de vérification](RELEASING.md#qualifier-les-fichiers-finaux).

## Mise à jour par Sparkle

Le [banc du SDK](https://github.com/mehdi7129/KataLog/actions/runs/51842843070/attempts/2) a vérifié l’installation et la relance,
le refus d’un flux et d’une archive modifiés, l’interruption du téléchargement
et l’absence de fichier. Il emploie des applications de test jetables.

Sur ce Mac, des copies arm64 isolées des builds 28 et 33 ont reçu le vrai
ZIP du build 35 via Sparkle 2.10.0 et un serveur local. Le pilote de test
a dirigé le téléchargement vers ce serveur et vérifié sa propre relance.
L’app mise à jour a ensuite ouvert deux fois chaque bibliothèque synthétique.
Les cinq fichiers, leurs associations au client, l’alias, la note et les
deux collectes terminées ont été conservés. L’essai local et le contrôle des
deux archives sur les machines GitHub sont des vérifications distinctes.

Le [flux stable Apple Silicon](../updates/stable/appcast.xml) vise macOS 27.x.
Son SHA-256 est `2ef884e2ff4e53426bd6819d137c6e1c5fa71ebc2991e6542c92df50ec530fcb`. Les signatures Ed25519 du flux et du ZIP ont
été contrôlées avec la clé publique embarquée. Le [flux Intel](../updates/stable-intel/appcast.xml)
conserve le build 28. Le build 34 était un essai local.

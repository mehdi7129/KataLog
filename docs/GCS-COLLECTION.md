# Collecte de logs depuis une GCS Drotek

## Périmètre

Le protocole est compatible avec la GCS Drotek 3.7.2 testée. Les fixtures de
simulateur sont synthétiques. Les captures réseau, UUID réels, chemins de logs
et preuves opérationnelles sont conservés hors du dépôt.

KataLog demande uniquement l'inventaire et le téléchargement des logs des drones
éligibles connectés à la GCS. **Tout collecter** inscrit automatiquement les
appareils inconnus ; aucun ajout manuel préalable n’est requis. L'app ne pilote pas les drones et ne
modifie ni firmware, paramètres ni fichiers distants.

## Confiance de la connexion

Le mode historique utilise MQTT sur TCP et HTTP. Réservez-le à un réseau de confiance. Pour authentifier une GCS ou une passerelle compatible Drotek sous TLS, déconnectez la collecte, saisissez le nom DNS de la passerelle et activez **Exiger une GCS authentifiée**. Saisissez les ports MQTT TLS et HTTPS (1999 et 8080 par défaut), puis cliquez sur **Choisir l’autorité TLS…** et ouvrez le certificat public X.509 de votre autorité au format PEM ou DER. Les deux services doivent présenter, pour ce nom, des certificats valides issus de cette autorité. Une adresse IP nécessite un certificat contenant cette adresse IP dans ses noms alternatifs (SAN).

**Connecter** utilise cette autorité pour le contrôle MQTT et pour chaque copie HTTPS. Le client exige TLS 1.2 ou plus récent, contrôle le nom de l’hôte et refuse les redirections. Une autorité absente, un certificat refusé ou un autre nom d’hôte bloquent le parcours concerné. Le passage au protocole historique demande de désactiver explicitement l’option. Le choix de l’autorité reste local à cette bibliothèque sur ce Mac. Lors d’une restauration sur une autre installation, le mode strict requiert une nouvelle sélection du certificat.

Dans la destination, les copies TLS sont rangées sous `GCS-TLS-…`. Le sous-dossier, les manifestes et les reprises sont liés au nom, aux deux ports et à l’empreinte de l’autorité. Un changement d’autorité ou de port impose une nouvelle vérification de l’inventaire et une nouvelle collecte si cette identité de connexion n’a encore aucune copie. Les anciennes copies restent disponibles dans leur dossier d’origine.

TLS authentifie la GCS ou la passerelle à laquelle le Mac se connecte. La taille, l’en-tête ULog et le SHA-256 local vérifient la copie reçue. Le protocole Drotek historique ne fournit ni signature émise par le drone ni manifeste de fichier signé indépendamment de la connexion. Avec une passerelle, la protection de son lien avec la GCS relève de son déploiement.

## Comportement de l'app

- Connexion MQTT, reconnexion et expiration de télémétrie après 10 secondes.
- UUID complet valide comme clé ; aucun numéro de stock inventé.
- **Tout collecter** : enregistrement groupé des appareils éligibles visibles
  sur la GCS connectée, puis inventaire et collecte. Le registre conserve aussi
  les appareils sans logs. La simple découverte n’inscrit pas un appareil.
- Avec **Tout collecter**, registre et réglages sont sauvegardés avant l’inventaire.
  Un échec annule le départ et restaure le registre précédent ; aucun transfert ne démarre.
- Appareil explicitement armé exclu ; champ absent = état inconnu.
- **Voir les logs**, sur un drone, ouvre son inventaire avec recherche, sélection
  multiple et bouton **Télécharger** par fichier. Une demande manuelle passe avant
  les fichiers encore en attente, sans interrompre les transferts actifs ni changer
  le client associé aux jobs déjà préparés. Pendant la collecte, les inventaires
  déjà lus restent consultables. Une nouvelle lecture peut viser un autre appareil
  sans interrompre les transferts ; une lecture du même UUID attend la fin de son
  activité. La sélection et l’ajout restent disponibles pendant les transferts.
  Une lecture manuelle garde trois essais, puis propose de réessayer.
- Deux transferts réseau en parallèle par défaut, réglables de **1 à 4 drones**
  dans les options. Toujours un fichier à la fois par UUID. Réduire la limite
  laisse finir les fichiers actifs avant d’en admettre d’autres.
- Depuis 0.8.1, un worker séparé analyse les fichiers vérifiés pendant les transferts
  suivants. Au plus quatre fichiers sont en transfert ou en analyse/en attente
  d’analyse. Une erreur d’analyse conserve la copie vérifiée.
- **Mettre en pause** laisse finir les fichiers actifs. **Arrêter** interrompt
  la collecte sur le Mac. Lorsque les opérations locales sont terminées,
  **Vider la file** retire, après confirmation, toutes les demandes en attente,
  arrêtées ou en échec, y compris celles qui ne sont plus affichées. Les copies
  vérifiées, les fichiers partiels et l’historique restent disponibles. Une
  session GCS encore active continue de réserver son drone.
- Collecte : **réessais sans limite par défaut** pour les erreurs réseau
  transitoires, avec choix de 3 ou 10 tentatives au total. Délais de 5, 15, 30 puis
  60 secondes, prolongés si une session distante reste en attente de fin. Un drone
  hors ligne attend de redevenir disponible. Les erreurs permanentes de destination,
  d’intégrité ou d’analyse demandent une intervention. Pause et Arrêter restent disponibles.
- Un inventaire de **Tout collecter** interrompu par une erreur réseau est retenté automatiquement
  pendant la session, avec la même limite de tentatives par drone que pour chaque
  fichier. L’attente ne bloque pas les autres drones et conserve le client et le
  dossier choisis au départ. Les erreurs permanentes restent signalées.
- Le parallélisme et la limite de tentatives sont conservés au redémarrage.
  Après fermeture de l’app, les inventaires incomplets restent signalés :
  **Tout collecter** relance leur recensement explicitement.
- Une collecte active ou attendant une reconnexion empêche la veille automatique
  du Mac, sans empêcher celle de l’écran. La pause libère cette activité après les
  fichiers actifs ; Arrêter et la fin de la collecte la libèrent aussi. Cela ne
  contourne pas une fermeture du capot ou une mise en veille explicite.
- Destination choisie conservée au redémarrage ; aucun fallback si elle est inaccessible.
- Changement de destination : nouvelle progression à zéro, inventaire local
  invalidé puis revérifié pour le drone sélectionné s’il est connecté. Les anciens
  transferts et fichiers conservent leur destination dans l’historique. Les
  transferts actifs ou en attente doivent être arrêtés avant le changement.
- Progression globale pondérée par la taille des logs : première moitié pour
  Drone → GCS, deuxième moitié pour GCS → Mac. La fin reste sous 100 % jusqu’à
  vérification et, si activée, analyse, ainsi que recensement de tous les drones
  attendus. Le compteur d’octets désigne seulement
  les données reçues sur le Mac. Les copies déjà présentes sont revérifiées.
- Le recalcul des totaux conserve le dernier affichage connu du même lot ; il
  n’efface plus momentanément la barre et le pourcentage. Une erreur de lecture
  reste signalée et une ancienne complétion n’est jamais présentée comme actuelle.
- Le débit récent est mesuré séparément pour **Drone → GCS** et **GCS → Mac**, en
  additionnant seulement les workers du même trajet. Les octets d’une copie déjà
  présente ne comptent pas comme du trafic nouveau ; une mesure périmée disparaît.
- Cache de copie vérifié par UUID, chemin distant, taille, manifeste et SHA256.
- Import automatique des fichiers vérifiés jusqu’à 1 Gio par fichier. Au-delà,
  la copie vérifiée reste disponible dans le dossier de collecte.

Une copie déjà demandée peut continuer sur la GCS après l’arrêt local. Le délai
initial de 300 à 3 600 secondes peut être prolongé si le bon transfert progresse.
Le temps total reste borné en fonction de la taille et d’un débit de référence
de 8 Kio/s pour Drone → GCS, puis 64 Kio/s pour GCS → Mac. Les publications
répétées et les données de protocole ne prolongent pas ce délai. Son expiration
ne prouve aucun arrêt distant. Les travaux actifs restaurés deviennent interrompus.

## Nom et date des copies

La collecte via GCS ou en direct conserve les dossiers d’origine. Une fois
le transfert vérifié, KataLog utilise l’alias local et l’heure de début de
l’Historique. Ainsi, deux drones enregistrant à la même seconde donnent
`AQUA_2__2024-02-29__23_59_59.ulg` et `AQUA_3__2024-02-29__23_59_59.ulg`.

- KataLog recherche une heure GPS cohérente, même si l’analyse automatique
  est désactivée. Le calcul tient compte du délai avant le premier
  point GPS. Le nom et la fiche détaillée utilisent l’UTC. Sur APFS, les dates
  de création et de modification reprennent cet instant pour un enregistrement
  antérieur à la collecte. Le Finder et la liste **Historique** l’affichent
  dans le fuseau du Mac.
- Au-delà de 1 Gio, la copie reste hors de l’Historique. Pour la dater, le moteur
  lit les enregistrements en continu et conserve au plus 64 Mio de données utiles
  à l’identification et à l’horloge. Si cette limite est atteinte ou si le log
  comporte des sections ajoutées, la copie vérifiée reste disponible.
- Sans heure GPS exploitable, la date et l’heure du chemin
  de la carte servent au nom si elles sont lisibles. Le fuseau reste inconnu
  et la date du Finder reste celle de la copie. À défaut de date, l’alias
  précède le nom source. Sans alias attribuable, le nom source est conservé.
- Le fichier voisin `.katalog.json` distingue l’heure de collecte (`collectedAt`)
  de celle de l’enregistrement, quand elle est connue (`recordedAt` et
  `recordedAtSource`). Le chemin distant reste la référence pour la reprise.
  Conservez ce manifeste avec la copie pour que KataLog puisse la revérifier
  même après un changement d’alias.
- Un nom déjà occupé reçoit un suffixe distinctif. Les copies vérifiées
  existantes gardent leur nom et leurs dates. Aucun fichier du drone n’est renommé.

## Enregistrement en cours

KataLog compare la taille du log avant et après le transfert. Une taille plus
grande met à jour la même demande et l’inventaire. KataLog libère le créneau
du drone et vérifie à nouveau la taille après 15 secondes, sans consommer
d’essai réseau. Si le log grandit encore, le contrôle se répète. Un fichier
absent ou plus petit demande une actualisation de l’inventaire.

Si une première version plus courte est déjà présente avec un manifeste et
un SHA-256 valides, KataLog conserve les deux copies. Sans alias, la taille
entre parenthèses distingue la nouvelle version du fichier initial.
Un fichier sans preuve valide reste protégé.

## Téléchargement direct des logs PX4

Si la GCS interrompt une copie longue, notamment avec le code 2, le mode direct
permet de lire la carte du drone depuis le Mac. Le choix est manuel par fichier
ou par sélection. **Tout collecter** utilise toujours la GCS pour les nouvelles demandes.

1. Connectez la GCS et ouvrez **Voir les logs** sur le drone désarmé.
2. Activez **Téléchargement direct** et entrez l’IPv4 privée du drone, sans port.
3. Cliquez sur **En direct** pour le fichier souhaité, ou sélectionnez plusieurs
   fichiers puis cliquez sur **Ajouter à la file**. Si la file est en pause,
   cliquez sur **Reprendre**.

Le Mac doit pouvoir joindre le drone sur TCP 5760. Réservez ce mode à un réseau
local de confiance. MAVFTP fonctionne ici sans chiffrement. L’option est absente
lorsque **Exiger une GCS authentifiée** est activé. KataLog contrôle les signaux
du drone PX4 désarmé et compare le champ sys_uuid de l’en-tête ULog à l’UUID
choisi. Cette correspondance concerne le format constructeur pris en charge.
En cas d’identité absente, d’adresse incorrecte ou d’activité concurrente, la
lecture s’arrête. Après un redémarrage, il faut ressaisir l’adresse. La file
ne réutilise jamais automatiquement une adresse provenant d’une sauvegarde.

La première lecture directe est indépendante des copies partielles de la GCS.
KataLog vérifie les positions des blocs et redemande ceux qui manquent. Les
octets consécutifs et leur SHA-256 sont enregistrés pour la reprise. Avant
de continuer, le moteur contrôle la copie partielle locale et compare son début
et sa fin avec la carte du drone.

- Jusqu’à 64 Mio, le moteur compare normalement le CRC32 du drone et celui du
  Mac. Un CRC différent à taille égale bloque la validation. Si la commande
  est indisponible, une relecture intégrale remplace ce contrôle. En cas de
  délai dépassé, la tentative suivante reprend directement la vérification.
- Au-delà de 64 Mio, le moteur relit le fichier en entier sur le drone et
  compare chaque octet. La première moitié de la progression correspond à la
  copie et la seconde à la comparaison. Cette seconde passe prend du temps
  et peut reprendre après une coupure. Les octets reçus sur le Mac ne sont
  comptés qu’une fois.
- Le manifeste local conserve le SHA-256, le mode de contrôle, le CRC32 local
  et la provenance de la copie. La taille maximale est de 8 Gio via la GCS
  et de 4 Gio moins un octet en direct, compte tenu des positions sur 32 bits.
  Les capacités du serveur et du stockage peuvent être inférieures.

## Reprise après interruption

Pendant **GCS → Mac**, le collecteur conserve un fichier partiel et une preuve
distincte de reprise lorsque le serveur fournit un **ETag fort**. La preuve lie
les octets déjà écrits, leur SHA256, l’identité du fichier local, la source, le
staging et l’endpoint. La tentative suivante demande uniquement les octets restants
avec HTTP `Range` / `If-Range`. Elle vérifie le validateur et la plage retournée
avant d’assembler le fichier, puis applique les contrôles ULog, taille et SHA256
habituels. Cette reprise évite une seconde demande Drone → GCS.

Si le serveur ignore `Range` mais confirme la même représentation, la copie HTTP
repart proprement de zéro. Si le staging a disparu ou changé, une nouvelle demande
au drone est nécessaire. Sans ETag fort, la reprise partielle n’est pas activée :
un nom et une taille identiques ne suffisent pas à garantir le même contenu.

L’API MQTT Drotek utilisée n’expose pas d’offset de reprise pour **Drone → GCS**.
Une coupure courte peut laisser survivre le transfert en cours ; s’il échoue, ce
trajet doit être redemandé. Le support `Range` et des validateurs forts doit encore
être qualifié sur la GCS réelle : les tests de reprise utilisent un serveur local
synthétique, y compris une pause de flux de cinq secondes et des connexions rompues.

## Contrat MQTT / HTTP

Ports configurables : MQTT 1999, HTTP 8080. L'utilisateur saisit l'hôte de sa GCS ;
aucune adresse de réseau personnel n'est distribuée comme valeur par défaut.

Les topics sont préfixés par `swarm_manager/` :

| Usage | Topic |
|---|---|
| Découverte | `send_mqtt_drone_status_list` |
| Inventaire | `recv_mqtt_ftp_list_request` |
| Téléchargement | `recv_mqtt_ftp_download_request` |

Souscrire aux réponses avant la requête et attendre SUBACK. Une demande cible
un UUID complet et un chemin ; le téléchargement inclut `filesize`. Corréler UUID,
opcode, chemins connus et fenêtre du transfert : les réponses n'ont pas de request ID.
Les noms sans suffixe `_request` ne conviennent pas au protocole testé.

Après la fin MQTT réussie, recevoir le fichier via la route HTTP
`/downloadFile/UUID_COMPLET_nom.ulg`. Un chemin de staging peut différer du chemin
sur la carte ; conserver les deux dans la provenance locale. Les fichiers de
répertoires différents portant le même basename doivent rester distincts sur le Mac.

## Validation et intégrité

Écrire dans un fichier temporaire, comparer taille annoncée et reçue, vérifier
signature ULog et SHA256, puis finaliser le fichier et son manifeste. Ces deux
opérations disposent d’une preuve intermédiaire durable pour reprendre après
interruption ; elles ne forment pas une transaction atomique commune.
Le SHA local identifie la copie. Sur le trajet via la GCS, sans empreinte
distante, il ne prouve pas une égalité de contenu et ne détecte pas tout
remplacement à chemin et taille identiques.

Un fichier existant sans manifeste valide est conservé et signalé, jamais écrasé
implicitement. Les commandes JSONL exposent `retryable` et les événements
`transfer_started`, `transfer_finished`, `transfer_end` et `error`.
Un arrêt local porte `cancelled:true`, `retryable:false` et
`cancellationRemoteStopped:false`.

Si iCloud a retiré du Mac le fichier ou son manifeste, la collecte s’arrête avec
une explication et sans nouvelle tentative automatique. Dans Finder, télécharger
le dossier, attendre la fin, puis relancer la collecte. Les copies, manifestes et
preuves intermédiaires sont conservés : une preuve temporairement dans le cloud
n’est pas traitée comme un fichier à télécharger de nouveau depuis le drone.

Les événements retained/anciens ne valident pas un nouveau transfert. La progression
indéterminée ne devient pas un faux pourcentage. Quitter un autre client FTP ciblant
le même drone évite des réponses concurrentes ambiguës.

## Identité entre MQTT et ULog

L'association repose sur `dance_status.uuid` valide et stable lorsqu'il est
présent. Conserver aussi `sys_uuid`, vérifier les contradictions et la provenance.
Un format constructeur reconnu peut servir à contrôler la cohérence ; il ne
constitue pas une règle universelle pour tout matériel ou firmware.
Pour les Aqua sans ce champ, la [liaison locale](STOCK-IDENTITY.md) utilise
la copie vérifiée en collecte et l’identifiant complet du contrôleur. Elle
permet de retrouver le nom attribué au drone sur la carte, même hors ligne.
Aucune liste d'identifiants réels n'est publiée.

## Recette

Le simulateur couvre réseau, erreurs, cache, interruption et identités multiples.
Une recette réelle a couvert deux drones ; elle ne qualifie pas 500 appareils.
Avant livraison : collecte, pause/arrêt/reprise, cache après redémarrage et changement
d'hôte, fichiers homonymes, ULog invalide et coupure réseau sur banc autorisé.
La reprise à un offset Drone → GCS et l'abandon FTP distant restent non confirmés.
Le parallélisme à trois ou quatre drones est couvert par simulation, pas par une
nouvelle recette physique de flotte.

## Copies supplémentaires dans Téléchargements (GCS web 3.7.2)

Le frontend web peut observer un transfert lancé par un autre client, puis déclencher
son propre téléchargement navigateur. KataLog écrit seulement dans la destination
du job ; un onglet GCS peut créer une copie indépendante dans Téléchargements.

Fermer les onglets GCS pendant la collecte évite ce comportement. La connexion
KataLog est indépendante du navigateur. Distinguer les demandes de chaque client
nécessiterait une évolution du frontend GCS ; aucun réglage distant n'est changé.

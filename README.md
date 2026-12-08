# Outils AUNL

Outils numériques de l'Aviron Union Nautique de Lyon.

| Outil | Rôle | Emplacement |
|---|---|---|
| Cahier de sortie | Registre des sorties sur tablette au hangar (sécurité, assurance, remontée des problèmes matériel) | `index.html` (racine) |
| Suivi des réparations | Site de pilotage de la commission matériel | à venir (`pilotage/`) |

## Fonctionnement

- Base de données : Supabase, organisation « AUNL », projet `aunl-outils` (serveur Europe).
- Les tables sont fermées (RLS) : la tablette passe uniquement par des fonctions SQL protégées par une clé propre à la tablette, et l'espace encadrant par un code.
- Les scripts SQL sont dans `sql/` (dans l'ordre). La clé de tablette et le code encadrant réels ne sont pas dans ce dépôt : ils sont dans la table `parametres` de la base.

## Installer une tablette

Ouvrir une fois le lien d'installation `…/aunl-outils/#cle=<clé de la tablette>` : la clé est gardée sur l'appareil, puis « Ajouter à l'écran d'accueil » pour l'utiliser en plein écran.

## Sources des données affichées

- Vent : Open-Meteo (position du club).
- Saône : Hub'Eau / Vigicrues, station de Couzon-au-Mont-d'Or (U471001003) — débit si publié dans les dernières 24 h, sinon hauteur d'eau.

## Passation

Le dépôt, la base Supabase et l'hébergement peuvent être transférés à un compte du club : voir la note de passation dans le projet AUNL.

## Site de pilotage (commission matériel)

Adresse : https://aunl-outils.vercel.app/pilotage/

- Connexion par prénom + code personnel (comptes gérés dans Réglages › Accès au site, rôle admin).
- Rôles : **encadrant** (consulter, signaler, statut HS/atelier, rameurs) < **commission** (fiches bateaux, réparations et coûts, racks, taux horaire) < **admin** (réglages tablette, alertes, accès).
- Onglets : tableau de bord (coûts, immobilisations, délai de réparation, export CSV / impression), parc, fiche bateau (rangement, réparations, carnet, immobilisations), réparations, rameurs, registre des sorties (export CSV), réglages.
- Base : `sql/05_pilotage.sql` (tables `acces`, `sessions_pilotage`, `immobilisations`, fonctions `pilotage_*`). Les périodes d'immobilisation sont ouvertes et fermées automatiquement à chaque changement de statut d'un bateau (déclencheur `bateau_statut`).
- Premier compte admin : voir la dernière ligne commentée de `05_pilotage.sql`.

## App « Signaler » (encadrants, téléphone)

Adresse : https://aunl-outils.vercel.app/signaler/ — à installer sur l'écran d'accueil (Safari : Partager › Sur l'écran d'accueil ; Chrome : ⋮ › Installer l'application).

- Mêmes comptes et même session que le site de pilotage (rôle encadrant suffisant).
- Écrans : **Signaler** (recherche du bateau, zone, description, bloquant, photo), **État du parc** (bateaux bloqués / atelier / sur l'eau / disponibles, problèmes en cours), **Mes envois** (10 derniers signalements et leur statut).
- Les photos sont réduites dans le téléphone (JPEG 1280 px) et stockées en base (`signalement_photos`), visibles dans l'éditeur de réparation du pilotage.
- App perso **AUNL** : https://aunl-outils.vercel.app/aunl/ (dossier `aunl/`) — reprise de l'app « Cadence & Chronos » (Cadence, Chronos, Réglages) avec un onglet Signaler en plus, logo du club, hors-ligne via `aunl/sw.js`.
- Base : `sql/10_photos_signalement.sql`. Chaque signalement déclenche l'alerte WhatsApp « matériel » existante.

## Alertes WhatsApp

- Service : CallMeBot (gratuit, usage personnel). Chaque destinataire active le bot depuis son téléphone et reçoit une clé, saisie dans Réglages › Alertes WhatsApp (numéro + clé, bouton de test, journal des 30 dernières alertes).
- Retards : tâche planifiée `aunl-retards` (pg_cron, toutes les 5 min) → `_verifier_retards()` : sortie non rentrée X min après l'heure prévue (réglage « alerte de retard »), une seule alerte par sortie.
- Matériel : déclencheur `signalement_alerte` à chaque nouveau signalement (tablette ou site).
- Envoi : `pg_net` (requête HTTP sortante depuis la base), table `alertes` pour l'historique. Base : `sql/06_alertes.sql`.

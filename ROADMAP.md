# AzPim — Feuille de route macOS et iOS

> **Avancement au 30 décembre 2026.** Tout ce qui ne demande pas d’essai réel est fait : fiabilité (PR #77), performances et fonctionnalités 1.2 / 2.2 (#78, #82), maintenabilité (#79, #81, #82). macOS 1.2 (build 11) est publiée et regroupe les versions 1.1.1 et 1.2 prévues ci-dessous (corrections en 1.2.1, build 12, 1.2.2, build 13, et 1.2.3, build 14), après les essais réels de Vincent. iOS 2.2 (build 6) est en ligne depuis le 28 décembre 2026. Le temps d’ouverture du panneau et le chargement sur Azure réel, avec et sans cache, sont mesurés.

**Suivi en cours** — Le travail restant est dans les [issues](https://github.com/vincentlauriat/AzPim/issues), réparties par [thème](https://github.com/vincentlauriat/AzPim/milestones) et suivies dans le [tableau AzPim](https://github.com/users/vincentlauriat/projects/4).

Audit du 19 décembre 2026 sur la révision `e15fe8f`. Les versions proposées ci-dessous restent indicatives. Les essais manuels et les opérations de publication sont suivis dans les issues.

**Priorité immédiate — fiabiliser la désactivation et la prolongation (Extend).** Une demande refusée peut apparaître comme réussie dans l’historique et déclencher une tentative de réactivation. Les constats proviennent de la lecture du code. Leur reproduction sur Azure reste à faire.

## État initial

| Vérification locale | Résultat |
|---|---|
| AzPimCore | 283 tests réussis dans 40 suites |
| Application macOS Debug | 159 tests réussis dans 22 suites |
| SwiftLint strict | Conforme, sans cache |
| Localisation française | 505 chaînes et 5 phrases de raccourcis vérifiées |
| Métadonnées de publication | Appcast et projet cohérents, version 1.1, build 10 |
| Script de publication | Syntaxe Bash valide |
| Dépôt Git | Propre avant création de cette feuille de route |
| Azure réel et iPhone physique | Non testés pendant cet audit |

Les **442 tests réussis** constituent la référence avant correction. Le cache Xcode local contenait encore des chemins vers `AzurePim` après le renommage en `AzPim`. Les tests macOS ont réussi avec une copie temporaire du cache où les chemins de Sparkle et MSAL ont été corrigés. Le cache d’origine reste inchangé.

## macOS 1.1.1 et iOS 2.1.1 — Fiabilité

### P1 — Respecter le résultat de la désactivation

Dans [RoleStore.deactivate](AzPim/Services/RoleStore.swift#L304), seul le statut `.failed` est traité comme un échec. [Extend](AzPim/Services/RoleStore+Requests.swift#L89) utilise ensuite le résultat pour décider de relancer l’activation.

| Statut reçu | Traitement actuel | Résultat attendu |
|---|---|---|
| `provisioned` | Succès | Succès si la désactivation est confirmée |
| `denied` | Succès | Refus explicite |
| `canceled` | Succès | Annulation explicite |
| `pendingApproval` | Succès | Attente d’approbation |
| `sent` | Succès | Demande envoyée, à confirmer |
| `failed` | Échec | Échec avec motif |

- [x] Conserver le statut et l’identifiant de la demande dans l’historique. Réserver la date de réussite aux opérations confirmées.
- [x] Vérifier la [conversion des réponses ARM et Graph](Packages/AzPimCore/Sources/AzPimCore/PIM/PIMTypes.swift#L153), notamment pour `accepted`, `provisioningstarted` et `pendingprovisioning`, actuellement assimilés à `provisioned`.
- [x] Bloquer la réactivation tant que la désactivation reste incertaine. Prévoir un délai maximal et un message indiquant comment vérifier l’état du rôle.
- [x] Tester les six statuts, une réponse inconnue et une interruption entre désactivation et réactivation.

**Critère de validation** — Aucun refus, aucune annulation et aucune demande non confirmée ne déclenchent de réactivation ou de message de réussite. Vérifier également l’historique et les résultats des opérations groupées.

### P2 — Conserver les demandes de rafraîchissement concurrentes

Dans [RoleStore.refresh](AzPim/Services/RoleStore.swift#L132), la boucle se termine avant l’attente de `notifications.reschedule`. Pendant cette attente, une demande peut positionner `refreshRequested` sans qu’une nouvelle passe démarre.

- [x] Inclure la finalisation asynchrone dans la boucle ou revérifier les demandes en attente avant de libérer `isRefreshing`.
- [x] Préserver le caractère manuel d’une demande arrivée pendant un rafraîchissement automatique.
- [x] Simuler une planification suspendue, demander plusieurs rafraîchissements dont un manuel, puis reprendre la planification.
- [x] Tester la suppression d’un compte pendant une requête réseau, notamment pendant la lecture des politiques.

**Critère de validation** — Une seule passe supplémentaire traite les demandes regroupées et respecte l’intention de l’utilisateur. Aucun résultat tardif ne réintroduit un compte supprimé.

### P2 — Préserver les rappels d’expiration

[NotificationScheduler.reschedule](AzPim/Services/NotificationScheduler.swift#L118) renseigne `notifiedAt` avant la programmation, puis supprime tous les rappels en attente. Un second passage peut supprimer un rappel prévu une seconde plus tard et le considérer comme déjà délivré. Les [erreurs de programmation](AzPim/Services/NotificationScheduler.swift#L62) sont ignorées.

- [x] Comparer les rappels attendus aux rappels existants. Conserver ceux qui restent valides et supprimer uniquement ceux devenus inutiles.
- [x] Faire remonter les erreurs du système et enregistrer la date prévue après acceptation de la programmation.
- [x] Tester deux passages rapprochés dans la fenêtre d’expiration, un changement de préavis et un échec suivi d’une nouvelle tentative.

**Critère de validation** — Un rappel valide reste programmé une seule fois. Un échec de programmation autorise une nouvelle tentative.

### P2 — Signaler les échecs de persistance SwiftData

Des sauvegardes silencieuses dans [RoleStore](AzPim/Services/RoleStore.swift#L266) et [RoleStore+Requests](AzPim/Services/RoleStore+Requests.swift#L293) peuvent laisser un historique incomplet, perdre une justification ou provoquer une nouvelle annonce d’approbation après redémarrage.

- [x] Centraliser la gestion des erreurs de sauvegarde et les journaliser avec OSLog sans exposer de jetons, justifications ou tickets.
- [x] Afficher séparément le résultat Azure et l’échec éventuel de l’enregistrement local.
- [x] Simuler une panne de sauvegarde après un succès Azure et contrôler le comportement après redémarrage.

**Critère de validation** — L’utilisateur connaît le résultat distant. Une reprise locale ne répète pas la demande Azure et ne produit pas de notification en double.

### Validation avant publication

- [x] Relancer les suites du cœur et de l’application avec les nouveaux tests de régression, SwiftLint et les contrôles de publication.
- [x] (confirmé par Vincent le 20 décembre 2026, sans relevé détaillé) Vérifier sur Azure la désactivation et Extend avec un rôle Reader, puis la désactivation d’un groupe. Contrôler les statuts, les tentatives et l’historique.
- [x] (confirmé par Vincent le 20 décembre 2026, sans relevé détaillé) Vérifier avec deux comptes de tenants différents l’isolation des rôles, des erreurs et des résultats.
- [x] (confirmé par Vincent le 20 décembre 2026, sans relevé détaillé) Tester sur Mac et iPhone une modification simultanée du même groupe, puis la convergence après désactivation et réactivation de la synchronisation iCloud.
- [x] (confirmé par Vincent le 20 décembre 2026, sans relevé détaillé) Vérifier sur iPhone physique les rappels et la reprise d’une prolongation interrompue.

## macOS 1.2 et iOS 2.2 — Performances et expérience utilisateur

### Réduire le temps de chargement

La [lecture des politiques](AzPim/Services/RoleStore.swift#L208) est séquentielle. Le premier chargement est particulièrement sensible au nombre de rôles.

| Rôles | Lecture séquentielle | Jusqu’à 4 lectures simultanées |
|---:|---:|---:|
| 10 | 2 s | 0,6 s |
| 50 | 10 s | 2,6 s |
| 100 | 20 s | 5 s |

Estimations théoriques à 200 ms par rôle, sans limitation de débit ni surcoût. Ces valeurs ne proviennent pas de mesures sur Azure.

- [x] ([#104](https://github.com/vincentlauriat/AzPim/issues/104)) Mesurer avant et après modification le temps d’ouverture du panneau, le délai avant le premier rôle visible et la durée totale, avec et sans cache. Fait après modification seulement : aucune mesure « avant » n’a été relevée.

**Mesures du 29 décembre 2026** — Panneau ouvert hors écran, code optimisé, rôles fictifs sur une base sur disque, Apple M5 occupé par d’autres programmes. Médianes de cinq lancements par taille (`AzPimTests/PanelOpeningMeasurement.swift`). Ce sont des estimations du travail du fil principal, sans l’affichage à l’écran.

| Rôles | Première ouverture après le lancement | Ouvertures suivantes | Mise à jour des comptes à rebours |
|---:|---:|---:|---:|
| 17 | 257 ms (197 à 329) | 7 ms | 10 ms |
| 50 | 375 ms (304 à 430) | 17 ms | 26 ms |
| 100 | 667 ms (510 à 727) | 31 ms | 58 ms |
| 300 | 1492 ms (1226 à 1560) | 71 ms | 198 ms |

L’objectif de `TRD.md` (moins de 150 ms) est tenu pour les ouvertures suivantes jusqu’à 300 rôles. Il ne l’est pas pour la première après chaque lancement, même avec 17 rôles. Suivi dans [#123](https://github.com/vincentlauriat/AzPim/issues/123).

**Mesures du 31 décembre 2026 (#123)** — Le panneau ne crée plus que les lignes visibles. Même méthode, sur un autre Mac (Apple M6 peu chargé) : à comparer entre elles, pas avec le tableau précédent. Médianes de trois lancements (sept pour 100 rôles avant modification).

| Rôles | Première ouverture, avant | Première ouverture, après | Mise à jour des comptes à rebours, avant | après |
|---:|---:|---:|---:|---:|
| 17 | 60 ms | 51 ms | 11 ms | 10 ms |
| 50 | 128 ms | 58 ms | 14 ms | 11 ms |
| 100 | 147 ms | 66 ms | 36 ms | 16 ms |
| 300 | 364 ms | 89 ms | 53 ms | 31 ms |

Le temps augmente beaucoup moins avec le nombre de rôles. La mesure reste à refaire sur l’Apple M5 du premier tableau avant de déclarer l’objectif atteint. Toutes les lignes sont encore créées quand VoiceOver, le contrôle de sélection, la navigation au clavier ou l’accès complet au clavier est actif : ces outils ne trouvent que les lignes qui existent.

Azure réel, avec cache, moins de 20 rôles, 100 actualisations en arrière-plan : premiers rôles actualisés en 3,0 s et fin en 3,2 s (médianes), maximum 10,1 s. Les rôles déjà enregistrés s’affichent sans attendre. Sans cache, une seule mesure (30 décembre 2026, toutes les politiques relues) : premiers rôles en 14,0 s et fin en 19,2 s. Les politiques sont lues après les rôles et comptent pour environ 5 s ; le reste est la lecture des rôles, plus lente cette fois-là que d’habitude, sans cause établie. Cette relecture a lieu environ une fois par jour, en général en arrière-plan.

- [x] Tester une limite initiale de quatre lectures réseau simultanées. Respecter les réponses HTTP 429 et le délai de reprise indiqué par le service.
- [x] Conserver le cache de 24 heures, la temporisation après erreur et les écritures SwiftData sur le MainActor.
- [x] Afficher progressivement les résultats par compte tout en sérialisant les authentifications interactives.

**Critère de validation** — Comparer les mesures pour 10, 50 et 100 rôles. Vérifier qu’un compte lent ne retarde pas l’affichage des résultats disponibles et qu’aucune fenêtre de connexion concurrente ne s’ouvre.

### Fonctionnalités proposées

Les niveaux d’effort sont indicatifs. Priorité à la fraîcheur des données et au diagnostic de connexion.

| À planifier | Intérêt | Effort |
|---|---|---|
| Dernière synchronisation réussie par compte | Élevé | Faible |
| Indicateur de données périmées après échec | Élevé | Faible |
| Diagnostic de connexion Azure par compte et source | Élevé | Moyen |
| Nouvelle tentative limitée aux rôles en échec d’un groupe | Élevé | Moyen |
| Diagnostic de synchronisation iCloud | Élevé | Moyen |
| Export CSV de l’historique | Moyen | Faible |
| Recherche globale multi-tenant | Moyen | Moyen |
| Mesure du temps de chargement | Moyen | Faible |

La confirmation effective de désactivation, d’intérêt élevé et d’effort estimé moyen, relève du correctif P1 de la version précédente.

## Versions suivantes — Maintenabilité

Conserver les acquis du projet, notamment AzPimCore partagé, les clients ARM et Graph séparés, le backend de démonstration, les services simulés, les tests de migration SwiftData et les révisions épinglées de MSAL et Sparkle. La CI couvre déjà compilation, tests, traductions et contrôles de publication.

[RoleStore](AzPim/Services/RoleStore.swift) concentre encore de nombreuses responsabilités malgré son découpage en extensions. Garder une façade observable pour les vues et extraire progressivement les traitements indépendants des plateformes à mesure que les parcours évoluent.

| Composant proposé | Responsabilité |
|---|---|
| AzPimCore / ActivationCoordinator | Activation, désactivation et prolongation |
| AzPimCore / RefreshCoordinator | Ordonnancement des rafraîchissements et gestion multi-compte |
| AzPimCore / PolicyCache | Validité des politiques et temporisation après échec |
| AzPimCore / RequestTracker | Suivi des demandes en attente et décisions |
| AzPimCore / HistoryService | Historique, conservation et statistiques |
| Application / RoleStore | État observable et coordination avec les vues |
| Application / NotificationScheduler | Intégration aux notifications du système |

- [x] Couvrir chaque comportement par des tests avant son extraction, puis vérifier la parité macOS et iOS.
- [x] Étendre les tests d’intégration aux erreurs partielles, aux changements de compte et aux conflits iCloud.
- [x] Suivre les temps de chargement dans la durée et documenter les diagnostics de synchronisation.

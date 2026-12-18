# Post-mortem — ORE-2042 : split-brain du cluster oreade-ha

**Date de l'incident** : 18/12/2026 · **Rédaction** : Imad Atouani (astreinte) · **Statut** : clos
**Format** : post-mortem sans coupable. Les personnes ont agi avec ce qu'elles savaient ; on corrige l'environnement.

> Contexte d'exercice : la panne a été injectée volontairement sur le lab (règle de pare-feu sur n2) pour éprouver la
> supervision et le runbook. Elle est analysée ici comme un incident de production.

## 1. Résumé

Une règle de pare-feu posée sur n2 a bloqué le trafic Corosync (UDP 5405) entre les deux nœuds du cluster. Chaque nœud
a cru l'autre mort et, faute d'arbitrage (pas de fencing, quorum à un seul vote), les deux ont porté la VIP et nginx en
même temps pendant environ 5 minutes. Zabbix l'a détecté en 9 s ; le lien a été rétabli sans redémarrage et le cluster
est revenu à un seul porteur.

## 2. Impact

| Élément | Valeur |
|---|---|
| Durée du split-brain | 10:28:54 → 10:34:08, environ **5 min 14 s** |
| Périmètre | tous les clients d'OréadeTrack : selon leur cache ARP, servis par n1 ou par n2 |
| Visibilité client | presque invisible : 1 sonde perdue à 10:28:54, puis environ 3 s de coupure à la reformation (10:34:05 → 10:34:08) |
| Données | aucune perte constatée (contenu statique, aucun dépôt dans `/uploads/` pendant l'incident). Avec des écritures, les deux nœuds auraient divergé : c'est le vrai risque de l'incident |
| Redondance | perdue pendant toute la durée : chaque nœud voyait l'autre hors ligne |

## 3. Chronologie

Heures de la journée du 18/12/2026. Chaque ligne est sourcée.

| Heure | Événement | Source |
|---|---|---|
| 10:28:25 | Début de la saisie de la règle nftables sur n2 (table `inet ore2042`, `udp dport 5405 drop` en entrée et en sortie) | `/root/chrono.log` de n2 |
| 10:28:48 | n1 : `[KNET] link: host: 2 link: 0 is down`, `host: 2 has no active links` | `journalctl -u corosync` (n1) |
| 10:28:49 | n2 : `[KNET] link: host: 1 link: 0 is down` ; les deux : `Token has not been received in 2250 ms` | `journalctl -u corosync` (n1, n2) |
| 10:28:50 | les deux : `A processor failed, forming new configuration: token timed out (3000ms), waiting 3600ms for consensus` | `journalctl -u corosync` |
| 10:28:54 | les deux forment une partition à un seul membre : `Members left`, `[QUORUM] Members[1]` ; Pacemaker : `Node … state is now lost`, `Stonith/shutdown of node n2 was not expected`, `On loss of quorum: Ignore` | `journalctl -u corosync -u pacemaker` |
| 10:28:54.903 | le client perd une requête (`000`), puis est servi par **n2** à 10:28:55.449 (ARP gratuit de n2) | `/tmp/tp5-ORE-2042.log` |
| 10:29:00 | alerte **« cluster degrade »** (High), notifiée à 10:29:01 | Zabbix, `alerts.log` |
| 10:29:03 | alerte **« split-brain suspecte »** (Disaster), somme des porteurs = 2 | Zabbix, `alerts.log` |
| 10:30:15 | début du diagnostic (astreinte) | `~/chrono.log` (adm) |
| ~10:30:30 | trois points de vue : `arping` reçoit **deux MAC** pour la VIP, n1 et n2 se voient chacun seul avec le groupe Started | sorties conservées dans `tp5-ORE-2042.md` |
| 10:31:47 | bissection appartenance / réseau | `~/chrono.log` (adm) |
| 10:32:19 | `tcpdump` : n1 émet sur 5405, n2 reçoit mais n'émet rien ; `nft list ruleset` montre la table sur n2 | sorties conservées |
| 10:33:56 | correction : `nft delete table inet ore2042` sur n2 | `/root/chrono.log` de n2 |
| 10:34:03 | `A new membership (1.64) was formed. Members joined`, `[QUORUM] Members[2]: 1 2` | `journalctl -u corosync` |
| 10:34:05 | `oreade_vip might be active on 2 nodes (attempting recovery)` : Pacemaker arrête le groupe des deux côtés | `journalctl -u pacemaker` (n1) |
| 10:34:05.416 → 10:34:07.962 | 5 sondes `000` (redémarrage du groupe) | `/tmp/tp5-ORE-2042.log` |
| 10:34:08.502 | service rétabli, servi par n1 seul | `/tmp/tp5-ORE-2042.log` |
| 10:34:17 / 10:34:18 | « cluster degrade » puis « split-brain suspecte » **RESOLVED** | Zabbix, `alerts.log` |
| 10:34:57 | vérification : `connected` des deux côtés, une seule VIP, `arping` → une seule MAC | `~/chrono.log` (adm) et sorties |

Remarque : la ligne de 10:28:25 a été notée avant la saisie des commandes. Le lien est déclaré tombé à 10:28:48. Il n'y
a aucune trace horodatée de la pose de la règle elle-même (voir action 5).

## 4. Cause racine

**Cause déclenchante** : une règle nftables, posée à la main sur n2 et hors du code Ansible, qui jetait le trafic
Corosync (UDP 5405) en entrée et en sortie.

**Cause racine** : un cluster à deux nœuds **sans mécanisme d'arbitrage** (ni fencing, ni troisième votant), et des
changements sur les nœuds qui **peuvent être faits à la main sans passer par le code ni par une revue**. La règle a
déclenché l'incident ; l'architecture l'a transformé en split-brain.

Les cinq pourquoi :

1. **Pourquoi la VIP était-elle portée par deux nœuds ?** Parce que chaque nœud, ne recevant plus l'autre, l'a déclaré
   perdu et a gardé (n1) ou démarré (n2) le groupe `oreade_web`.
2. **Pourquoi un nœud seul a-t-il eu le droit de démarrer le service ?** Parce que `two_node: 1` donne le quorum à un
   seul vote et que `no-quorum-policy=ignore` laisse le cluster agir même sans quorum : chaque partition se croyait
   légitime (`partition with quorum` des deux côtés).
3. **Pourquoi rien ne les a départagés ?** Parce que `stonith-enabled=false` : aucun nœud n'a pu éteindre l'autre avant
   de prendre la ressource (`Stonith/shutdown of node n2 was not expected`), et il n'y a pas de troisième votant
   (qdevice) pour donner la majorité à un seul côté.
4. **Pourquoi ces réglages étaient-ils encore en place ?** Parce qu'ils ont été acceptés au TP2 comme choix de lab
   faute d'IPMI dans VirtualBox, sans exigence écrite « le split-brain doit être impossible » ni plan de remplacement
   avant la mise en service.
5. **Pourquoi une règle de pare-feu a-t-elle pu couper Corosync ?** Parce que le pare-feu des nœuds n'est pas géré par
   Ansible : les flux indispensables au cluster (UDP 5405, TCP 2224) ne sont documentés nulle part, et une modification
   manuelle n'est ni revue, ni tracée, ni détectée par `--check` (le rôle ne décrit pas nftables).

## 5. Détection

La supervision a vu l'incident **avant tout utilisateur** :
- « cluster degrade » (High) à 10:29:00, **6 s** après la perte des nœuds ;
- « split-brain suspecte » (Disaster) à 10:29:03, **9 s** après, grâce au déclencheur multi-hôtes
  `last(/n1/cluster.vip.local)+last(/n2/cluster.vip.local)<>1`.

Le contrôle client « Le service repond-il ? » est resté vert tout le long : la VIP répondait, par n2. Sans le
déclencheur qui additionne les porteurs, le split-brain serait passé pour un fonctionnement normal. Le délai entre la
coupure réelle du lien et la perte déclarée (environ 6 s : 2,25 s sans token, puis 3,6 s de consensus) vient de
Corosync, pas de Zabbix.

## 6. Ce qui a bien ou mal fonctionné

| Bien fonctionné | Mal fonctionné ou manqué |
|---|---|
| Détection en 9 s par un déclencheur conçu pour ce cas | L'alerte décrit un symptôme, pas la cause : il a fallu 2 min de diagnostic pour arriver au réseau |
| Runbook suivi : trois points de vue, `arping` (2 MAC), `tcpdump` sur 5405, `nft list ruleset` | Le contrôle client restait vert : la vue « service » seule ne voit pas un split-brain |
| Correction dans le bon ordre (cause d'abord), **sans redémarrage**, Pacemaker a réglé le double démarrage seul | Aucune trace de la pose de la règle (pas d'audit des changements de pare-feu) |
| Chronologie tenue en direct dans les trois terminaux | Bruit dans Zabbix (alertes du modèle Linux) à côté des vraies alertes |
| Vérification côté client et côté redondance (une seule MAC) | Rien n'empêche structurellement deux maîtres : pas de fencing, pas de qdevice |

## 7. Actions correctives

| # | Action | Type | Propriétaire | Échéance |
|---|---|---|---|---|
| 1 | Ajouter un **qdevice** (corosync-qnetd sur adm) pour donner un troisième vote et supprimer `two_node` / `no-quorum-policy=ignore` | Technique | Imad (exploitation) | J+7 (bonus TP5) |
| 2 | Mettre en place un **fencing réel** en production (`fence_ipmilan` ou fencing par l'hyperviseur) et passer `stonith-enabled=true` | Technique | Équipe infrastructure | avant la mise en production chez la métropole |
| 3 | Gérer le **pare-feu des nœuds par Ansible** (rôle qui autorise UDP 5405, TCP 2224, 80, 10050), pour que `--check` détecte toute règle manuelle | Technique | Imad | J+14 |
| 4 | Superviser l'**appartenance Corosync** (`corosync-cfgtool -s` sans `disconnected`) et journaliser les changements nftables (auditd) | Technique | Imad | J+7 |
| 5 | **Processus de changement** : aucune modification à la main sur un nœud du cluster ; tout passe par le dépôt Ansible avec un ticket et une relecture, et les flux du cluster sont documentés dans le runbook | Organisationnelle (non technique) | Responsable d'exploitation Oréade | J+30 |
| 6 | **Exercice mensuel** de split-brain sur le lab avec le runbook, pour former l'astreinte | Organisationnelle (non technique) | Responsable d'exploitation | premier exercice J+30 |

## 8. Leçons pour l'architecture répartie

- **Deux nœuds ne font pas une majorité.** Sans fencing ni troisième vote, une coupure du lien entre nœuds produit
  toujours deux maîtres : la redondance devient elle-même la source de l'incident.
- **Un split-brain est presque invisible pour le client** : le service répond. Il faut superviser la **cohérence** du
  cluster (combien de porteurs, qui voit qui), pas seulement sa disponibilité.
- **Réparer la cause avant de toucher aux ressources** : retirer la VIP ou redémarrer un nœud aurait masqué le problème
  ou l'aurait aggravé. Une fois le lien revenu, le cluster s'est réconcilié seul, au prix de 3 s de coupure.
- **Ce qui n'est pas dans le code n'est pas contrôlé** : la règle était hors d'Ansible, donc invisible pour `--check`.

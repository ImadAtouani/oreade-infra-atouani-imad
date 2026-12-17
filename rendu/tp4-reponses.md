# Lot 3 — Réponses (supervision du service réparti)

## Ce qui est supervisé

| Hôte Zabbix | Item | Clé | Intervalle | Ce qu'il mesure |
|---|---|---|---|---|
| Zabbix server (adm) | VIP OreadeTrack - service HTTP | `net.tcp.service[http,192.168.56.100,80]` (simple check) | 10 s | la VIP répond en HTTP, vue de l'extérieur du cluster comme un client |
| n1, n2 | Cluster - noeuds en ligne | `cluster.nodes.online` (UserParameter) | 15 s | nombre de nœuds Pacemaker en ligne vus par ce nœud (attendu 2) |
| n1, n2 | Cluster - porte la VIP | `cluster.vip.local` (UserParameter) | 15 s | 1 si ce nœud porte la VIP, 0 sinon |

| Déclencheur | Sévérité | Expression |
|---|---|---|
| OreadeTrack : la VIP ne repond plus (service coupe pour les clients) | Disaster | `max(/Zabbix server/net.tcp.service[http,192.168.56.100,80],#2)=0` |
| OreadeTrack : cluster degrade (un noeud hors ligne, plus de redondance) | High | `last(/n1/cluster.nodes.online)<2 or last(/n2/cluster.nodes.online)<2` |
| OreadeTrack : split-brain suspecte (VIP portee par 0 ou 2 noeuds) | Disaster | `last(/n1/cluster.vip.local)+last(/n2/cluster.vip.local)<>1 and nodata(/n1/cluster.vip.local,60s)=0 and nodata(/n2/cluster.vip.local,60s)=0` |

Notification : type de média `Fichier alerts.log` (script `notify-file.sh`), envoyé à Admin (`astreinte`) par l'action
`Oreade - astreinte`, limitée aux événements dont le nom contient `OreadeTrack` pour ne pas noyer l'astreinte sous les
déclencheurs du modèle Linux.

## Test de bout en bout

| Heure | Événement | Source |
|---|---|---|
| 12:32:01 | `pcs resource disable oreade_web` sur n1 | terminal n1 |
| 12:32:16 | Problème « split-brain suspecte » (somme des porteurs = 0) | alerts.log, Problems |
| 12:32:17 | Problème « la VIP ne repond plus » (2 contrôles en échec) | alerts.log, Problems |
| 12:34:35 | `pcs resource enable oreade_web` sur n1 | terminal n1 |
| 12:34:44 | « la VIP ne repond plus » RESOLVED (durée 2 min 27 s) | alerts.log, Problems |
| 12:34:46 | « split-brain suspecte » RESOLVED (durée 2 min 30 s) | alerts.log, Problems |

Détection en 15 à 16 s. « Noeuds en ligne » est resté à 2 pendant tout le test : les machines allaient bien, c'est le
service qui était arrêté, donc « cluster degrade » ne s'est pas déclenché, ce qui est le comportement voulu.

## Les deux situations que détecte le déclencheur split-brain

Le déclencheur vérifie que la VIP est portée par **exactement un** nœud : `cluster.vip.local` de n1 + celui de n2 doit
valoir 1. Il se déclenche donc dans deux cas :

1. **Somme = 2 : deux nœuds portent la VIP en même temps.** C'est le vrai split-brain : le lien entre n1 et n2 est
   coupé, chaque nœud se croit seul et démarre la VIP. Les clients tombent sur l'un ou l'autre selon leur cache ARP,
   et si les deux écrivaient des données elles divergeraient.
2. **Somme = 0 : plus personne ne porte la VIP.** Le service n'est plus publié du tout (groupe arrêté, ressource en
   échec sur les deux nœuds, contrainte qui interdit les deux nœuds…). C'est le cas qu'on a provoqué au test avec
   `pcs resource disable` (valeurs 0 et 0 à 12:32:16, « Operational data: 0, 0 » dans alerts.log).

Les deux conditions `nodata(...,60s)=0` évitent un faux split-brain : si un nœud est éteint brutalement, Zabbix garde sa
dernière valeur (1) alors que l'autre prend la VIP (1), la somme vaudrait 2 alors qu'il n'y a qu'un porteur. Le
déclencheur ne juge donc que si les deux nœuds envoient encore des données ; la perte d'un nœud est couverte par
« cluster degrade ».

## Différence entre `enabled` de l'agent et `enabled` de nginx

- **L'agent Zabbix est `enabled`** (démarré au boot par systemd) sur n1 et n2 : il doit tourner en permanence sur
  **les deux** nœuds, actif et passif, sinon on ne voit plus l'état du nœud passif, et c'est justement lui qui dit
  si la redondance existe encore. Il ne dépend pas du rôle du nœud dans le cluster.
- **nginx est `disabled`** sur n1 et n2 : il ne doit jamais être démarré par systemd, parce que c'est Pacemaker qui
  décide sur quel nœud il tourne (groupe `oreade_web`, après la VIP). S'il démarrait au boot, il tournerait sur les deux
  nœuds hors du contrôle du cluster.

Autrement dit : l'agent est une sonde qui doit toujours être là, nginx est une ressource du cluster qui ne doit être
que là où Pacemaker l'a placée. Le rôle `monitoring` met `enabled: true` sur l'agent, le rôle `web` met
`enabled: false` sur nginx.

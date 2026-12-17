# Lot 4.1 — Contrôle conçu : « Servez-vous bien la bonne version de l'application ? »

## 1. La question et pourquoi elle compte

Nos trois déclencheurs du lot 3 disent si la VIP répond, si le cluster a ses deux nœuds et si la VIP a un seul porteur.
Aucun ne dit **ce que** le client reçoit. Le contrôle `net.tcp.service[http,...]` passe dès que quelque chose répond en
HTTP : un nœud qui sert une ancienne version reste « tout vert ».

Dans un service réparti, ce cas est fréquent : chaque nœud a sa propre copie de la configuration et du contenu. Une
modification manuelle sur un seul nœud, une mise à jour interrompue au milieu d'un rolling update, ou un nœud resté en
retard qui récupère la VIP après une bascule, et le client voit une autre version que celle annoncée, sans aucune panne
visible. C'est une dérive de configuration, exactement le problème qu'Ansible devait régler au TP3 : ce contrôle vérifie
en continu, du point de vue client, que la dérive n'est pas arrivée jusqu'au service publié.

## 2. Item et déclencheur

| Élément | Valeur |
|---|---|
| Hôte | Zabbix server (adm, en dehors du cluster : vue client) |
| Item | `VIP OreadeTrack - version servie`, clé `oreade.vip.version` |
| Type | HTTP agent, URL `http://192.168.56.100/`, code attendu `200`, *Retrieve mode* = Headers |
| Prétraitement | expression régulière `X-App-Version: ([0-9.]+)` → `\1` |
| Type d'information / intervalle | Character, toutes les 30 s |
| Version attendue | macro d'hôte `{$OREADE_VERSION}` = `1.1` (une seule valeur à changer à chaque mise en production) |
| Déclencheur | `OreadeTrack : la VIP ne sert pas la version attendue ({$OREADE_VERSION}), version servie : {ITEM.LASTVALUE}` |
| Expression | `last(/Zabbix server/oreade.vip.version)<>"{$OREADE_VERSION}"` |
| Sévérité | **Average** |

**Justification de la sévérité** : le client est servi, le service n'est pas coupé (la coupure est déjà couverte par le
déclencheur Disaster de la VIP). Mais il reçoit une version incohérente, ce qui peut casser des fonctions ou ne pas
correspondre à ce qui a été livré. C'est à traiter dans l'heure, pas à réveiller l'astreinte comme une coupure totale :
Average, entre « Warning » (à regarder un jour) et « High » (la redondance est perdue).

Le nom contient `OreadeTrack` : l'action `Oreade - astreinte` le notifie dans `alerts.log` sans autre réglage.

## 3. Preuve de fonctionnement

| Heure | Action / observation | Source |
|---|---|---|
| 12:50:55 | Sur n1 (porteur de la VIP) : `X-App-Version "1.1"` remplacé par `"1.0"` à la main dans `sites-available/oreade`, `systemctl reload nginx` | terminal n1 |
| 12:51:19 | Problème levé : « la VIP ne sert pas la version attendue (1.1), version servie : 1.0 », Average | alerts.log, capture `11-lot4-alerte-version-1.0.png` |
| 12:51–12:54 | « Le service repond-il ? » reste à 1 : sans ce contrôle, tout était vert | tableau de bord |
| ~12:53 | `ansible-playbook site.yml --check --diff --limit n1` montre `- "1.0"` / `+ "1.1"`, puis `ansible-playbook site.yml --limit n1` corrige (changed=2 : fichier + rechargement nginx) | terminal adm |
| 12:54:19 | « Resolved in 3m 0s » | alerts.log |

Détection en 24 s, correction par le code, pas à la main.

## 4. Risque de faux positif et comment le limiter

- **Mise à jour légitime** : pendant un rolling update, le service passe volontairement de 1.1 à 1.2 et l'alerte se
  déclencherait. Parade : changer la macro `{$OREADE_VERSION}` au début de la procédure de mise en production, et
  poser une période de maintenance Zabbix sur la fenêtre de déploiement. La macro évite de toucher au déclencheur.
- **VIP indisponible** : l'item ne reçoit plus de valeur (code différent de 200) et le déclencheur garde son état
  précédent, il ne crie pas à tort. La coupure est signalée par le déclencheur Disaster de la VIP, pas par celui-ci :
  pas de double alerte pour la même cause.
- **Limite connue** : si l'en-tête disparaît complètement, le prétraitement échoue et l'item passe « non supporté »
  sans lever ce déclencheur. On pourrait ajouter `or nodata(/Zabbix server/oreade.vip.version,5m)=1` pour le couvrir,
  au prix d'un doublon avec l'alerte de VIP en cas de coupure.
- **Un seul nœud contrôlé** : on teste la version servie par la VIP, donc par le nœud actif. Un nœud passif en retard
  n'est vu qu'au moment où il récupère la VIP (ou par `ansible-playbook site.yml --check`). C'est voulu : on supervise
  ce que voit le client.

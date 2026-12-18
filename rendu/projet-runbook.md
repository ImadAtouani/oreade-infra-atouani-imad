# Runbook d'astreinte — OréadeTrack

Pour le collègue d'astreinte qui connaît Linux mais pas ce lab. Une fiche par alerte Zabbix.

## Avant de commencer (à lire une fois)

| Machine | IP (réseau 192.168.56.0/24) | Rôle |
|---|---|---|
| adm | 192.168.56.10 | poste d'admin : Zabbix (http://192.168.56.10:8080), Ansible (`~/oreade-infra`) |
| n1 | 192.168.56.11 | nœud du cluster Pacemaker `oreade-ha` |
| n2 | 192.168.56.12 | nœud du cluster |
| VIP | 192.168.56.100 | l'adresse que les clients utilisent, portée par un seul nœud à la fois |

- Se connecter : `ssh oreade@192.168.56.10`, puis vers un nœud `ssh ansible@n1` (ou n2) et `sudo` sans mot de passe.
- Le service = le groupe Pacemaker `oreade_web` : la VIP puis nginx, toujours sur le même nœud. **nginx n'est jamais
  lancé à la main** : c'est Pacemaker qui le démarre (il est `disabled` dans systemd, c'est normal).
- Toute la configuration est dans le dépôt Ansible `~/oreade-infra` sur adm : on corrige par
  `ansible-playbook site.yml`, pas en éditant un fichier sur un nœud.
- **Règle d'or** : pas de redémarrage de VM ni de service « pour voir », pas de restauration de snapshot avant d'avoir
  la cause. Noter l'heure (`date`) avant chaque action importante.
- Ordre des vérifications (du client vers le système) : client → ressource cluster → appartenance/quorum → réseau →
  service local → système → conformité Ansible.
- Les problèmes Zabbix qui ne commencent pas par `OreadeTrack :` (`/etc/passwd has been changed`, `Number of installed
  packages has been changed`, `has been restarted`…) viennent du modèle Linux : ils ne préviennent pas l'astreinte et
  ne sont pas la cause d'une panne du service. Ne pas s'y arrêter.

## Signalement client sans alerte (« le site est en panne, mais tout est vert »)

*Ajouté après ORE-2041.* Un client se plaint alors que Zabbix ne montre aucun problème `OreadeTrack`.
1. **Ne pas croire le vert : reproduire.** Depuis adm : `curl -sv --max-time 3 http://192.168.56.100/` et
   `curl -s -o /dev/null -w '%{http_code}\n'` sur `/`, `/health`, `/uploads/`. Noter quels chemins échouent et le code.
2. Suivre ensuite la même bissection que la fiche « VIP ne repond plus » : cluster (`pcs status`, failcount), quorum,
   puis **service local sur le nœud actif** : `curl 127.0.0.1/` (le problème se reproduit-il en local ?) et
   `sudo tail /var/log/nginx/error.log` (droits, fichier absent, erreur de configuration).
3. Terminer par la conformité : `ansible-playbook site.yml --check --diff` montre une modification faite à la main.

Corriger par `ansible-playbook site.yml --limit <noeud>`, jamais par un `chmod` ou une édition à la main sur le nœud.
Puis signaler le trou de supervision : chaque « tout est vert » est un contrôle qui manque.

---

## Alerte : OreadeTrack : la VIP ne repond plus (service coupe pour les clients) — sévérité Disaster

**Ce que ça veut dire** : depuis adm, l'adresse du service ne répond plus en HTTP depuis au moins 20 secondes.
**Impact client probable** : service coupé.
**Premières vérifications** (dans l'ordre, résultat attendu si tout va bien) :
1. Client, depuis adm : `curl -sv --max-time 3 http://192.168.56.100/health` → `HTTP/1.1 200 OK` et `ok`. Puis
   `ip neigh show 192.168.56.100` → une adresse MAC, pas `FAILED`.
2. Ressource cluster : `ssh ansible@n1 sudo pcs status` → `Online: [ n1 n2 ]` et `oreade_vip` + `oreade_nginx`
   `Started` sur **un** nœud. Chercher `Stopped`, `disabled`, `FAILED`, et `sudo pcs resource failcount show`.
3. Contraintes : `sudo pcs constraint --full` → seule `location-oreade_web-n1-50` est normale ; une contrainte
   `cli-ban-…` ou `cli-prefer-…` est un reste d'une commande oubliée.
4. Quorum : `sudo corosync-cfgtool -s` → l'autre nœud `connected` ; `sudo pcs quorum status` → `Quorate: Yes`.
5. Service local sur le nœud qui porte la VIP : `sudo systemctl status nginx` (active), `curl -s 127.0.0.1/health` → `ok`,
   `sudo nginx -t` → `syntax is ok`.
6. Système : `df -h /` (pas plein), `sudo journalctl -p err --since '-30 min'`.

**Actions autorisées** sans escalade : `pcs resource cleanup oreade_web` après un échec compris ; `pcs resource enable
oreade_web` si le groupe a été désactivé ; `pcs resource clear oreade_web` pour une contrainte `cli-` restée en place ;
`ansible-playbook site.yml` depuis adm si `--check --diff` montre un écart. Vérifier après : `curl` → `ok` et alerte résolue.
**À ne surtout pas faire** : `systemctl start nginx` à la main (nginx hors contrôle du cluster), redémarrer une VM,
`pcs cluster stop --all`, restaurer un snapshot.
**Escalade** : responsable d'exploitation Oréade (niveau 2) si le service n'est pas rétabli au bout de 15 minutes, et
tout de suite si `pcs status` montre les deux nœuds OFFLINE.

---

## Alerte : OreadeTrack : la page d'accueil repond en erreur (code X) — sévérité High

*Fiche ajoutée après ORE-2041.* Item `oreade.vip.http.code` (code HTTP de `http://192.168.56.100/` vu depuis adm),
déclencheur `count(/Zabbix server/oreade.vip.http.code,2m,"ne","200")>=2`.

**Ce que ça veut dire** : le site répond, mais la page d'accueil renvoie une erreur (403, 404, 5xx) au moins deux fois
en deux minutes.
**Impact client probable** : service coupé pour les clients (ou un appel sur deux si l'erreur est intermittente), alors
que la VIP, le cluster et `/health` peuvent rester verts.
**Premières vérifications** :
1. Depuis adm, plusieurs fois : `curl -s -o /dev/null -w '%{http_code}\n' http://192.168.56.100/` → `200` à chaque
   fois. Erreur permanente ou une fois sur deux ? Quel nœud sert : `curl -sI … | grep -i x-served-by`.
2. Sur le nœud actif : `curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1/` (même code en local = problème
   du nœud, pas de la VIP) et `sudo tail -n 20 /var/log/nginx/error.log`.
3. Fichiers et configuration : `stat -c '%a %U:%G' /var/www/oreade/index.html` → `644 root:root` ; `sudo nginx -T`
   (une directive inconnue, un `return 503`, un `split_clients` ?).
4. Conformité depuis adm : `ansible-playbook site.yml --check --diff` → `changed=0` attendu.
5. *Ajouté après ORE-2043* — erreur **intermittente** (un coup sur deux) sur tous les chemins avec le cluster vert :
   chercher dans la configuration chargée `sudo nginx -T | grep -nE 'return|split_clients|limit_'`, comparer avec
   l'autre nœud (`grep` sur le même fichier) et dater la modification (`stat -c %y /etc/nginx/sites-available/oreade`).

**Actions autorisées** : `ansible-playbook site.yml --limit <noeud>` pour remettre l'état du dépôt ; vérifier ensuite
le code 200 et la résolution de l'alerte (elle se résout environ 2 minutes après la dernière erreur, durée de la
fenêtre du déclencheur).
**À ne surtout pas faire** : corriger à la main (chmod, édition de fichier) ; redémarrer nginx ou basculer « pour
voir » (le nœud passif a peut-être le même défaut, et on perd l'état à diagnostiquer).
**Escalade** : niveau 2 au bout de 15 minutes si le code n'est pas revenu à 200, ou tout de suite si Ansible ne trouve
aucun écart (cause inconnue).

---

## Alerte : OreadeTrack : cluster degrade (un noeud hors ligne, plus de redondance) — sévérité High

**Ce que ça veut dire** : un des deux serveurs ne fait plus partie du cluster ; le service tourne sur l'autre, sans filet.
**Impact client probable** : aucun pour l'instant (le service répond), mais la prochaine panne coupera le service.
**Premières vérifications** :
1. Client, depuis adm : `curl -s http://192.168.56.100/health` → `ok` (confirme que le service tient).
2. Ressource cluster, sur le nœud qui répond : `sudo pcs status` → quel nœud est `OFFLINE` ou `UNCLEAN`, et où tourne
   `oreade_web`.
3. Le nœud absent est-il joignable ? Depuis adm : `ping -c2 n2` (ou n1) et `ssh ansible@n2 hostname`. Dans VirtualBox :
   la VM est-elle allumée ?
4. S'il répond : `sudo systemctl status corosync pacemaker` → `active` ; `sudo corosync-cfgtool -s` → `connected`.
5. Journaux du survivant : `sudo journalctl -u corosync -u pacemaker --since '-30 min' | grep -iE 'lost|token|quorum'`.

**Actions autorisées** : rallumer la VM si elle a été éteinte ; `sudo systemctl start corosync pacemaker` sur le nœud
revenu si les services sont arrêtés ; vérifier ensuite `Online: [ n1 n2 ]`. Le service ne revient pas tout seul sur ce
nœud (stickiness) : c'est normal, ne pas le forcer.
**À ne surtout pas faire** : déplacer le service vers le nœud qui revient « pour équilibrer », arrêter le cluster sur le
nœud qui porte le service, désactiver la supervision.
**Escalade** : niveau 2 si le nœud n'est pas revenu dans le cluster au bout de 30 minutes (on vit sans redondance).

---

## Alerte : OreadeTrack : split-brain suspecte (VIP portee par 0 ou 2 noeuds) — sévérité Disaster

**Ce que ça veut dire** : la VIP doit être sur exactement un serveur ; elle est sur les deux (deux maîtres) ou sur aucun.
**Impact client probable** : 2 porteurs = données incohérentes et clients servis au hasard ; 0 porteur = service coupé.
**Premières vérifications** :
1. Combien de porteurs ? Sur n1 et sur n2 : `ip -4 addr show enp0s8 | grep 192.168.56.100`. Depuis adm, plusieurs
   fois : `ip neigh show 192.168.56.100` et `curl -sI http://192.168.56.100/ | grep -i x-served-by` (si la MAC ou le
   nœud change d'une fois à l'autre : deux porteurs). Si 0 porteur : suivre la fiche « VIP ne repond plus ».
2. Chaque nœud voit-il l'autre ? Sur n1 et n2 : `sudo pcs status` (chacun se croit seul : l'autre est `OFFLINE`) et
   `sudo corosync-cfgtool -s` (`disconnected`).
3. Le réseau entre les nœuds : `ping -c2` de n1 vers n2 ; `sudo nft list ruleset` (une règle qui bloque le trafic ?) ;
   `sudo timeout 20 tcpdump -ni enp0s8 udp port 5405` (aucun paquet de l'autre nœud = Corosync coupé).
4. `ip -br link` : l'interface `enp0s8` est-elle `UP` sur les deux nœuds ?

5. *Ajouté après ORE-2042* — preuve immédiate depuis adm :
   `sudo arping -c 4 -I enp0s8 192.168.56.100 | grep -oE '\[[0-9A-F:]+\]' | sort | uniq -c` → **une seule MAC**
   attendue ; deux MAC = deux porteurs.
6. *Ajouté après ORE-2042* — lire `tcpdump` : il montre les paquets entrants **avant** le pare-feu et les sortants
   **après**. Si un nœud reçoit les paquets 5405 de l'autre mais n'en émet aucun, le filtrage est sur ce nœud.

**Actions autorisées** : **d'abord réparer le lien** (retirer la règle de pare-feu, remettre l'interface) : le cluster
se reforme et Pacemaker ne garde qu'un porteur. Vérifier que la règle n'est pas persistante (`/etc/nftables.conf`).
**Une coupure de quelques secondes est normale** pendant la reformation (journal : `might be active on 2 nodes
(attempting recovery)`, Pacemaker arrête le groupe des deux côtés puis le redémarre sur un seul) : ne pas intervenir
pendant ce temps. Vérifier ensuite `Online: [ n1 n2 ]`, une seule VIP sur le réseau (arping : une seule MAC),
`curl` → `ok`. Si une ressource reste en échec après la reformation : `sudo pcs resource cleanup oreade_web`.
**À ne surtout pas faire** : redémarrer un nœud ou une VM (on perd les preuves et on risque d'aggraver),
`ip addr del` de la VIP à la main sans comprendre la cause, `pcs cluster stop --all`.
**Escalade** : niveau 2 **immédiatement** (incident Disaster, risque sur les données), en continuant le diagnostic.

---

## Alerte : OreadeTrack : la VIP ne sert pas la version attendue (1.1), version servie : X — sévérité Average

**Ce que ça veut dire** : le site répond, mais pas avec la version qui a été livrée.
**Impact client probable** : dégradé (ancienne version, fonctions incohérentes), pas de coupure.
**Premières vérifications** :
1. Depuis adm : `curl -sI http://192.168.56.100/ | grep -iE 'x-app-version|x-served-by'` → `X-App-Version: 1.1`, et
   quel nœud sert.
2. Sur chaque nœud : `ssh ansible@n1 "curl -sI 127.0.0.1 | grep -i x-app-version"` (puis n2) : lequel est en retard ?
3. Conformité, depuis adm : `cd ~/oreade-infra && ansible-playbook site.yml --check --diff` → l'écart apparaît
   (fichier modifié à la main ?).
4. Version attendue : `grep oreade_app_version group_vars/web.yml` et `git log --oneline -3` (une mise à jour est-elle en
   cours ? la macro `{$OREADE_VERSION}` dans Zabbix est-elle à jour ?).

**Actions autorisées** : `ansible-playbook site.yml --limit <noeud>` pour remettre l'état du dépôt (recharge nginx tout
seul) ; si la livraison est légitime, mettre à jour la macro `{$OREADE_VERSION}` de l'hôte Zabbix server.
**À ne surtout pas faire** : corriger le fichier nginx à la main sur le nœud (la dérive recommence), relancer nginx avec
systemctl, faire une bascule « pour voir ».
**Escalade** : responsable de l'application dans l'heure si la version attendue n'est pas claire ; niveau 2 si
l'écart revient après correction (quelqu'un modifie les nœuds à la main).

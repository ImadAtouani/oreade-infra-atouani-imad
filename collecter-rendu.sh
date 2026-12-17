#!/bin/bash
# Rendu du projet J4-J5 : collecte les fichiers de configuration du lab, vérifie le dossier rendu/,
# construit l'archive livraison/projet-<nom>-<prenom>.zip et commite le tout dans le dépôt.
#
# À lancer sur adm, en utilisateur oreade, depuis la racine du dépôt :
#   cd ~/oreade-infra && ./collecter-rendu.sh <nom> <prenom>
#
# - Rejouable : config/ et l'archive sont refaits à chaque passage (relancez-le après chaque modification).
# - Fichiers de n1/n2 lus par SSH avec le compte ansible du TP3 ; fichiers de adm lus par sudo
#   (le mot de passe de oreade est demandé une fois).
# - Aucun secret copié : les lignes de mot de passe sont masquées, la clé authkey de Corosync n'est pas lue.
# - Ne pousse rien : la commande git push est affichée à la fin.
set -u
[ $# -eq 2 ] || { echo "usage : $0 <nom> <prenom>"; exit 1; }
ID=$(printf '%s-%s' "$1" "$2" | tr 'A-Z ' 'a-z-' | tr -cd 'a-z0-9-')
racine=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "lancez ce script dans ~/oreade-infra (dépôt git)"; exit 1; }
cd "$racine" || exit 1
[ -d rendu ] || { echo "dossier rendu/ absent : créez-le et déposez-y vos documents (énoncé, « Rendu final »)"; exit 1; }
sudo true || { echo "sudo refusé sur adm"; exit 1; }

masque() { sed -E 's/^([[:space:]]*#?[[:space:]]*[A-Za-z_]*([Pp]assword|PSK)[A-Za-z_]*[[:space:]]*[=:]).*/\1 ***masque***/'; }
lire() { # hôte commande...  (adm : sudo local ; n1/n2 : ssh ansible@hôte sudo)
  local h=$1; shift
  if [ "$h" = adm ]; then sudo bash -c "$*"
  else ssh -o BatchMode=yes -o ConnectTimeout=5 "ansible@$h" "sudo bash -c '$*'"; fi
}
copie() { # hôte fichier
  local dest=config/$1$2
  mkdir -p "$(dirname "$dest")"
  lire "$1" "cat $2" 2>/dev/null | masque > "$dest"
  if [ -s "$dest" ]; then echo "  ok      $1:$2"; else rm -f "$dest"; echo "  absent  $1:$2"; fi
}
sortie() { # hôte fichier-de-sortie commande
  local h=$1 f=config/$1/$2; shift 2
  { echo "\$ $*"; lire "$h" "$* 2>&1"; } | masque > "$f"
  echo "  ok      $h: $* > $f"
}

echo "== Fichiers de configuration"
rm -rf config && mkdir -p config/adm config/n1 config/n2
for f in /etc/hosts /etc/network/interfaces /etc/zabbix/zabbix_server.conf /etc/zabbix/zabbix_agent2.conf \
         /etc/zabbix/nginx.conf /usr/lib/zabbix/alertscripts/notify-file.sh /var/log/zabbix/alerts.log \
         /home/oreade/watch-vip.sh; do
  copie adm "$f"
done
for h in n1 n2; do
  for f in /etc/hosts /etc/network/interfaces /etc/corosync/corosync.conf /etc/nginx/nginx.conf \
           /etc/nginx/sites-available/oreade /var/www/oreade/index.html /etc/zabbix/zabbix_agent2.conf \
           /etc/zabbix/zabbix_agent2.d/oreade-cluster.conf /etc/sudoers.d/zabbix-cluster; do
    copie "$h" "$f"
  done
done

echo "== État du cluster et du service"
sortie n1 pcs-config.txt pcs config
sortie n1 pcs-constraint.txt pcs constraint --full
for h in n1 n2; do
  sortie "$h" pcs-status.txt pcs status --full
  sortie "$h" quorum.txt "corosync-cfgtool -s; corosync-quorumtool -s"
  sortie "$h" ip-addr.txt ip -4 -br addr
done
sortie adm etat-final.txt "curl -s --max-time 3 http://192.168.56.100/health; echo; date '+%F %T'"
{ echo '$ git log --oneline'; git log --oneline; } > config/adm/git-log.txt
{ echo '$ ansible-playbook site.yml --check'; ansible-playbook site.yml --check 2>&1 | tail -6; } > config/adm/conformite-check.txt
echo "  ok      adm: git log, ansible-playbook site.yml --check"

echo "== Contrôle du dossier rendu/"
manque=0
for f in tp4-install.txt tp4-agents.txt tp4-alerts.log tp4-reponses.md projet-controle.md projet-runbook.md \
         tp5-ORE-2041.md tp5-ORE-2042.md tp5-ORE-2043.md tp5-postmortem-ORE-2042.md; do
  if [ -s "rendu/$f" ]; then echo "  ok      rendu/$f"; else echo "  MANQUE  rendu/$f"; manque=$((manque + 1)); fi
done
n=$(find rendu/captures -type f 2>/dev/null | wc -l)
echo "  $( [ "$n" -gt 0 ] && echo 'ok    ' || echo 'MANQUE') rendu/captures/ ($n fichier(s))"

echo "== Archive"
mkdir -p livraison
zip=livraison/projet-$ID.zip
python3 - "$zip" <<'PY'
import os, sys, zipfile
out = sys.argv[1]
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
    for base, dirs, files in os.walk("."):
        dirs[:] = sorted(d for d in dirs if d not in (".git", "livraison"))
        for f in sorted(files):
            p = os.path.relpath(os.path.join(base, f))
            z.write(p, os.path.join(os.path.basename(out)[:-4], p))
print(f"  {out} : {len(z.namelist())} fichiers, {os.path.getsize(out) // 1024} Ko")
PY
taille=$(du -m "$zip" | cut -f1)
[ "$taille" -lt 50 ] || echo "  ATTENTION : archive de $taille Mo, réduisez les captures (limite des forges : 100 Mo par fichier)"

echo "== Commit"
git add -A && git add -f rendu config livraison     # -f : le .gitignore du TP3 exclut *.log
git commit -qm "Rendu projet J4-J5 : $ID" && git log --oneline -1 || echo "  rien de nouveau à commiter"
[ "$manque" -eq 0 ] || echo "ATTENTION : $manque fichier(s) manquant(s) dans rendu/"
echo "Dernière étape : git push   (dépôt distant privé, formateur invité : voir l'énoncé)"

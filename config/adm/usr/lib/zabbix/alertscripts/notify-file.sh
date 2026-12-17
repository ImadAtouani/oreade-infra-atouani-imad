#!/bin/bash
# Notification Zabbix par fichier : une ligne par alerte dans /var/log/zabbix/alerts.log
# $1 = destinataire ({ALERT.SENDTO}), $2 = sujet ({ALERT.SUBJECT}), $3 = message ({ALERT.MESSAGE})
LOG=/var/log/zabbix/alerts.log
MSG=$(printf '%s' "$3" | tr '\r\n' '  ')
printf '%s | %s | %s | %s\n' "$(date '+%F %T')" "$1" "$2" "$MSG" >> "$LOG"

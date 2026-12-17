#!/bin/bash
# Sonde la VIP en boucle : heure, code HTTP (000 = echec), noeud qui repond.
URL="http://192.168.56.100/"
while true; do
    out=$(curl -s -o /dev/null -D - --max-time 0.4 -w 'CODE=%{http_code}' "$URL")
    code=$(echo "$out" | grep -o 'CODE=[0-9]*' | cut -d= -f2)
    srv=$(echo "$out" | grep -i '^X-Served-By' | awk '{print $2}' | tr -d '\r')
    echo "$(date +%T.%3N) ${code:-000} ${srv:--}"
    sleep 0.5
done

#!/bin/bash
# danran: アプリポート自動移転（再起動レス運用・2026-11-04）
#
# カーネルの TCP TIME_WAIT 回収が長期稼働で停止すると、現行ポートに残骸が蓄積して
# SYN 握りつぶし→「真っ暗」になる（2026-06-07 の障害）。根治は OS 再起動だが、
# 過去2回（8501→8601→8701）の実績どおり「次の空きポートへの移転」で実害は回避できる。
# このスクリプトはそれを自動化する: plist の PORT/DANRAN_PORT を書き換えて
# app/tunnel/health を bootout→bootstrap し、新ポートで health を確認して まさと に報告する。
#
# 呼び出しは health_watch.sh から launchctl submit 経由（独立ジョブ。health 自身を
# bootout しても巻き添えで死なないため）。手動実行も可: bash tools/port_migrate.sh
set -u
PATH=/usr/bin:/bin:/usr/sbin:/sbin
UID_=$(id -u)
LA="$HOME/Library/LaunchAgents"
PB=/usr/libexec/PlistBuddy
LOG=/tmp/danran_port_migrate.log
log(){ echo "$(date '+%m-%d %H:%M:%S') $*" >> "$LOG"; }

notify(){ # $1=title $2=body（bridge と同じ Web Push 経路。失敗しても移転自体は続行済み）
  cd "$HOME/danran" || return 0
  T="$1" B="$2" .bridge-venv/bin/python - << 'PYEOF' 2>/dev/null
import os, sys
sys.path.insert(0, "tools")
from ai_bridge import push_to_owner
push_to_owner(os.environ["T"], os.environ["B"])
PYEOF
}

CUR=$($PB -c "Print :EnvironmentVariables:PORT" "$LA/com.danran.app.plist" 2>/dev/null || echo 8701)
TW_CUR=$(netstat -an | grep "\.${CUR} " | grep -c TIME_WAIT)

# 次の候補: +100 ずつ。LISTEN 中でも残骸汚染済みでもないポートを選ぶ
NEW=$CUR
for _ in 1 2 3 4 5 6 7 8 9; do
  NEW=$((NEW+100))
  [ "$NEW" -gt 9901 ] && NEW=8201
  lsof -nP -iTCP:$NEW -sTCP:LISTEN >/dev/null 2>&1 && continue
  [ "$(netstat -an | grep "\.${NEW} " | grep -c TIME_WAIT)" -lt 50 ] && break
done
if [ "$NEW" = "$CUR" ]; then
  log "no free port found (cur=$CUR)"; notify "🏥 ポート移転失敗" "空きポートが見つからない。再起動が必要かも。"; exit 1
fi
log "migrate start: $CUR (TW=$TW_CUR) -> $NEW"

set_env(){ # $1=plist $2=key $3=value（EnvironmentVariables dict が無い plist にも対応）
  $PB -c "Set :EnvironmentVariables:$2 $3" "$1" 2>/dev/null && return 0
  $PB -c "Add :EnvironmentVariables:$2 string $3" "$1" 2>/dev/null && return 0
  $PB -c "Add :EnvironmentVariables dict" "$1" && $PB -c "Add :EnvironmentVariables:$2 string $3" "$1"
}
set_env "$LA/com.danran.app.plist"    PORT        "$NEW" || { log "plist edit failed (app)"; exit 1; }
set_env "$LA/com.danran.tunnel.plist" DANRAN_PORT "$NEW" || { log "plist edit failed (tunnel)"; exit 1; }
set_env "$LA/com.danran.health.plist" DANRAN_PORT "$NEW" || { log "plist edit failed (health)"; exit 1; }

# plist の env 変更は kickstart では反映されない。bootout→bootstrap で再読込する
for s in app tunnel health; do
  launchctl bootout "gui/$UID_/com.danran.$s" 2>/dev/null
  launchctl bootstrap "gui/$UID_" "$LA/com.danran.$s.plist" 2>>"$LOG"
done

# 新ポートで起動確認（Streamlit のコールドスタートを最大 120 秒待つ）
OK=0
for _ in $(seq 1 24); do
  sleep 5
  curl -s -o /dev/null -m 3 "http://127.0.0.1:${NEW}/_stcore/health" && { OK=1; break; }
done

if [ "$OK" = "1" ]; then
  log "migrate done: now on $NEW"
  rm -f /tmp/danran_health_alert
  notify "🚚 ポート引っ越し完了（対応不要）" "TCP残骸が溜まったので ${CUR}→${NEW} に自動移転したよ。danran は普通に使えてる。再起動は不要。"
else
  log "migrate FAILED: $NEW not healthy after 120s"
  notify "🏥 ポート移転失敗" "${CUR}→${NEW} に移したが応答なし。ssh mini で /tmp/danran_port_migrate.log と /tmp/danran_app.log を確認して。最終手段は再起動。"
  exit 1
fi

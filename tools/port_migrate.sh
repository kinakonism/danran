#!/bin/bash
# danran: アプリポート自動移転（再起動レス運用・2026-11-04）
#
# カーネルの TCP TIME_WAIT 回収が長期稼働で停止すると、現行ポートに残骸が蓄積して
# SYN 握りつぶし→「真っ暗」になる（2026-06-07 の障害）。根治は OS 再起動だが、
# 過去2回（8501→8601→8701）の実績どおり「次の空きポートへの移転」で実害は回避できる。
#
# 方式: ポートの単一の真実は ~/.danran_port ファイル。
#   run.py（起動時に読む）/ tunnel_run.sh（起動時に読む）/ health_watch.sh（毎tick読む）が
#   これを参照するので、移転は「ファイル更新 → app と tunnel を kickstart -k」だけで完結する。
#   plist の書き換えも bootout/bootstrap も不要（health 自身にも触らない）。
# ★ launchctl submit で起動してはいけない: submit ジョブは終了のたび launchd が自動再起動し
#   移転が無限ループする（2026-11-04 の事故）。health_watch.sh から同期実行される。
set -u
PATH=/usr/bin:/bin:/usr/sbin:/sbin
UID_=$(id -u)
PORT_FILE="$HOME/.danran_port"
LOG=/tmp/danran_port_migrate.log
log(){ echo "$(date '+%m-%d %H:%M:%S') $*" >> "$LOG"; }

# 多重起動ガード
LOCK=/tmp/danran_port_migrate.lock
if ! mkdir "$LOCK" 2>/dev/null; then log "skip: already running"; exit 0; fi
trap 'rmdir "$LOCK" 2>/dev/null' EXIT

# クールダウン: 直近6時間以内に移転していたら何もしない（連続移転＝別の異常のサイン）
MSTAMP=/tmp/danran_port_migrate_last
if [ -f "$MSTAMP" ] && [ $(( $(date +%s) - $(stat -f %m "$MSTAMP") )) -lt 21600 ]; then
  log "skip: cooldown (<6h since last migrate)"; exit 0
fi

notify(){ # $1=title $2=body（bridge と同じ Web Push 経路。失敗しても移転自体は続行済み）
  cd "$HOME/danran" || return 0
  T="$1" B="$2" .bridge-venv/bin/python - << 'PYEOF' 2>/dev/null
import os, sys
sys.path.insert(0, "tools")
from ai_bridge import push_to_owner
push_to_owner(os.environ["T"], os.environ["B"])
PYEOF
}

CUR=$(cat "$PORT_FILE" 2>/dev/null | tr -cd '0-9')
CUR=${CUR:-8701}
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
  log "no free port found (cur=$CUR)"
  notify "🏥 ポート移転失敗" "空きポートが見つからない。再起動が必要かも。"
  exit 1
fi

log "migrate start: $CUR (TW=$TW_CUR) -> $NEW"
touch "$MSTAMP"
echo "$NEW" > "$PORT_FILE"

launchctl kickstart -k "gui/$UID_/com.danran.app"    2>>"$LOG"
launchctl kickstart -k "gui/$UID_/com.danran.tunnel" 2>>"$LOG"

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
  # 新ポートで上がらない＝ポート以外の問題の可能性。元ポートに戻して様子を見る
  log "migrate FAILED: $NEW not healthy after 120s -> rollback to $CUR"
  echo "$CUR" > "$PORT_FILE"
  launchctl kickstart -k "gui/$UID_/com.danran.app"    2>>"$LOG"
  launchctl kickstart -k "gui/$UID_/com.danran.tunnel" 2>>"$LOG"
  notify "🏥 ポート移転失敗（${CUR}に戻した）" "${NEW} で応答が得られず元に戻した。ssh mini で /tmp/danran_port_migrate.log と /tmp/danran_app.log を確認して。"
  exit 1
fi

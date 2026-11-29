#!/usr/bin/env bash
# news-digest の手順8：その日のダイジェストを issue にし、HTML を artifact として添付する。
# 使い方: bash .claude/skills/news-digest/create-issue.sh YYYY-MM-DD
#   本文は .tmp/digest-issue-body.md（Markdown）から読む。終了時に削除する。
#   タイトルは profile.md の `## issue` 節の `- タイトル: ...` から作る（無ければ既定の書式）。
#   ラベルは digest に加え、同じ節の `- ラベル（<曜日>）: ...` のうちその日の曜日のものを付ける（無ければ digest だけ）。
# gh api を直接呼ぶと環境によって承認待ちで止まるため、この1本にまとめて .claude/settings.json で実行を許可している。
# 終了コード: 0 成功（issue URL を出力） / 1 issue 作成失敗 / 2 issue は作成済みで artifact 失敗（issue URL を出力）
set -euo pipefail

DATE="${1:-}"
if [[ ! "$DATE" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
  echo "usage: bash $0 YYYY-MM-DD" >&2
  exit 1
fi

cd "$(git rev-parse --show-toplevel)"

BODY_FILE=".tmp/digest-issue-body.md"
HTML_FILE="digests/${DATE:0:4}/${DATE:5:2}/$DATE.html"
trap 'rm -f "$BODY_FILE"' EXIT

for f in "$BODY_FILE" "$HTML_FILE"; do
  if [ ! -f "$f" ]; then
    echo "error: $f がありません" >&2
    exit 1
  fi
done

# issue のタイトル。profile.md の `## issue` 節の `- タイトル:` 行を書式とし、日付の置き換え文字を展開する。
# 置き換え文字: {yyyy} 年4桁 / {mm} 月2桁 / {dd} 日2桁 / {m} 月 / {d} 日。行が無い・空なら既定の書式。
DEFAULT_TITLE_FORMAT='今日のニュース：{yyyy}年{mm}月{dd}日'
TITLE_FORMAT=""
if [ -f profile.md ]; then
  TITLE_FORMAT=$(awk '
    /<!--/ { c = 1 }
    c { if (/-->/) c = 0; next }
    /^## / { s = ($0 ~ /^## issue[ \t]*$/); next }
    s && /^- タイトル(:|：)/ { sub(/^- タイトル(:|：)[ \t]*/, ""); sub(/[ \t\r]+$/, ""); print; exit }
  ' profile.md)
fi
[ -n "$TITLE_FORMAT" ] || TITLE_FORMAT="$DEFAULT_TITLE_FORMAT"
YYYY=${DATE:0:4}; MM=${DATE:5:2}; DD=${DATE:8:2}
TITLE=$TITLE_FORMAT
TITLE=${TITLE//\{yyyy\}/$YYYY}
TITLE=${TITLE//\{mm\}/$MM}
TITLE=${TITLE//\{dd\}/$DD}
TITLE=${TITLE//\{m\}/$((10#$MM))}
TITLE=${TITLE//\{d\}/$((10#$DD))}

# 曜日ごとのトピックラベル。profile.md の `## issue` 節の `- ラベル（月）: ...` 〜 `- ラベル（日）: ...` 行のうち、DATE の曜日のもの。
# 括弧は全角・半角、区切りは `:`・`：` のどちらでもよい。行が無い・空なら付けない（digest だけ）。祝日は見ない。
# Slack の GitHub アプリはチャンネルごとにラベル1つで絞り込めるので、トピックごとにチャンネルを分けるのに使う。
U=$(date -d "$DATE" +%u 2>/dev/null || date -j -f %F "$DATE" +%u 2>/dev/null || true)
WEEKDAYS=(月 火 水 木 金 土 日)
TOPIC_LABEL=""
if [[ "$U" =~ ^[1-7]$ ]] && [ -f profile.md ]; then
  TOPIC_LABEL=$(awk -v wd="${WEEKDAYS[$((U - 1))]}" '
    BEGIN { re = "^- ラベル(（|\\()" wd "(）|\\))[ \t]*(:|：)[ \t]*" }
    /<!--/ { c = 1 }
    c { if (/-->/) c = 0; next }
    /^## / { s = ($0 ~ /^## issue[ \t]*$/); next }
    s && $0 ~ re { sub(re, ""); sub(/[ \t\r]+$/, ""); print; exit }
  ' profile.md)
elif [ -z "$U" ]; then
  echo "warning: $DATE の曜日を求められなかったので、トピックラベルは付けません" >&2
fi
# GitHub のラベル名は50文字まで。長すぎると issue ごと作れなくなるので付けない。
if [ ${#TOPIC_LABEL} -gt 50 ]; then
  echo "warning: ラベル「$TOPIC_LABEL」は50文字を超えるので付けません" >&2
  TOPIC_LABEL=""
fi

R=$(git remote get-url origin | sed -E 's#\.git$##; s#.*[/:]([^/]+/[^/]+)$#\1#')

# 既にあれば 422 になるので無視する
gh api "repos/$R/labels" -f name=digest -f color=b45309 >/dev/null 2>&1 || true
LABEL_ARGS=(-f 'labels[]=digest')
if [ -n "$TOPIC_LABEL" ] && [ "$TOPIC_LABEL" != digest ]; then
  gh api "repos/$R/labels" -f name="$TOPIC_LABEL" -f color=0e7490 >/dev/null 2>&1 || true
  LABEL_ARGS+=(-f "labels[]=$TOPIC_LABEL")
fi

# ラベルは作成と同時に付ける（後から付けると、Slack のラベル絞り込みで opened の通知が流れないことがある）
if ! N=$(gh api "repos/$R/issues" -f title="$TITLE" -F body=@"$BODY_FILE" "${LABEL_ARGS[@]}" --jq .number); then
  echo "error: issue を作成できませんでした" >&2
  exit 1
fi
URL="https://github.com/$R/issues/$N"

if ! gh api -H "X-GitHub-Api-Version: 2026-03-10" "repos/$R/issues/$N/artifacts" \
  -f name="ダイジェスト $DATE" -F body=@"$HTML_FILE" -f type=embedded_html >/dev/null; then
  echo "$URL"
  echo "error: artifact を作成できませんでした（issue は作成済み）" >&2
  exit 2
fi

echo "$URL"

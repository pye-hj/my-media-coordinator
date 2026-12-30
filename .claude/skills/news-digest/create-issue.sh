#!/usr/bin/env bash
# news-digest の手順8：その日のダイジェストを issue にし、HTML を artifact として添付する。
# 使い方: bash .claude/skills/news-digest/create-issue.sh YYYY-MM-DD
#   本文は .tmp/digest-issue-body.md（Markdown）から読む。終了時に削除する。
#   タイトルは profile.md の `## issue` 節の `- タイトル: ...` から作る（無ければ既定の書式）。
#   ラベルは digest に加え、同じ節の `- ラベル（<曜日>）: ...` のうちその日の曜日のものを付ける（無ければ digest だけ）。
# gh api を直接呼ぶと環境によって承認待ちで止まるため、この1本にまとめて .claude/settings.json で実行を許可している。
# 終了コード: 0 成功（issue URL を出力） / 1 issue 作成失敗 / 2 issue は作成済みで artifact 失敗（issue URL を出力）
#   / 3 フィルタに拒否されたリンクを外して artifact を添付した（issue URL を出力し、外した URL を標準エラーに出す）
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

# issue を作る前の最新の番号（PR も含む。1件も無ければ 0）。作成の応答が欠けたときに、この実行で作られた issue を見分けるのに使う。
BEFORE=$(gh api "repos/$R/issues?state=all&sort=created&direction=desc&per_page=1" --jq '.[0].number // 0' 2>/dev/null) || BEFORE=""

# この実行で作られた issue（BEFORE より番号が大きく、タイトルが同じもの）の番号を出力する。無ければ何も出さない。
find_created_issue() {
  local try
  [[ "$BEFORE" =~ ^[0-9]+$ ]] || return 0
  for try in 1 2 3; do
    sleep 2 # 作成直後は一覧に出ないことがある
    gh api "repos/$R/issues?state=all&labels=digest&sort=created&direction=desc&per_page=20" \
      --jq '.[] | select(.pull_request == null) | "\(.number)\t\(.title)"' 2>/dev/null |
      T="$TITLE" B="$BEFORE" awk -F '\t' '
        $1 + 0 > ENVIRON["B"] + 0 && !n { t = $0; sub(/^[0-9]+\t/, "", t); if (t == ENVIRON["T"]) n = $1 }
        END { if (n) print n; exit !n }
      ' && return 0
  done
  return 0
}

# ラベルは作成と同時に付ける（後から付けると、Slack のラベル絞り込みで opened の通知が流れないことがある）
# issue ができていても、GitHub の応答が欠けて gh が失敗することがある（「unexpected end of JSON input」）。
# 番号を受け取れなかったときは、作り直さずに（二重になる）、できている issue を探して続ける。
N=$(gh api "repos/$R/issues" -f title="$TITLE" -F body=@"$BODY_FILE" "${LABEL_ARGS[@]}" --jq .number) || N=""
if [[ ! "$N" =~ ^[0-9]+$ ]]; then
  N=$(find_created_issue)
  if [ -z "$N" ]; then
    echo "error: issue を作成できませんでした" >&2
    exit 1
  fi
  echo "warning: issue 作成の応答を読めませんでしたが、issue #$N ができていたので続けます" >&2
fi
URL="https://github.com/$R/issues/$N"

# artifact の添付。コンテンツフィルタが「At or after line N ... a URL that isn't allowed」で拒否したときは、
# 送信用の写し（.tmp/）で N 行目以降の最初の外部リンクを外し（リンク文字は残す）、送り直す。
# 拒否されたときは何も投稿されないので、送り直しで artifact が重複することはない。コミット済みの HTML は変えない。
# どの URL が拒否されるかは事前に分からない（長い URL が拒否された例がある）ので、指摘された位置から1本ずつ外す。
ART_FILE=".tmp/digest-artifact-$DATE.html"
trap 'rm -f "$BODY_FILE" "$ART_FILE"' EXIT
cp "$HTML_FILE" "$ART_FILE"
REMOVED=()
MAX_REMOVE=10
while :; do
  if ERR=$(gh api -H "X-GitHub-Api-Version: 2026-03-10" "repos/$R/issues/$N/artifacts" \
    -f name="ダイジェスト $DATE" -F body=@"$ART_FILE" -f type=embedded_html 2>&1 >/dev/null); then
    break
  fi
  # 添付できていても応答が欠けることがあるので、失敗の扱いにする前に確かめる（送り直すと二重になる）
  COUNT=$(gh api -H "X-GitHub-Api-Version: 2026-03-10" "repos/$R/issues/$N/artifacts" --jq length 2>/dev/null) || COUNT=""
  if [[ "$COUNT" =~ ^[1-9][0-9]*$ ]]; then
    echo "warning: artifact 添付の応答を読めませんでしたが、添付はできていました" >&2
    break
  fi
  LINE=$(printf '%s\n' "$ERR" | sed -nE "s/.*At or after line ([0-9]+), the artifact contains a URL that isn't allowed.*/\1/p" | head -n 1)
  GONE=""
  if [ -n "$LINE" ] && [ ${#REMOVED[@]} -lt $MAX_REMOVE ]; then
    # N 行目以降で最初の <a href="http(s)://..."> を外し、外した URL を出力する（無ければ何も出さない）
    GONE=$(python3 - "$ART_FILE" "$LINE" <<'EOF'
import re, sys
path, line = sys.argv[1], int(sys.argv[2])
with open(path, encoding="utf-8") as f:
    text = f.read()
start = sum(len(l) for l in text.splitlines(keepends=True)[: max(line - 1, 0)])
m = re.compile(r'<a\s[^>]*?href="(https?://[^"]*)"[^>]*>(.*?)</a>', re.S).search(text, start)
if m:
    with open(path, "w", encoding="utf-8") as f:
        f.write(text[: m.start()] + m.group(2) + text[m.end():])
    print(m.group(1))
EOF
    )
  fi
  if [ -z "$GONE" ]; then
    printf '%s\n' "$ERR" >&2
    echo "$URL"
    if [ ${#REMOVED[@]} -gt 0 ]; then
      echo "error: リンクを ${#REMOVED[@]} 本外しても artifact を作成できませんでした（issue は作成済み）" >&2
    else
      echo "error: artifact を作成できませんでした（issue は作成済み）" >&2
    fi
    exit 2
  fi
  REMOVED+=("$GONE")
done

echo "$URL"
if [ ${#REMOVED[@]} -gt 0 ]; then
  echo "warning: コンテンツフィルタに拒否されたリンクを外して artifact を添付しました（コミット済みの HTML ではリンクのまま）:" >&2
  printf '  %s\n' "${REMOVED[@]}" >&2
  exit 3
fi

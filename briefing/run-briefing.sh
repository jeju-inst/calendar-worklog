#!/bin/bash
# 아침 브리핑 러너 — launchd(매 평일 08:30)가 호출한다.
#
# launchd는 최소 환경(PATH 거의 없음, 로그인 셸 미경유)으로 띄우므로 여기서 전부 세운다.
# 실측(2026-07-20, env -i 상태): monday·Slack·캘린더·mailskill·messages 5소스 모두 가용.
set -uo pipefail

REPO="$HOME/dev/calendar-worklog"
LOGDIR="$REPO/briefing/logs"
LOG="$LOGDIR/$(date +%Y-%m-%d).log"
TIMEOUT=900          # 15분. 넘으면 죽이고 실패로 본다.
# 본인 Slack UID 는 아래(cd 뒤)에서 env SLACK_SELF 또는 core/user-config.yaml 의 user.slack_user_id 로 정한다.

# launchd 최소 env 보정. mailskill(/opt/homebrew/bin)·claude(~/.local/bin) 둘 다 필요.
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export HOME="${HOME:-/Users/namun}"
export LANG="en_US.UTF-8"

mkdir -p "$LOGDIR"
exec >>"$LOG" 2>&1
echo "=== $(date '+%F %T %Z') 브리핑 시작 ==="

# 중복 발송 가드 — 여러 머신에 브리핑을 걸어두면 같은 DM 이 그만큼 온다.
# 담당 머신을 지정하면 나머지 머신은 스스로 빠진다. 설정 파일을 다른 머신에 복사해도
# 값이 따라오므로, 복사한 쪽에서 조용히 또 보내는 일이 없다.
#   설정: ~/.config/calendar-worklog/briefing.env 에  BRIEFING_HOST="studio"
#   (파일이 없거나 값이 비면 지금까지와 동일하게 그냥 돈다 — 1대만 쓰는 사람은 신경 쓸 것 없음)
BRIEFING_CONFIG="${BRIEFING_CONFIG:-$HOME/.config/calendar-worklog/briefing.env}"
set -a
[ -r "$BRIEFING_CONFIG" ] && . "$BRIEFING_CONFIG"
set +a
THIS_HOST=$(hostname -s)
if [ -n "${BRIEFING_HOST:-}" ] && [ "$BRIEFING_HOST" != "$THIS_HOST" ]; then
  echo "BRIEFING_SKIPPED: 이 머신($THIS_HOST)은 브리핑 담당이 아니다 (BRIEFING_HOST=$BRIEFING_HOST)"
  echo "=== $(date '+%F %T') 종료(담당 아님) ==="
  exit 0
fi

# 브리핑 전용 장기 토큰(claude setup-token 으로 발급)이 있으면 그걸로 인증한다.
# 이러면 사용자가 평소 쓰는 대화형 claude 로그인(OAuth 세션)이 만료돼도 브리핑은
# 자기 토큰으로 독립적으로 계속 돈다 — 2026-08-03 처럼 로그인 풀려 브리핑이 통째로
# 죽는 사고를 근본 예방한다. 토큰 파일이 없으면 기존 OAuth 세션으로 폴백(하위호환).
#   발급: `claude setup-token` → 출력 토큰을 아래 파일에 저장(chmod 600)
#   저장: ~/.config/calendar-worklog/claude-token
# 이 판정은 반드시 위 exec 리다이렉트 *뒤*에 있어야 한다 — 앞에 두면 어느 자격증명으로
# 돌았는지가 날짜별 로그에 안 남고 launchd stderr 로만 새서, 사후 추적이 불가능해진다.
CLAUDE_TOKEN_FILE="$HOME/.config/calendar-worklog/claude-token"
TOKEN_MODE=session   # session | dedicated — 실패 안내 문구를 가르는 값
if [ -r "$CLAUDE_TOKEN_FILE" ] && [ -s "$CLAUDE_TOKEN_FILE" ]; then
  export CLAUDE_CODE_OAUTH_TOKEN="$(cat "$CLAUDE_TOKEN_FILE")"
  TOKEN_MODE=dedicated
  echo "인증: 브리핑 전용 장기 토큰 사용(대화형 로그인과 독립)"
else
  echo "인증: 전용 토큰 없음 — 기존 OAuth 세션 사용(로그인 풀리면 같이 죽음). setup-token 권장."
fi

cd "$REPO" || { echo "FATAL: repo 없음 $REPO"; exit 1; }

for f in briefing/prompt.md core/prompt.md core/user-config.yaml; do
  [ -r "$f" ] || { echo "FATAL: 읽을 수 없음 $f"; exit 1; }
done

# 본인 DM 대상 UID — env(briefing.env 포함) 우선, 없으면 user-config.yaml 에서 뽑는다.
if [ -z "${SLACK_SELF:-}" ]; then
  SLACK_SELF=$(sed -nE "s/^[[:space:]]*slack_user_id:[[:space:]]*['\"]?([A-Z0-9]+).*/\1/p" core/user-config.yaml | head -1)
fi
[ -n "$SLACK_SELF" ] || { echo "FATAL: 본인 Slack UID 없음 — core/user-config.yaml 의 user.slack_user_id 또는 env SLACK_SELF 필요"; exit 1; }

# (오늘 할 일 링크는 canvas-sync.py 가 캔버스를 만든 뒤 스스로 DM 으로 보낸다 —
#  캔버스는 매일 새로 생성돼 URL 이 미리 정해지지 않으므로 프롬프트에 주입하지 않는다.)

# 최근 '오늘의 할 일' 캔버스 ID(최신순 3개). 모델이 이걸 slack_read_canvas 로 읽어
# **완료(- [x])된 항목**을 파악하고, 오늘 후보 중 이미 끝난 반복 항목을 재게시하지 않게 한다.
# (canvas-sync 가 아직 안 돌아 오늘 것은 로그에 없다 — 어제까지가 들어온다.)
RECENT_CANVASES=$(/usr/bin/python3 -c 'import json,os
try:
  log=json.load(open(os.path.expanduser("~/.config/calendar-worklog/todo-canvas-log.json")))
  print(",".join(reversed([e["canvas_id"] for e in log][-3:])))
except Exception: pass' 2>/dev/null || true)
CANVAS_HINT=""
[ -n "$RECENT_CANVASES" ] && CANVAS_HINT="- **이미 끝낸 반복 항목은 재게시 금지**: 최근 '오늘의 할 일' 캔버스 ID = \`$RECENT_CANVASES\`(최신순). 단계 G 블록을 내기 전에 \`slack_read_canvas\` 로 읽어 **완료(\`- [x]\`) 항목**을 모아라. 오늘 후보 중 그와 **본질적으로 같은 일**은 이미 끝났으니 블록에서 뺀다. 미완료(\`- [ ]\`)는 이월하지 말고(오늘 소스에 또 잡히면 그때 포함), 완료된 것만 억제한다. 커넥터를 못 읽으면 그냥 넘어간다."

# 수동 씨앗(seed) — 사용자가 직접 추가해 둔 오늘 할 일. 소스에 없어도 반드시 넣는다.
# 성공 발송 후 1회성으로 비운다(아래 SENT 경로).
SEED_FILE="$HOME/.config/calendar-worklog/todo-seed.txt"
SEED=$(/usr/bin/grep -vE '^\s*(#|$)' "$SEED_FILE" 2>/dev/null || true)
SEED_HINT=""
[ -n "$SEED" ] && SEED_HINT="- **사용자가 직접 추가한 오늘 할 일 — 소스 유무와 무관하게 단계 G 블록에 반드시 그대로 포함**(due/note 형식 유지):
$SEED"

# 프롬프트 조립: 브리핑 워크플로 + 사용자 설정(캘린더 ID 등)을 한 번에 먹인다.
# core/prompt.md 전체는 넣지 않는다 — 사후 기록 워크플로라 브리핑엔 불필요하고,
# 캘린더 쓰기 지침이 섞이면 "읽기 전용" 계약이 흐려진다.
PROMPT=$(cat <<EOF
$(cat briefing/prompt.md)

---

# user-config.yaml (본인 설정 — 캘린더 ID·근무시간·monday 보드 등)

\`\`\`yaml
$(cat core/user-config.yaml)
\`\`\`

---

# 실행 지시

지금 이 실행은 위 문서의 **무인 실행**이다. 사람이 보지 않는다.
- 오늘 날짜: $(date '+%Y-%m-%d (%a)') KST
- **먼저 단계 A-0(근무일 게이트)를 수행한다.** 오늘이 연가·휴가·공휴일 등 비근무일이면
  브리핑을 만들지 말고, DM도 보내지 말고, \`BRIEFING_SKIPPED: <사유>(<날짜>)\` 한 줄만
  남기고 즉시 종료한다. (건너뛴 구간은 복귀일 브리핑이 흡수하므로 유실되지 않는다.)
- 근무일이면 단계 A~F를 끝까지 수행하되, **DM을 직접 보내지 마라.** 완성된 DM 본문을
  표준출력에 \`BRIEFING_DM_START\` 와 \`BRIEFING_DM_END\` 두 줄 사이에 **그대로** 낸다.
  러너가 그 본문을 봇으로 본인 DM(Slack user \`$SLACK_SELF\`)에 발송한다. 마크다운은
  **Slack 형식**(\`*굵게*\`·\`_기울임_\`·\`• \` 불릿)을 쓴다(GitHub \`**\`는 깨진다).
- 캘린더는 위 config의 \`calendars\` 4개 + \`read_only_calendars\`를 **ID로 지정해** 조회한다.
  primary 캘린더만 보면 안 된다(비어 있다).
- 질문하지 말고, 확인 게이트 없이 진행한다. 애매하면 브리핑 본문에 "확인 필요"로 적는다.
- **본문 블록(+TODO 블록)은 이 실행의 마지막 출력이다.** 그 뒤에 도구를 부르지 마라 —
  \`smon done\` 같은 완료 사인을 하려면 본문을 내기 *전에* 해라. (2026-09-30 본문 뒤에
  사인을 부르고 "끝났다" 한 줄로 마쳐 본문이 유실된 적 있음.)
- **문자는 \`mcp__claude_ai_messages-mcp__*\` 를 먼저 써라.** 로컬 \`mcp__messages__*\`·\`msg\` 는
  launchd 실행에서 chat.db 권한이 없어 실패한다(실측: 로컬 FAIL / 원격 OK). 원격이 안 되면
  그때 로컬을 시도하고, 둘 다 안 되면 문자 섹션을 생략하고 그 사실만 적어라.
- 이 실행에서 너는 **아무것도 직접 쓰지 않는다**(발송조차 러너가 한다): 캘린더 생성/수정,
  메일 회신, monday 수정, 메시지 답장, Slack 발송 전부 금지. 유일한 산출은 표준출력 텍스트다.
$SEED_HINT
$CANVAS_HINT
- 상태 토큰(표준출력 한 줄):
  - 비근무일이면 \`BRIEFING_SKIPPED: <사유>\` 한 줄만 내고 종료(본문 블록 없이).
  - 캘린더조차 못 읽는 등 회복 불가 실패면 \`BRIEFING_FAILED: <사유>\` 한 줄.
  - **근무일 정상 실행에서는 위 \`BRIEFING_DM_START/END\` 본문 블록(+단계 G의 TODO 블록)을
    내는 것으로 충분하다. \`BRIEFING_SENT\`는 내지 마라** — 발송과 성공 판정은 러너가 한다.
  - \`SKIPPED\`/\`FAILED\` 두 토큰을 한 실행에 섞지 마라(러너가 상충으로 보고 실패 처리한다).
EOF
)

ALLOWED='Bash(mailskill:*),Bash(gw:*),Bash(msg:*),Bash(smon:*),Bash(date:*),mcp__claude_ai_Gmail__search_threads,mcp__claude_ai_Gmail__get_thread,mcp__claude_ai_monday_com__get_user_context,mcp__claude_ai_monday_com__get_board_items_page,mcp__claude_ai_monday_com__get_updates,mcp__claude_ai_monday_com__get_board_activity,mcp__claude_ai_monday_com__all_api_read,mcp__claude_ai_Google_Calendar__list_events,mcp__claude_ai_Google_Calendar__list_calendars,mcp__plugin_slack_slack__slack_search_public_and_private,mcp__plugin_slack_slack__slack_read_thread,mcp__plugin_slack_slack__slack_read_channel,mcp__plugin_slack_slack__slack_search_users,mcp__claude_ai_Slack__slack_read_canvas,mcp__claude_ai_messages-mcp__messages_threads,mcp__claude_ai_messages-mcp__messages_read,mcp__claude_ai_messages-mcp__messages_unread,mcp__messages__messages_threads,mcp__messages__messages_read,mcp__messages__messages_unread'

# perl alarm = macOS에 timeout(1)이 없어서 쓰는 대체
# C-b(2026-09-30): **stream-json 으로 받아 어시스턴트 텍스트를 전부 모은다.** 기본(text) 출력은
# 모델의 *마지막* 메시지만 내므로, 모델이 본문 블록을 낸 뒤 도구를 하나 더 부르고(9/30 실측:
# 글로벌 CLAUDE.md 의 `smon done` 완료 사인) "끝났다" 한 줄로 마치면 본문이 stdout 에서 통째로
# 사라졌다(트랜스크립트엔 멀쩡히 있었음). 성공이 모델의 마지막 한 줄에 걸려 있던 C-a 의 취약점이
# 다른 형태로 재발한 것 → 러너가 턴과 무관하게 텍스트를 이어붙여 근본 제거. 아래 판정 로직은
# 예전 text 모드 OUT 과 동일한 텍스트를 받으므로 그대로다. 원본 스트림(도구 결과 포함, 수백 KB)은
# 로그에 남기지 않는다 — 같은 내용이 ~/.claude/projects/<repo>/<session>.jsonl 에 이미 있다.
RAW=$(perl -e 'alarm shift; exec @ARGV' "$TIMEOUT" \
      claude -p "$PROMPT" --allowedTools "$ALLOWED" --output-format stream-json --verbose </dev/null 2>&1)
RC=$?
OUT=$(printf '%s\n' "$RAW" | /usr/bin/python3 "$REPO/briefing/stream-text.py")

echo "$OUT"
echo "--- claude rc=$RC ---"

# 결말은 셋 중 하나: 발송(성공) / 건너뜀(비근무일) / 실패.
# C-a(2026-09-07): **발송을 러너가 한다.** 모델은 DM 본문만 stdout(BRIEFING_DM_START/END)
# 에 내고, 러너가 봇으로 보낸다 — chat.postMessage 의 성공(ok+ts)이 성공의 **단일 근거**다.
# (예전엔 모델이 커넥터로 직접 보내고 러너는 모델이 낸 BRIEFING_SENT 토큰으로 성공을
#  판정했는데, 모델이 본문·DM 은 보내놓고 그 토큰을 빠뜨리자 성공한 브리핑이 '실패'로
#  오탐됐다. 성공 신호가 모델의 마지막 한 줄에 걸려 있던 게 근본 취약점 → 발송 자체를
#  러너로 옮겨 근본 제거.) 모델이 낼 상태 토큰은 SKIPPED(비근무일)/FAILED(회복불가)뿐.
KINDS=$(printf '%s\n' "$OUT" | /usr/bin/grep -oE 'BRIEFING_(SKIPPED|FAILED)' | sort -u)
# 모델이 낸 DM 본문 — 마커는 공백 허용해 관대하게 뽑는다. 러너가 이걸 봇으로 보낸다.
# 블록이 여러 번 나오면 **마지막 완결 블록만** 쓴다. stream-json 수집(#32)으로 어시스턴트
# 텍스트를 전부 모으게 되면서, 모델이 초안 블록을 냈다가 도구를 더 부르고 수정 블록을 다시 내면
# 두 블록이 이어붙어 DM 에 상충하는 본문이 두 번 실릴 수 있다. END 를 만난 블록만 채택하므로
# 마지막 블록이 안 닫혔으면 그 앞의 완결 블록으로 되돌아간다(#32 리뷰 P2).
BODY=$(printf '%s\n' "$OUT" | /usr/bin/awk '
  /^[[:space:]]*BRIEFING_DM_START[[:space:]]*$/ {f=1; buf=""; next}
  /^[[:space:]]*BRIEFING_DM_END[[:space:]]*$/   {if (f) {last=buf; f=0} next}
  f {buf = buf $0 "\n"}
  END {printf "%s", last}')
BODY_TRIM=$(printf '%s' "$BODY" | tr -d '[:space:]')

# 판정: 하드 실패(rc·모델 FAILED) → 비근무일 건너뜀 → 본문 있으면 러너 발송으로 성공/실패.
DECISION=""; FAILREASON=""; POST_OUT=""
if [ $RC -ne 0 ]; then
  DECISION=fail; FAILREASON="claude 비정상 종료 (rc=$RC — 타임아웃/크래시)"
elif printf '%s' "$KINDS" | /usr/bin/grep -q 'BRIEFING_FAILED'; then
  DECISION=fail; FAILREASON="모델 BRIEFING_FAILED: $(printf '%s' "$OUT" | /usr/bin/grep -oE 'BRIEFING_FAILED[^[:cntrl:]]*' | head -1)"
elif printf '%s' "$KINDS" | /usr/bin/grep -q 'BRIEFING_SKIPPED'; then
  DECISION=skipped
elif [ -z "$BODY_TRIM" ]; then
  DECISION=fail; FAILREASON="DM 본문 블록(BRIEFING_DM_START/END)이 없거나 비어 있음"
else
  # 러너가 봇으로 발송 — chat.postMessage ok+ts 가 성공의 단일 근거(모델 텍스트 파싱 없음).
  POST_OUT=$(printf '%s\n' "$BODY" | /usr/bin/python3 "$REPO/briefing/send-dm.py" --to "${SLACK_NOTIFY_TARGET:-$SLACK_SELF}" 2>&1); POST_RC=$?
  if [ "$POST_RC" -eq 0 ]; then
    DECISION=sent
  else
    DECISION=fail; FAILREASON="봇 DM 발송 실패 — $(printf '%s' "$POST_OUT" | tail -1)"
  fi
fi
[ -n "$POST_OUT" ] && printf '%s\n' "$POST_OUT"   # 발송 결과(ts/permalink) 로그에 남김

if [ "$DECISION" = fail ]; then
  echo "실패 감지 — 알림 발송 시도 (rc=$RC, 사유='$FAILREASON')"
  # 조용히 죽지 않는다. 브리핑이 '안 온 것'과 '실패한 것'을 구분할 수 있어야 한다.
  /usr/bin/osascript -e 'display notification "아침 브리핑 생성 실패 — 로그 확인" with title "calendar-worklog"' 2>/dev/null

  # 실패 원인이 claude 인증이면 그걸 특정해 알린다. 이게 제일 잦은 원인이고,
  # 브리핑뿐 아니라 claude 를 쓰는 루틴 전부가 같이 죽으므로 사람이 바로 조치해야 한다.
  # 단 **조치 방법이 인증 모드에 따라 다르다**: 전용 토큰으로 돌고 있었다면 /login 은
  # 대화형 세션만 고칠 뿐이고, 죽은 토큰 파일은 다음 실행에서 또 export 되어 브리핑은
  # 계속 실패한다. 그 경우엔 setup-token 재발급 + 파일 교체를 안내해야 한다.
  if printf '%s' "$OUT" | /usr/bin/grep -qiE 'OAuth session expired|Failed to authenticate|Invalid API key|not authenticated'; then
    if [ "$TOKEN_MODE" = dedicated ]; then
      MSG="⚠️ 아침 브리핑 실패 — *브리핑 전용 장기 토큰 만료/폐기로 추정*. \`/login\` 으로는 안 고쳐집니다(전용 토큰은 대화형 세션과 별개). 터미널에서 \`claude setup-token\` 재발급 후 \`~/.config/calendar-worklog/claude-token\` 을 새 토큰으로 교체하세요. (rc=$RC, $(date '+%F %T'))"
    else
      MSG="⚠️ 아침 브리핑 실패 — *claude 로그인(OAuth) 만료로 추정*. claude 를 쓰는 루틴이 전부 멈춥니다. 터미널에서 \`claude\` 실행 후 재로그인(/login) 필요. (rc=$RC, $(date '+%F %T'))"
    fi
  else
    MSG="⚠️ 아침 브리핑 실패 — ${FAILREASON:-원인 미상} (rc=$RC) — 로그 확인: $LOG ($(date '+%F %T'))"
  fi
  # 독립 경로(Slack Bot Token 직접, claude/codex/agy 무관)로 폰에 DM.
  # 감시 대상(claude)이 죽어도 이 경로는 산다. 알림마저 실패하면 로그에 남긴다.
  if ! /usr/bin/python3 "$REPO/briefing/notify.py" "$MSG" 2>>"$LOG"; then
    echo "!! 독립 알림(notify.py)도 실패 — Slack 토큰/네트워크 점검 필요"
  fi

  echo "=== $(date '+%F %T') 브리핑 실패 (rc=$RC) ==="
  exit 1
fi

if [ "$DECISION" = skipped ]; then
  echo "=== $(date '+%F %T') 비근무일 — 건너뜀 ($(printf '%s' "$OUT" | /usr/bin/grep -oE 'BRIEFING_SKIPPED[^[:cntrl:]]*' | head -1)) ==="
  /usr/bin/find "$LOGDIR" -name '*.log' -mtime +30 -delete 2>/dev/null
  exit 0
fi

# 여기 오면 DECISION=sent — 러너가 봇 DM 발송을 확인함(chat.postMessage ok+ts).
echo "=== $(date '+%F %T') 브리핑 완료 (봇 DM 발송 확인) ==="

# 오늘 할 일 캔버스 동기화 — 모델이 낸 TODO 블록을 뽑아 canvas-sync.py 로 넘긴다.
# 성공(SENT) 실행에서만 캔버스를 건드린다. 실패해도 브리핑 자체는 이미 성공이므로
# 여기서 죽지 않는다(비차단).
# 판정 기준은 "블록 내용이 있나"가 아니라 **"블록이 있나"** 다 — 할 일이 없는 날에도
# 모델은 빈 블록을 내게 되어 있고(prompt.md 단계 G), 그런 날에도 오래된 캔버스 프루닝 같은
# 유지보수는 돌아야 한다. 블록 자체가 없는 실행(건너뜀 등)만 조용히 지나간다.
# 본문과 같은 이유로 마지막 완결 블록만 쓴다 — 중복되면 캔버스에 할 일이 두 벌 들어간다.
# 마커는 **단독 줄만** 매치한다(본문 파서와 동일). 할 일 항목이 `TODO_LIST_START` 라는 글자를
# 품고 있으면(예: "이 파서 고치기" 같은 항목) 그 줄에서 버퍼가 비워져 앞서 모은 항목이
# 통째로 날아간다 — 출력 계약도 구분자를 단독 줄로 정의한다 (#33 리뷰 P2).
# 종료코드로 **완결 블록이 있었는지**를 같이 돌려준다. 블록이 TODO_LIST_END 로 닫히지 않으면
# 내용은 비는데 START 만 보고 동기화를 돌리면 "빈 동기화"가 성공으로 기록돼 잘린 사실이
# 묻힌다. 반대로 **명시적으로 빈 완결 블록**(할 일 없는 날)은 정상이므로 그대로 받는다.
TODO=$(printf '%s\n' "$OUT" | /usr/bin/awk '
  /^[[:space:]]*TODO_LIST_START[[:space:]]*$/ {f=1; buf=""; next}
  /^[[:space:]]*TODO_LIST_END[[:space:]]*$/   {if (f) {last=buf; got=1; f=0} next}
  f {buf = buf $0 "\n"}
  END {printf "%s", last; exit (got ? 0 : 1)}')
TODO_COMPLETE=$?
if [ "$TODO_COMPLETE" -eq 0 ]; then
  if printf '%s\n' "$TODO" | /usr/bin/python3 "$REPO/briefing/canvas-sync.py" >>"$LOG" 2>&1; then
    echo "오늘 할 일 캔버스 동기화 완료"
  else
    echo "!! 캔버스 동기화 실패 (브리핑 자체는 성공) — 로그 확인"
  fi
elif printf '%s\n' "$OUT" | /usr/bin/grep -qE '^[[:space:]]*TODO_LIST_START[[:space:]]*$'; then
  echo "!! TODO 블록이 TODO_LIST_END 로 닫히지 않음 — 캔버스 동기화 건너뜀 (브리핑 자체는 성공)"
else
  echo "TODO 블록 없음 — 캔버스 동기화 건너뜀"
fi

# 수동 씨앗 1회성 소비 — 브리핑에 실렸으므로 비운다(주석 헤더는 보존).
if [ -n "$SEED" ]; then
  /usr/bin/grep -E '^[[:space:]]*#' "$SEED_FILE" > "$SEED_FILE.tmp" 2>/dev/null && /bin/mv "$SEED_FILE.tmp" "$SEED_FILE"
  echo "수동 씨앗 소비(비움) 완료"
fi

# 로그는 30일치만 유지
/usr/bin/find "$LOGDIR" -name '*.log' -mtime +30 -delete 2>/dev/null
exit 0

#!/usr/bin/env bash
# feature-skill 훅 위임 — 이벤트 입력과 환경을 그대로 공용 런타임에 넘기고, 출력과 종료 코드를 그대로 돌려준다. 판정은 그 이벤트의 피처가 결속된 버전의 훅이 한다.
# 등록된 훅 경로마다 같은 파일을 둔다(파일 이름이 곧 훅 이름). 런타임을 업데이트해도 이 파일과 훅 등록은 바뀌지 않는다.
# 피처 요청의 dispatch 는 여기서 막는다 — 공용 런타임이 없거나 그 관리 명령·훅이 판정 없이 실패하면 Claude Code 는 그 호출을 그대로 진행한다.
store="${FEATURE_SKILL_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/feature-skill}"
name="${BASH_SOURCE[0]##*/}"
deny() { # 사유(따옴표·역슬래시 없는 글)
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"feature-skill: %s. 요청을 검증할 수 없어 dispatch 하지 않는다 — 요청은 PREPARED 그대로다. 원인을 고친 뒤 같은 feature-run 명령을 다시 실행한다."}}\n' "$1"
  exit 0
}
# 입력을 읽지 못하면 피처 dispatch 인지 가릴 수 없다 — 막는 쪽으로 본다
payload="$(cat)" || deny "훅 이벤트 입력을 읽지 못했다(exit $?)"

# jq 가 없어도 판정한다 — 문자열 값 안의 따옴표는 이스케이프되므로 아래 모양은 실제 키에만 맞는다.
before='"hook_event_name"[[:space:]]*:[[:space:]]*"PreToolUse"'
dispatch='"(prompt|message|content)"[[:space:]]*:[[:space:]]*"FEATURE-NATIVE-DISPATCH '
runtime=0; [ -x "$store/bin/feature-skill" ] && [ -f "$store/current/scripts/feature-skill.sh" ] && runtime=1
if ! [[ "$payload" =~ $before ]] || ! [[ "$payload" =~ $dispatch ]]; then
  [ "$runtime" = 1 ] || exit 0
  exec "$store/bin/feature-skill" hook "$name" <<< "$payload"
fi

[ "$runtime" = 1 ] || deny "이 기기에 공용 런타임이 없거나 기본 버전이 없다(FEATURE_SKILL_HOME 또는 ~/.local/share/feature-skill). feature-skill 을 설치한다"
# 끝의 표식이 출력 끝의 줄바꿈과 종료 코드를 명령 치환에서 지킨다.
# 피처 dispatch 의 판정은 exit 2(차단)이거나, exit 0 과 판정 JSON 하나다. 그 밖의 끝은 어디서 실패했든 판정이 아니다.
out="$("$store/bin/feature-skill" hook "$name" <<< "$payload"; printf '.%s' "$?")"
rc="${out##*.}"; out="${out%.*}"
[ "$rc" = 2 ] && { printf '%s' "$out"; exit 2; }
[ "$rc" = 0 ] || deny "공용 런타임의 관리 명령이나 훅이 판정 없이 실패했다(exit $rc, 사유는 훅 오류 출력). feature-skill status 로 기본 버전을 확인하고 rollback 이나 update 로 고친다"
# 판정은 JSON 값 하나이고 deny 나 allow 다. allow 는 그 호출의 dispatch 필드(Agent 는 prompt, SendMessage 는 message 나 content)만 요청 본문으로 바꾼 updatedInput 이다
# — 잘리거나 모양이 다르거나 다른 필드·빈 본문을 싣는 출력은 판정이 아니다. 이벤트와 출력을 한 입력으로 읽는다(이벤트가 JSON 이 아니어도 막는다)
command -v jq >/dev/null 2>&1 || deny "jq 가 없어 공용 런타임 훅의 판정을 검증할 수 없다. jq 를 설치한다"
verdict='length == 2 and (.[0] | type == "object") and (.[1] | type == "object" and (.hookSpecificOutput | type == "object"))
  and (.[0].tool_input as $in
    | (if (.[0].tool_input | type) != "object" then null
       elif .[0].tool_name == "Agent" then "prompt"
       elif .[0].tool_name == "SendMessage" then (if ($in.message | type) == "string" then "message" elif ($in.content | type) == "string" then "content" else null end)
       else null end) as $f
    | .[1].hookSpecificOutput
    | .hookEventName == "PreToolUse"
      and (.permissionDecision == "deny"
        or (.permissionDecision == "allow" and $f != null and (.updatedInput | type == "object")
          and (.updatedInput[$f] | type == "string" and test("\\S") and (startswith("FEATURE-NATIVE-DISPATCH ") | not))
          and ((.updatedInput | del(.[$f])) == ($in | del(.[$f]))))))'
if { printf '%s\n' "$payload"; printf '%s' "$out"; } | jq -se "$verdict" >/dev/null 2>&1; then printf '%s' "$out"; exit 0; fi
deny "공용 런타임의 훅이 이 dispatch 에 판정을 내지 않았다(exit 0, 출력이 deny 나 allow 판정 JSON 하나가 아니거나, allow 가 이 호출의 dispatch 필드에 요청 본문을 넣은 updatedInput 이 아니다). feature-skill status 로 기본 버전을 확인하고 rollback 이나 update 로 고친다"

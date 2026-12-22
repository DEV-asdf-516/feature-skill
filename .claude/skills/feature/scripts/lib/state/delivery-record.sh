#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/state/delivery-record.sh
# 전달 블록 기록 — 같은 실제 세션에 이미 실은 블록(kind·key·렌더링 바이트 sha)을 다시 싣지 않기 위한 최적화 상태.
# scripts/lib/bootstrap.sh 가 정해진 순서로 source 한다 — 직접 실행하지 않는다.
# 기록 형식(version 3): {version, calls:{label:{session_key, blocks:[{kind,key,sha}], withdrawn:[{kind,key}], issued, unit?}}, bases:{label: call|null},
#   sessions:{key:{session_id, call, compaction, runtime_id, generation, blocks:[{kind,key,sha}], extras}}}
# calls·bases 는 호출 전에(issue), sessions 는 세션 수용 뒤에만(accept) 쓴다. 다른 버전·읽을 수 없는 기록·자료형이 틀린 기록·없거나 바뀐 사본은 빈 계획(전문 전달)이다.
# calls 의 순서는 발행 순서다. issued 는 그 label 을 발행한 횟수, unit 은 워커 호출의 unit id(없을 수 있다). 사슬 복구(chain_recovery_discarded_request)만 이 셋을 읽어
#   버린 요청 뒤에 같은 unit 의 호출이 더 있었는지 본다 — 없거나 틀린 기록은 증명이 아니다. 그 밖의 어떤 게이트도 이 기록을 읽지 않는다. 사본은 $WORK_DIR/delivered/<sha12>.txt 에만 쓴다.
# 누적 기록(calls 는 호출마다 는다)은 명령행 인자로 넘기지 않는다 — 단일 인자 크기 한도(Linux 128KB)에 걸려 jq 가 실행되지 않는다.
# =============================================================
DELIVERY_RECORD_VERSION=3
# 기록은 최적화용 파생 상태다 — 문법만 맞고 자료형이 틀린 기록이 jq 오류로 실행을 막지 않게, 구조 전체를 보고 틀리면 없는 기록으로 다룬다. $v 가 필요하다.
DELIVERY_RECORD_VALID_JQ='
  def _dr_blk: type == "object" and (.kind | type) == "string" and (.key | type) == "string" and (.sha | type) == "string";
  def _dr_keyed: type == "object" and (.kind | type) == "string" and (.key | type) == "string";
  def record_valid: type == "object" and .version == $v
    and ((.calls // {}) | type == "object" and all(.[]; type == "object" and (.session_key | type) == "string"
          and (.blocks | type == "array" and all(.[]; _dr_blk)) and (.withdrawn | type == "array" and all(.[]; _dr_keyed))))
    and ((.bases // {}) | type == "object" and all(.[]; . == null or type == "string"))
    and ((.sessions // {}) | type == "object" and all(.[]; type == "object" and (.blocks | type == "array" and all(.[]; _dr_blk))));'

delivery_copy_put() { # text → stdout: 사본 경로
  local sha path
  sha="$(printf '%s' "$1" | sha256_stdin)" || return 1
  path="$WORK_DIR/delivered/${sha:0:12}.txt"
  if [ ! -f "$path" ] || [ "$(sha256_stdin < "$path")" != "$sha" ]; then
    mkdir -p "$WORK_DIR/delivered" && printf '%s' "$1" > "$path.tmp.$$" && mv "$path.tmp.$$" "$path" || return 1
  fi
  printf '%s' "$path"
}

delivery_record_plan() { # record session-key generation|'' blocks-json → stdout {base, omit[], changed[], withdrawn[], extras}
  local record="$1" key="$2" gen="$3" blocks="$4" sid acc entry sha path ok='[]'
  if ! sid="$(session_identity "$key")" || ! acc="$(session_last_accepted_label "$key")" \
    || ! entry="$(jq -c --arg k "$key" --argjson v "$DELIVERY_RECORD_VERSION" --arg sid "$sid" --arg acc "$acc" --arg rt "$(binding_runtime_id)" --arg gen "$gen" "$DELIVERY_RECORD_VALID_JQ"'
        select(record_valid) | .sessions[$k] // empty
        | select(type == "object" and .session_id == $sid and .call == $acc and .compaction == "false" and .runtime_id == $rt
                 and ($gen == "" or ((.generation // "") | tostring) == $gen))' "$record" 2>/dev/null)" \
    || [ -z "$entry" ]; then
    printf '%s\n' '{"base":null,"omit":[],"changed":[],"withdrawn":[],"extras":null}'
    return 0
  fi
  while IFS= read -r sha; do
    [ -n "$sha" ] || continue
    path="$WORK_DIR/delivered/${sha:0:12}.txt"
    [ -f "$path" ] && [ "$(sha256_stdin < "$path")" = "$sha" ] || continue
    ok="$(jq -c --arg s "$sha" '. + [$s]' <<< "$ok")" || return 1
  done < <(jq -r --slurpfile es <(printf '%s' "$entry") '$es[0] as $e | .[] | select(. as $b | any($e.blocks[]?; .kind == $b.kind and .key == $b.key and .sha == $b.sha)) | .sha' <<< "$blocks")
  jq -c --slurpfile es <(printf '%s' "$entry") --argjson ok "$ok" '
    $es[0] as $e | . as $cur
    | {base:$e.call,
       omit:[$cur[] | select(. as $b | any($e.blocks[]?; .kind == $b.kind and .key == $b.key and .sha == $b.sha) and any($ok[]; . == $b.sha)) | {kind, key, sha}],
       changed:[$cur[] | select(. as $b | any($e.blocks[]?; .kind == $b.kind and .key == $b.key)
                               and (any($e.blocks[]?; .kind == $b.kind and .key == $b.key and .sha == $b.sha) | not)) | {kind, key, sha}],
       withdrawn:[$e.blocks[]? | select(. as $x | any($cur[]; .kind == $x.kind and .key == $x.key) | not) | {kind, key}],
       extras:($e.extras // null)}' <<< "$blocks"
}

delivery_record_issue() { # record label session-key plan-json blocks-json [unit-id] → calls[label]·bases[label] 기록, 실은 블록의 사본
  local record="$1" label="$2" key="$3" plan="$4" blocks="$5" unit="${6:-}" current targets i text
  current="$(jq -c --argjson v "$DELIVERY_RECORD_VERSION" "$DELIVERY_RECORD_VALID_JQ"' select(record_valid)' "$record" 2>/dev/null)" || current=""
  [ -n "$current" ] || current='{}'
  # 전문으로 실은 블록은 모두 사본을 (다시) 쓴다 — 사본이 없어 전문으로 실은 블록이 다음 호출에서 다시 생략될 수 있게. native 재실행 pass 는 발행 때 계획을 쓰므로 계획이 바뀌지 않는다
  targets="$(jq -r --slurpfile p <(printf '%s' "$plan") '
      $p[0] as $p | to_entries[] | select(.value as $b | any($p.omit[]; .kind == $b.kind and .key == $b.key and .sha == $b.sha) | not) | .key' <<< "$blocks")" \
    || return 1
  for i in $targets; do
    text="$(jq -r --argjson i "$i" '.[$i].text' <<< "$blocks")" || return 1
    delivery_copy_put "$text" > /dev/null || return 1
  done
  jq -c '[.[] | {kind, key, sha}]' <<< "$blocks" \
    | jq --slurpfile cur <(printf '%s' "$current") --slurpfile p <(printf '%s' "$plan") --argjson v "$DELIVERY_RECORD_VERSION" --arg l "$label" --arg k "$key" --arg u "$unit" '
        . as $b | $p[0] as $p
        | $cur[0] | .version = $v | .calls = (.calls // {}) | .bases = (.bases // {}) | .sessions = (.sessions // {})
        | (.calls[$l] | if . == null then 0 else .issued // 1 end) as $issued | .calls |= del(.[$l])
        | .calls[$l] = {session_key:$k, blocks:[$b[] | select(. as $x | any($p.omit[]; .kind == $x.kind and .key == $x.key and .sha == $x.sha) | not)],
                        withdrawn:$p.withdrawn, issued:($issued + 1)} + (if $u == "" then {} else {unit:$u} end)
        | .bases[$l] = $p.base' > "$record.tmp" \
    && mv "$record.tmp" "$record"
}

# 최적화 기록이라 갱신에 실패해도 0 을 돌려준다 — 기록 손상이 호출자의 세션 수용·저널 동기화를 끊지 않게.
# 갱신하지 못하면 세션 항목의 call 이 원장의 마지막 수용 label 과 달라져 다음 계획은 전문 전달이다
delivery_record_accept() { # record session-key label compaction generation|'' [extras-json] → sessions[session-key] 갱신
  local record="$1" key="$2" label="$3" comp="$4" gen="$5" extras="${6:-null}" sid
  jq -e --argjson v "$DELIVERY_RECORD_VERSION" --arg l "$label" --arg k "$key" "$DELIVERY_RECORD_VALID_JQ"' record_valid and (.calls[$l] | type) == "object" and .calls[$l].session_key == $k' \
    "$record" >/dev/null 2>&1 || return 0
  sid="$(session_identity "$key")" || sid=""
  printf '%s' "$extras" | jq -e . >/dev/null 2>&1 || extras=null
  jq --arg k "$key" --arg l "$label" --arg sid "$sid" --arg comp "$comp" --arg gen "$gen" --arg rt "$(binding_runtime_id)" --argjson x "$extras" '
      (.sessions[$k] // null) as $prev | .calls[$l] as $c
      | (if ($prev | type) == "object" and $prev.session_id == $sid and $prev.compaction == "false" and $prev.runtime_id == $rt
            and (.bases[$l] // null) == $prev.call and ($gen == "" or (($prev.generation // "") | tostring) == $gen)
         then [$prev.blocks[]? | select(. as $o | any($c.withdrawn[]?; .kind == $o.kind and .key == $o.key) | not)] else [] end) as $kept
      | .sessions[$k] = {session_id:(if $sid == "" then null else $sid end), call:$l, compaction:$comp, runtime_id:$rt,
          generation:(if $gen == "" then null else $gen end),
          blocks:(if $sid == "" or $comp != "false" then []
                  else reduce $c.blocks[] as $b ($kept;
                    if any(.[]; .kind == $b.kind and .key == $b.key) then map(if .kind == $b.kind and .key == $b.key then $b else . end) else . + [$b] end) end),
          extras:$x}' "$record" > "$record.tmp" 2>/dev/null \
    && mv "$record.tmp" "$record" && return 0
  echo "[WARN] 전달 기록 수용 갱신 실패 — 이 세션의 다음 호출은 전문 전달: $record" >&2
  rm -f "$record.tmp"
  return 0
}

delivery_copies_state() { # plan-json → stdout: 생략 블록 사본마다 "sha:ok|missing" 한 줄(정렬)
  local sha path
  jq -r '.omit[].sha' <<< "$1" | sort -u | while IFS= read -r sha; do
    [ -n "$sha" ] || continue
    path="$WORK_DIR/delivered/${sha:0:12}.txt"
    if [ -f "$path" ] && [ "$(sha256_stdin < "$path")" = "$sha" ]; then echo "$sha:ok"; else echo "$sha:missing"; fi
  done
}

delivery_blocks_notice() { # plan-json blocks-json → stdout: 생략·철회 블록 안내
  jq -r --argjson p "$1" --arg dir "$WORK_DIR/delivered" '
    ([.[] | select(. as $b | any($p.omit[]; .kind == $b.kind and .key == $b.key and .sha == $b.sha))]
      | if length > 0 then
          ["[BLOCKS ALREADY DELIVERED IN THIS SESSION — same content fingerprint, so not resent. If you do not remember them or are unsure, read the copy before acting]"]
          + map("- \(.kind) \(.key) (sha \(.sha[0:12])): \($dir)/\(.sha[0:12]).txt")
        else [] end)
    + [$p.withdrawn[] | "[WITHDRAWN — \(.kind) \(.key) delivered earlier in this session no longer applies]"]
    | .[]' <<< "$2"
}

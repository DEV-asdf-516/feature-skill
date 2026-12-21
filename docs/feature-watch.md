# Feature Watch

이 Mac 에 등록한 프로젝트들의 피처 실행 상태를 메뉴 막대에서 보는 macOS 앱과, 같은 판정을 JSON 으로 내는 `feature-skill watch` 명령이다. 앱과 명령은 모두 읽기만 한다. 피처를 실행하거나, 답하거나, 재개하거나, 멈추거나, 반영하지 않는다.

## 구성

| 위치 | 역할 |
|---|---|
| `rust/crates/feature-watch-core` | 관찰 로직 전부: 프로젝트 등록부, worktree 찾기, 기록 읽기, 상태·시간·진행률 판정, 비용, 로그 꼬리, 알림 대상 판정. GUI 의존성이 없다 |
| `rust/crates/feature-watch` | 런타임 실행 파일. `feature-skill watch --json`, 러너·init 의 자동 등록이 이것을 부른다 |
| `apps/feature-watch` | Tauri 2 메뉴 막대 앱과, 그 안의 작은 HTTP 서버가 폰에 보내는 읽기 전용 페이지(`ui/mobile`). 자체 Cargo 작업 공간이고 `feature-watch-core` 를 경로로 쓴다 |

앱은 설치·업데이트·되돌리기와 따로 빌드한다. 앱이 없어도 런타임, 스모크, `feature-skill watch --json` 은 그대로 동작한다.

## 빌드와 설치

준비물은 macOS, 저장소의 Rust 도구 모음(`rust-toolchain.toml` 이 고정한다), Tauri CLI 2 다.

```bash
cargo install tauri-cli --version ^2 --locked
```

이 저장소에서 다음을 실행한다.

```bash
bash apps/feature-watch/scripts/check.sh     # 검사와 빌드만
bash apps/feature-watch/scripts/install.sh   # 검사·빌드 뒤 ~/Applications/Feature Watch.app 으로 복사
```

- `check.sh` 는 Tauri CLI 2 가 없으면 위 설치 명령을 알려 주고 실패한다. 있으면 `rust/` 의 `feature-watch` 를 릴리스로 빌드하고, 앱 크레이트의 fmt·clippy·테스트를 돌린 뒤 `cargo tauri build --bundles app` 으로 `apps/feature-watch/src-tauri/target/release/bundle/macos/Feature Watch.app` 을 만든다. 폰 페이지의 파일은 실행 파일 안에 들어가므로 따로 설치할 것이 없다. 테스트는 `127.0.0.1` 의 빈 포트와 47615 를 잠깐 열며 Tailscale 은 부르지 않는다. 모델도 부르지 않는다.
- `install.sh` 는 같은 검사와 빌드를 한 뒤 묶음을 `~/Applications/Feature Watch.app` 에 복사한다. 이전 사본은 교체한다.
- 전체 스모크(`tests/run-smokes.sh`)는 앱을 빌드하지 않는다. `feature-watch-core` 테스트는 `rust/` 작업 공간의 `cargo test` 로 돈다.

## 실행

```bash
feature-skill watch
```

어느 디렉터리에서 실행해도 설치된 앱(`dev.feature-skill.watch`)을 연다. 앱이 없으면 빌드·설치 순서를 출력하고 종료 코드 1 로 끝난다. Finder 에서 `Feature Watch.app` 을 열어도 된다. 처음 실행해도 메뉴 막대 아이콘이 자리 잡는 대로 그 아래에 목록을 연다. 3초 안에 자리 잡지 않으면 주 디스플레이의 오른쪽 위에 연다. 이미 실행 중이면 새로 띄우지 않고 기존 창을 연다. 실행 명령은 사용자 Applications 폴더의 설치본을 같은 앱 ID의 빌드 사본보다 우선한다.

- 메뉴 막대에 활동 기호 하나가 보인다. 답변이 필요한 피처나 오류가 있을 때만 그 개수가 옆에 붙는다.
- 아이콘을 누르면 그 아이콘이 있는 디스플레이 안에서 아이콘 바로 아래에 목록 창이 열린다. 처음 열 때도 같다. 아이콘을 다시 누르거나, Esc 를 누르거나, 다른 곳을 누르면 닫힌다. 닫아도 앱은 메뉴 막대에 남아 계속 지켜본다.
- 각 행에는 피처 이름과 프로젝트가 보이고, 브랜치가 러너의 기본 이름(피처 ID 그대로이거나 `feature/<피처 ID>`)이 아니면 그 브랜치도 함께 보인다(`hotfix/<피처 ID>` 처럼 접두사를 바꾼 브랜치는 보인다).
- 목록 맨 위에는 답변이 필요한 피처와 오류가 오래 기다린 순서로 온다. 나머지는 프로젝트 등록 순서, 시작 순서로 고정돼 있다. 질문 없는 문서 작업 대기(`NEED_DOCS`)는 강조·개수·알림 없이 일반 목록에 있다. 같은 상태에서도 새 Claude `AskUserQuestion`은 별도로 답변 필요로 표시하며, 질문 호출별로 한 번만 알린다.
- 행을 누르거나 Enter·Space 를 누르면 그 자리에서 펼쳐진다. 브랜치, 작업 위치(선택해 복사할 수 있다), 시작 시각, 상태 변경 시각, 마지막 활동, 런타임 버전, 상태 근거(원래 상태 코드 포함), 비용, 최근 로그가 나온다. 비용과 로그는 펼친 피처만 읽는다.
- 끝난 피처는 접힌 `최근 종료` 묶음에만 나온다.
- 오른쪽 위 `프로젝트` 에서 프로젝트를 추가하거나 연결 해제한다. 위쪽에는 연결된 프로젝트 수와 `프로젝트 추가` 버튼이 고정돼 있고, 그 아래에 프로젝트가 한 행씩 나온다. 목록이 길면 행만 스크롤된다. 연결된 프로젝트가 없으면 목록 창과 프로젝트 화면이 같은 연결 안내를 보여 준다. 연결 해제는 목록에서만 빠지며 저장소는 건드리지 않는다.
- `프로젝트 추가` 를 누르면 macOS 폴더 선택 창이 열리고, 원본 저장소를 고른다. 선택 창이 열려 있는 동안에는 목록 창이 닫히지 않는다. 선택 창을 취소하면 아무것도 바뀌지 않는다.
- 추가 결과는 하단 상태 표시줄 바로 위에 나온다. 새로 연결했는지, 다시 연결했는지, 이미 연결돼 있어 정보만 새로 고쳤는지 알려 주고 몇 초 뒤 사라진다. 실패하면 `[코드]` 와 원인, 다음에 할 일이 나오고, 닫거나 다시 시도하거나 문제가 풀릴 때까지 남는다.

| 코드 | 뜻과 다음에 할 일 |
|---|---|
| `PICKER_OPEN_FAILED` | 폴더 선택 창을 열지 못했다. 다시 시도한다 |
| `NOT_GIT_REPOSITORY` | 고른 폴더가 Git 저장소 안이 아니다. 원본 저장소 폴더를 고른다 |
| `PROJECT_PATH_MISSING` | 고른 폴더가 없어졌다. 위치를 확인하고 다시 고른다 |
| `PROJECT_UNREADABLE` | 고른 폴더를 읽을 수 없다. 폴더 권한을 확인한다 |
| `PROJECT_SAVE_FAILED` | 연결 정보를 저장하지 못했다. 저장 위치의 쓰기 권한을 확인한다 |
| `PROJECT_REFRESH_FAILED` | 프로젝트는 연결됐지만 목록을 갱신하지 못했다. `다시 불러오기` 를 누르면 목록만 다시 읽는다. 다음 관찰에서 목록에 나타나면 저절로 사라진다 |
| `PROJECT_ADD_FAILED` | 그 밖의 이유로 추가하지 못했다. 잠시 후 다시 시도한다 |

### 메뉴 막대 우클릭 메뉴

아이콘을 우클릭하면 메뉴가 뜬다.

| 항목 | 동작 |
|---|---|
| 알림 받기 | 켜면(기본은 꺼짐) 새로 생긴 답변 요청이나 오류마다 macOS 알림을 하나 보낸다. 켠 순간 이미 있던 대기는 보내지 않는다. 알림에는 피처 이름, 프로젝트, 고정 문구만 들어간다. 알림 권한이 없으면 알림 없이 목록만 동작한다. 설정을 저장하지 못하면 이전 설정을 유지하고 그 사실을 알린다 |
| 모바일 조회 | 켜면(기본은 꺼짐) 본인 폰에서 목록을 볼 수 있게 `127.0.0.1` 에 읽기 전용 서버를 연다. 앱을 다시 켜도 유지된다. 켜지 못하면 체크가 풀리고 이유를 알린다. 준비와 사용은 [폰에서 보기](#폰에서-보기) |
| 저장 위치 지정… | feature-skill 저장 위치(등록부가 있는 곳)를 폴더 선택 창으로 고른다. 다음 관찰부터 적용된다. 연결된 폰은 끊겼다가 새 위치의 목록을 받는다 |
| 종료 | 앱을 끝내고 지켜보기를 멈춘다 |

알림 설정은 저장 위치 아래 `<저장 위치>/watch/app-settings.json` 에 임시 파일과 이름 바꾸기로 저장된다. 앱 설정 디렉터리(`~/Library/Application Support/dev.feature-skill.watch/`)의 `settings.json` 에는 `저장 위치 지정…` 으로 고른 폴더만 저장된다(Finder 에서 연 앱은 셸 환경 변수를 받지 않기 때문이다). 모바일 조회 설정은 같은 디렉터리의 `mobile.json` 에 따로 저장된다.

### 저장 위치

등록부는 `<저장 위치>/watch/projects.json` 이다. 저장 위치는 다음 순서로 정한다.

1. 앱: `저장 위치 지정…` 으로 고른 폴더
2. `FEATURE_SKILL_HOME`
3. `${XDG_DATA_HOME:-$HOME/.local/share}/feature-skill`

Finder 나 Dock 에서 연 앱은 셸의 환경 변수를 받지 않는다. 셸에서 `FEATURE_SKILL_HOME` 을 바꿔 쓴다면 앱에서도 `저장 위치 지정…` 으로 같은 폴더를 고른다.

## 폰에서 보기

같은 Tailscale 계정으로 로그인한 본인 폰의 브라우저에서 목록을 읽기 전용으로 본다. 앱 안의 작은 HTTP 서버가 `127.0.0.1` 에서만 듣고, Tailscale Serve 가 그 앞에서 HTTPS 를 맡는다. 앱은 Tailscale, 네트워크, 잠자기 설정을 바꾸지 않으므로 Serve 연결과 접근 정책은 직접 한 번 설정한다.

### 처음 연결하기

1. 맥과 폰에 Tailscale 을 설치하고 같은 계정으로 로그인해 연결한다.
2. Tailscale 관리 화면(`https://login.tailscale.com/admin`)의 DNS 에서 MagicDNS 와 HTTPS Certificates 를 켠다. 인증서를 발급하면 맥 이름(`<맥 이름>.<tailnet>.ts.net`)이 공개 인증서 기록에 남는다.
3. 같은 관리 화면의 Access controls 에서 본인 기기끼리만 통하게 한다. 새 tailnet 의 기본 정책은 모든 기기 사이를 허용한다. 아래는 각 사용자가 자기 기기에만 접속하게 하는 예다. 다른 규칙이 더 넓게 허용하면 효과가 없으므로 기존 규칙과 함께 확인한다.

   ```json
   { "grants": [{ "src": ["autogroup:member"], "dst": ["autogroup:self"], "ip": ["*"] }] }
   ```

4. 메뉴 막대 아이콘을 우클릭해 `모바일 조회` 를 켠다. 체크 표시가 남으면 켜진 것이다. 이때 `tailscale status --json` 을 한 번 읽어 이 맥의 이름과 로그인을 저장한다.
5. 터미널에서 Serve 를 연결한다. `--bg` 로 연결하면 맥을 다시 켜도 남는다.

   ```bash
   tailscale serve --bg 47615
   tailscale serve status        # https://<맥 이름>.<tailnet>.ts.net 주소와 127.0.0.1:47615 가 보인다
   ```

6. 폰에서 Tailscale 을 켠 채 그 `https://` 주소를 연다. 홈 화면에 두려면 iPhone 은 Safari 의 공유 메뉴에서 `홈 화면에 추가`, Android 는 Chrome 메뉴에서 `홈 화면에 추가` 를 고른다.

`tailscale funnel` 은 쓰지 않는다. Funnel 은 주소를 인터넷 전체에 공개한다. 서버는 Funnel 로 들어온 요청을 거부하지만, 공개 자체를 하지 않는 것이 전제다. 공유기 포트도 열지 않는다.

### 화면과 갱신

목록의 순서, 단계, 비용 표시는 맥 창과 같다. 행을 펼치면 비용과 최근 기록 10건(시각, 단계, 상태)을 그때 한 번 읽는다. 다시 읽으려면 닫았다가 펼친다. 마지막 관찰에서 기록을 읽지 못했거나 어느 실행인지 구분할 수 없는 행은 펼쳐지지 않는다.

| 표시 | 뜻 |
|---|---|
| `마지막 확인 HH:MM:SS` | 연결돼 있고, 맥이 그 시각에 마지막으로 관찰했다 |
| `갱신 지연 · HH:MM 기준` | 연결은 살아 있지만 마지막 관찰이 150초보다 오래됐거나, `새로고침` 이 8초 안에 새 관찰을 받지 못했다 |
| `연결 끊김 · HH:MM 기준` | 연결이 끊겼거나 75초 동안 아무것도 오지 않았다. 목록은 그 시각의 것이다. 2초에서 60초까지 간격을 늘리며 다시 연결한다. 맥이 잠자거나 앱이 꺼졌거나 `모바일 조회` 가 꺼져도 이렇게 보인다 |
| `접근 거부됨` | 맥이 요청을 거부했다. 요청의 주소나 로그인이 저장된 값과 다르다. 자동으로 다시 연결하지 않는다. 맥 이름이나 Tailscale 계정을 바꿨다면 `모바일 조회` 를 껐다 켜서 다시 읽는다 |

폰이 연결돼도 맥의 관찰 주기는 그대로다. 맥 창이 닫혀 있으면 답변 요청이나 오류 같은 변화는 약 10초, 그 밖의 변화는 약 60초 안에 폰에 나타나고, 맥 창이 열려 있으면 2초 간격의 관찰을 함께 받는다. 바뀐 것이 없으면 30~40초마다 관찰 시각만 온다. `새로고침` 은 10초 안의 관찰이 있으면 그것을 쓰고, 없으면 관찰을 한 번 요청한다. 화면이 가려지면 폰은 연결을 끊고, 다시 보이면 새로 연결한다. 동시에 여는 화면은 8개까지이고, 아홉 번째가 가장 오래된 것을 끊는다.

폰에 보내는 것은 프로젝트 폴더 이름, 피처 이름, 상태·단계·진행 수치, 답변이 필요한지, 시각, 종료 결과, 진단 코드와, 펼친 피처의 비용·최근 기록뿐이다. 절대 경로, 브랜치, 진단 문구, 질문과 답변, 세션 ID, `live.log` 내용은 보내지 않는다. 폰에서는 프로젝트를 바꾸거나 피처를 실행·답변·재개·중단할 수 없다. 상태, 비용, 기록은 폰에 저장하지 않으며, 푸시 알림도 보내지 않는다.

서버는 저장된 맥 이름(`Host`)과 로그인(`Tailscale-User-Login`)이 정확히 일치하는 요청만 받고, 다른 출처에서 온 요청을 거부한다. 이 헤더는 이 맥에서 도는 프로그램이면 흉내 낼 수 있으므로, 맥 안의 프로그램은 신뢰한다는 전제다.

### 설정과 오류

설정은 앱 설정 디렉터리의 `mobile.json` 에 있다. 앱을 다시 켜면 `tailscale` 을 실행하지 않고 이 값으로 시작한다.

```json
{ "enabled": true, "port": 47615, "host": "<맥 이름>.<tailnet>.ts.net", "login": "<Tailscale 로그인>" }
```

포트를 바꾸려면 `모바일 조회` 를 끄고 `port` 를 고친 뒤 다시 켠다. 처음부터 47615 를 쓸 수 없어 파일이 아직 없으면 위 네 항목을 모두 넣어 만든다. `enabled` 는 `false` 로 두고, `host` 와 `login` 은 켤 때 바뀌므로 비어 있지만 않으면 된다. 포트를 바꾼 뒤에는 `tailscale serve --bg <포트>` 도 다시 실행한다.

켜거나 끄지 못하면 이유를 창으로 알린다. 이때 모바일 조회만 꺼져 있고 목록과 알림은 그대로 동작한다. 켜다가 실패하면 저장된 설정은 바뀌지 않는다. 앱을 시작할 때 실패하면 다음 시작에서 다시 시도한다.

| 코드 | 뜻과 다음에 할 일 |
|---|---|
| `TAILSCALE_MISSING` | `/usr/local/bin/tailscale`, `/opt/homebrew/bin/tailscale`, `/Applications/Tailscale.app` 어디에도 없거나 실행하지 못했다. Tailscale 을 설치한다 |
| `TAILSCALE_NOT_RUNNING` | Tailscale 이 꺼졌거나 로그인돼 있지 않다. 연결한 뒤 다시 켠다 |
| `TAILSCALE_TOO_SLOW` | Tailscale 이 5초 안에 답하지 않았다. 잠시 후 다시 켠다 |
| `TAILSCALE_NO_DNS_NAME` | 이 맥의 DNS 이름이 없다. 관리 화면에서 MagicDNS 를 켠다 |
| `TAILSCALE_NO_LOGIN` | 이 맥을 쓰는 사용자의 로그인 이름이 없다. 태그가 아니라 본인 계정으로 로그인한 기기인지 확인한다 |
| `PORT_UNAVAILABLE` | `127.0.0.1` 의 그 포트를 열지 못했다. 포트를 쓰는 프로그램을 끝내거나 `port` 를 바꾼다 |
| `SETTINGS_UNREADABLE` | `mobile.json` 을 읽을 수 없거나 네 항목 중 빠지거나 잘못된 것이 있다. 고치거나 지운 뒤 다시 켠다 |
| `SETTINGS_NOT_SAVED` | `mobile.json` 을 저장하지 못했다. 앱 설정 디렉터리의 쓰기 권한을 확인한다. 끄다가 난 오류면 지금은 꺼졌지만 다음 시작에서 다시 켜진다 |

### 끄기와 되돌리기

- `모바일 조회` 를 끄면 포트를 닫고 연결을 모두 끝낸다. 전송이 끝나지 않는 연결은 끈 시점부터 10초 뒤에 끊는다.
- Serve 연결은 앱이 지우지 않는다. `tailscale serve --https=443 off` 로 끊는다. `tailscale serve reset` 은 이 맥의 Serve 설정을 모두 지우므로 다른 Serve 를 쓰지 않을 때만 쓴다.
- 완전히 지우려면 폰의 홈 화면 항목, 접근 정책에 넣은 규칙, `mobile.json` 도 지운다.

### 자원 사용 기록하기

같은 프로젝트 3개와 피처 4개를 두고 맥 창을 닫은 채, 같은 시각에 같은 변경을 일으키며 네 경우를 같은 시간(예: 1시간)씩 잰다: 기능 끔, 켜고 폰 없음, 폰 1대, 폰 2대.

```bash
PID=$(pgrep -x feature-watch-app)
top -l 1 -pid "$PID" -stats pid,time,mem,idlew       # 시작과 끝에 한 번씩: CPU 시간, 메모리, 깨우기
nettop -P -x -L 0 -s 60 -p "$PID"                     # 재는 동안 켜 둔다: bytes_out 이 보낸 바이트
sudo fs_usage -w -f pathname "$PID" | grep --line-buffered 'open.*watch/projects.json'     # 한 줄이 전체 관찰 한 번
sudo eslogger exec | jq -r --unbuffered --argjson pid "$PID" 'select(.process.ppid == $pid) | .event.exec.args | join(" ")' | grep --line-buffered 'worktree list'   # 한 줄이 git worktree list 한 번
```

- CPU 시간과 깨우기는 끝 값에서 시작 값을 뺀다. `eslogger` 는 터미널에 전체 디스크 접근 권한이 있어야 하고, `jq` 가 필요하다.
- 메뉴에서 `알림 받기` 나 `저장 위치 지정…`, 창에서 프로젝트 추가·해제를 쓰면 등록부를 더 읽으므로 재는 동안에는 쓰지 않는다.
- 기대값은 맥 창을 닫고 변경이 없을 때 한 시간에 전체 관찰 60회이고, 폰 수에 따라 늘지 않는 것이다. 변경과 `새로고침` 은 관찰을 더한다.

본인 폰에서는 두 값을 더 적는다.

- 표시 지연: 초까지 나오는 맥 시계와 폰 화면을 한 영상에 담고 변경을 일으킨다. 폰에서 그 행이 바뀐 순간의 맥 시계에서 그때 폰에 보이는 `마지막 확인` 시각을 뺀다.
- 배터리: 화면을 켜고 페이지를 보이게 둔 시간과, 폰의 배터리 설정이 그 시간에 대해 브라우저에 표시한 사용량을 함께 적는다.

자동 테스트의 고정 시계나 흉내 낸 폰으로 얻은 값과 실제 폰에서 잰 값은 표를 나눠 적는다.

## 명령

```bash
feature-skill watch --json
feature-skill watch --work-dir <dir> --project <저장소 경로>
```

- `--json` 은 앱을 띄우지 않고 스냅숏 하나를 표준 출력에 쓴다. 앱 목록과 같은 판정이다. `schema_version`, `observed_at`(시간대 포함 RFC 3339), `home`, 프로젝트별 `diagnostics`, 피처별 위치·상태(`category`, `status`, `stage`, `reason`, `native`, `label`, `attention`)·시간(`times`)·진행률(`progress`)·종료 결과(`finished`)가 들어간다. 값이 없으면 `null` 이다. 로그 내용, 질문 본문, 비용은 넣지 않는다.
- `--work-dir` 은 그 저장소가 `.agent-work` 가 아닌 WORK_DIR 을 쓸 때 위치를 기록한다. 러너가 한 번 실행되면 worktree 마다 자동으로 기록되고, 그 기록이 이 값보다 우선한다. 그 전에 보고 싶을 때만 쓴다. 상대 경로는 모든 worktree 에, 절대 경로는 그 경로를 담은 worktree 에만 적용된다.

러너(`feature-run.sh`)와 `feature-skill init` 은 실행할 때 프로젝트를 등록부에 조용히 등록한다. 앱에서 연결 해제한 프로젝트는 러너가 다시 등록하지 않는다. 앱에서 다시 추가하면 된다.

## 읽는 것과 쓰는 것

등록된 프로젝트마다 `git worktree list` 로 피처 worktree 를 찾고, 각 worktree 의 WORK_DIR(기본 `.agent-work`)에서 다음을 읽는다.

- `runtime.json`, `feature.json`, `run-state.json`, `.runner.lock/pid`
- `user-questions/*.json`: Claude Code의 프로젝트 훅이 피처에 결속된 명시적 질문의 식별자와 응답 여부만 기록한다. 질문·답변 원문과 세션 ID는 복사하지 않는다.
- `native-agent/` 의 pending·요청·이어가기 기록, 대기 기록(`user-escalation-resume-*.json`, `doc-gap-resume.json`, `review-escalation-resume.json`)과 `decisions.jsonl`
- 현재 `implementation-units.json` 과 `units/*/done.json`·계약 지문·`worker-rerun-owed.json`, 러너가 마지막으로 렌더링한 unit 계약(`.unit-contract/<id>/local.json`·`global.json`). 완료 기록이 있어도 계약이 그 뒤 바뀌었으면 러너만 판정할 수 있어 진행 수치를 생략한다
- `contract-change/applied.jsonl`(멈춘 뒤 적용한 계약 변경), `user-acceptance.json`(미승인 수용의 원본 반영 여부)
- 펼친 피처만: `live.log` 끝부분(최대 64 KiB, 200줄. 그 뒤로는 늘어난 부분만), `usage-summary.json`. 폰에서 펼친 피처는 `live.log` 대신 `run-state.json` 의 이력을 읽고, 이 파일이 1 MiB 를 넘으면 그만큼만 읽어 같은 실행인지 확인하고 최근 기록을 생략한다

`모바일 조회` 를 켤 때만 `tailscale status --json` 을 한 번 실행하고, 앱을 시작하거나 켜고 끌 때 앱 설정 디렉터리의 `mobile.json` 을 읽는다.

`config.sh` 나 프로젝트 코드를 실행하지 않고, 러너 잠금을 잡지 않으며, 저장소와 worktree 안에 아무것도 쓰지 않는다. 쓰는 곳은 `<저장 위치>/watch/` 와 앱 설정(`settings.json`, `mobile.json`)뿐이다. 러너는 이 관찰 결과를 읽지 않는다. 기존 프로젝트는 `feature-skill init --plan`이 안내하는 질문 훅 등록을 추가하고 Claude 세션을 다시 열어야 한다. 질문의 피처 결속이 없거나 같은 프로젝트에서 서로 다른 피처 결속을 구분할 수 없으면 어느 피처인지 추측하지 않는다.

창이 열려 있으면 2초마다 다시 읽고, 경과 시간은 창 안에서 매초 계산한다. 창이 닫혀 있으면 10초마다 알림에 필요한 파일의 크기·수정 시각·inode 만 보고, 바뀌었을 때만 다시 읽는다. `git worktree list` 는 시작, 등록부 변경, 저장소의 worktree 정보 변경, 잠자기 해제 같은 시계 건너뜀 때만 돌리고 그 밖에는 60초에 한 번을 넘지 않는다.

## 상태 표시

| 표시 | 뜻 |
|---|---|
| 답변 필요(강조) | `NEED_USER` 로 멈췄고 아직 답이 다 기록되지 않았다. 답이 다 기록되면 `답변 기록됨, 재실행 대기`, DOC_GAP 체크포인트를 닫으면 `질문 닫힘, 재실행 대기`, 멈춘 뒤 승인한 계약 변경을 적용하면 `변경 적용됨, 재실행 대기` 로 바뀌고 강조가 빠진다. 대기 기록이나 결정 원장을 읽을 수 없으면 답을 추측하지 않고 그 행을 확인 불가로 둔다 |
| 오류(빨간 강조) | `ENV_ERROR` |
| 문서 작업 대기 | `NEED_DOCS` |
| 호출 준비, 결과 대기, 결과 도착, 결과 반영 후 재개 중 | native Agent 호출의 정상 흐름 |
| 자동 재개 취소됨, 세션 종료로 멈춤 | 취소되었거나 요청한 세션이 끝났다 |
| 실행 확인 필요 | `RUNNING` 으로 기록됐지만 살아 있는 러너가 확인되지 않는다. 멈췄다고 단정하지 않는다 |
| 상태 기록을 읽을 수 없어요 | 기록이 깨졌거나 모르는 버전이거나(대기 기록·결정 원장·이어가기 기록 포함) 서로 모순된다. 두 번 연속 실패한 그 행만 이렇게 보이고, 펼치면 마지막 정상 관측 시각이 나온다 |

비용은 `usage-summary.json` 에서 보고 금액, 추정 금액, 금액을 모르는 호출 수를 나눠 보여 준다. 부모 세션 추정은 따로 표시한다. 파일이 없으면 `미집계` 이고 0달러로 보이지 않는다. `usage.jsonl` 이 더 새로우면 `이후 호출 미포함` 이 붙는다.

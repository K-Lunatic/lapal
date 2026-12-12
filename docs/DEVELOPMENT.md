# Twill — 개발 노트

## 프로젝트 상태

주요 기기는 **iPad와 Mac**입니다. 우선 기능은 필기, 녹음, 전사, 메모이며 안정적인 녹음과 낮은 메모리·저장 공간 사용을 가장 먼저 검증합니다. 구현 완료 범위와 남은 작업은 [STATUS.md](STATUS.md)에 기록합니다. 개인 강의 자료와 테스트 데이터는 저장소에 넣지 않습니다.

Notability 원본 `.ntb`의 구조를 확인해야 할 때는 파일을 저장소에 올리지 않고 로컬에서 다음
검사 도구를 실행합니다. 압축을 풀거나 본문·녹음·필기를 읽지 않고 엔트리 이름과 크기만 출력합니다.

```sh
python3 tools/inspect_notability.py "/path/to/자료구조.ntb"
```

시험 공부 흐름은 교수의 강조 발언을 녹음의 시간 구간과 전사 문장에 연결하고, 해당 시점의 필기와 함께 근거를 보여주는 방식으로 설계합니다. 원본은 로컬에 두고 분석 결과는 출처 노트·녹음 ID·시각을 참조해야 합니다. 외부 AI 서비스로 강의 자료를 보내는 기능은 명시적인 데이터 및 대상 선택 후에만 추가합니다.

PDF나 이미지 페이지 위에 키보드로 쓰려면 **Type** 도구를 고르고 원하는 위치를 클릭하세요. 긴 메모는 페이지 메뉴의 **Add text below**로 블록을 추가할 수 있습니다.

녹음과 최적화의 우선순위, 동시 작업, 여러 기기의 녹음 결합 방법과 검증 기준은 [RECORDING_DESIGN.md](RECORDING_DESIGN.md)에 기록했습니다.
Apple Pencil 필압과 iPad 필기 구조는 [IPAD_INK.md](IPAD_INK.md)에 기록했습니다.

Rust 공통 코어와 macOS SwiftUI 실험 앱입니다. 운영자 서버, 계정, 외부 API 없이 각 기기가 로컬 저장소를 유지합니다. 현재 구현 범위는 **피어 발견, 상호 인증 연결, 파일 전송, 압축 로컬 녹음과 기기 안 자동 받아쓰기, Notion식 블록 노트와 필기, 녹음에 맞춘 리플레이, Notability 가져오기, PDF·그림·손글씨까지 찾는 검색, 노트 PDF 내보내기**입니다(Mac). iPad 전용 필기 화면은 아직 설계·검증 단계입니다.

## 실행

GitHub Actions의 `Build Twill for macOS`에서 Mac 빌드가 통과하면 Artifacts에서
Apple Silicon용 `Twill-macOS-arm64` 또는 Intel용 `Twill-macOS-x86_64`를 받습니다.
압축을 풀고 Finder에서 `Twill.app`을 엽니다. CI 번들은 개발용 ad-hoc 서명을
사용하므로, 다운로드한 앱을 macOS Gatekeeper가 차단할 수 있습니다.

Mac에서 직접 빌드하려면 Rust 도구와 macOS SDK가 있는 상태에서 저장소 루트에서 실행합니다.

```sh
bash macos/build-app.sh
open "macos/build/Twill.app"
```

macOS에서 Rust와 Swift 명령행 도구가 필요합니다. Xcode IDE가 없어도 이 패키지를 빌드할 수 있지만, 배포용 `.app` 번들 및 서명은 아직 만들지 않았습니다.

마이크를 사용하는 녹음은 `macos/build-app.sh`로 개발용 `.app`을 만든 뒤 실행해야 합니다. macOS가 처음 녹음할 때 마이크 사용 권한을 요청합니다. 녹음 파일과 시점 메모는 `~/Library/Application Support/PeerNotes/recordings`에 저장됩니다. 이 개발용 번들은 배포 서명이 아닌 로컬 서명입니다.

```sh
cd core
cargo test
cargo build
cd ../macos
swift build
PEER_NOTES_CORE="$(pwd)/../core/target/debug/peer-notes-core" swift run PeerNotesMac
```

앱의 **Device name**에 본인 기기의 별칭을 입력하면 재실행 후에도 유지됩니다. 새 초대에 별칭이 들어가며, 공유를 시작하면 LAN 검색에도 표시됩니다. 공유 중 별칭을 바꿨다면 공유를 다시 시작해야 검색 결과가 갱신됩니다. 상대 기기에서 접근 가능한 IP와 포트로 초대를 생성하세요. 두 기기가 **각자의 초대 URI를 서로 가져와야** 상호 TLS 인증이 성립합니다. 수신 파일은 각 기기의 `~/Library/Application Support/PeerNotes/inbox`에 저장됩니다. 기존 이름의 다른 파일은 덮어쓰지 않습니다.

CLI로 두 로컬 노드를 시험할 수도 있습니다.

```sh
core/target/debug/peer-notes-core /tmp/peer-a init
core/target/debug/peer-notes-core /tmp/peer-b init
core/target/debug/peer-notes-core /tmp/peer-a offer A 127.0.0.1:44881
core/target/debug/peer-notes-core /tmp/peer-b offer B 127.0.0.1:44882
# 두 offer URI를 상대편의 `pair <URI>` 명령으로 가져오기
core/target/debug/peer-notes-core /tmp/peer-b serve 127.0.0.1:44882 --no-mdns --alias B
core/target/debug/peer-notes-core /tmp/peer-a send <B의 fingerprint> /path/to/file
```

실제 LAN에서는 `serve 0.0.0.0:44881 --alias '내 맥북'`으로 수신하고, 초대에는 상대가 접근할 수 있는 **실제 LAN IP:포트**를 넣어야 합니다. `discover`는 5초 동안 `_peernotes._tcp.local.` 서비스를 탐색합니다. 발견된 주소와 별칭은 인증의 근거가 아닙니다. 반드시 초대의 공개 인증서 지문을 사람이 확인해야 합니다. macOS의 로컬 네트워크 접근/방화벽 허용이 필요할 수 있습니다.

## AI 도구에서 노트 고치기 (MCP)

`peer-notes-core <데이터 폴더> mcp`는 stdio MCP 서버예요. Claude·Codex 같은 도구가 노트를 읽고 고칠 수 있어요.

- 노트: `list_notes`(휴지통 포함 가능), `search`, `read_note`(페이지·블록 id, PDF·손글씨 인식 텍스트 포함), `create_note`, `rename_note`, `move_note`, `delete_note`(휴지통으로, 휴지통에 있는 건 `permanent`로 영구 삭제), `restore_note`
- 페이지: `list_pages`(회전·원본 파일·PDF 페이지 번호 포함), `add_page`, `delete_page`, `restore_page`, `move_page`, `rotate_page`, `import_file`(PDF·이미지·Office·HWPX), `export_page_file`(원본 바이트), `export_note_pdf`, `export_note_html`
- 자료 요소: `add_media_block`으로 생성 API가 만든 로컬 PNG·JPEG·GIF·WebP·MP4·WebM 파일을 기존 페이지 안에 넣습니다(최대 100 MiB, 해시로 중복 저장 방지). `add_web_embed`는 HTTPS 웹 자료를 링크하고, `add_subpage_card`는 설명용 하위 노트를 만들거나 기존 하위 노트를 카드로 연결합니다. 공급자 API 호출·키·결제는 Twill에 넣지 않았습니다. Codex나 다른 도구가 생성 결과를 로컬 파일로 받은 뒤 MCP에 경로를 전달합니다.
- 블록: `add_blocks`, `update_block`, `delete_block`, `move_blocks`(다른 페이지로, 또는 순서 바꾸기). 지우거나 옮긴 블록은 다시보기 기록에 남아요.
- 펜·페이지 위 글씨: `read_page_ink`, `draw_strokes`, `erase_strokes`, `add_page_text`, `update_page_text`, `delete_page_text`. 좌표는 너비 1024의 페이지 좌표입니다. PDF·이미지의 첫 편집 때 앱 번들이 페이지 높이를 읽으며 `height`로 직접 지정할 수도 있습니다. 획과 글씨는 앱과 같은 형식으로 저장되며 녹음 시각을 기록합니다.
- 녹음: `control_recording`으로 실행 중인 Mac 앱의 녹음을 시작·종료하거나 실시간 강조 표시를 남깁니다. `list_recordings`, `read_recording`, `read_transcript`, `search_recordings`, `add_recording_marker`, `add_transcript_lines`, `move_recording`, `delete_recording`도 제공합니다. 실시간 제어는 앱이 열려 있어야 하며 30초 안에 응답하지 않으면 만료됩니다. 완료된 녹음의 파일·전사·강조 표시는 화면 없이 다룰 수 있습니다.
- 터틀넥: `export_study_source`로 노트의 블록·OCR·페이지 위 글씨·녹음 전사를 `source-document` v1 JSON(`sourceId: local_files`)으로 저장합니다. 확인된 과목 ID를 `course_id`에 넣고, 터틀넥의 `source-document import --input <파일> --consent`로 가져오면 학습·문제 생성에서 `selection.sourceDocumentId`로 재사용할 수 있습니다. 동의 및 과목 확인은 터틀넥 흐름에서 수행합니다.
- 터틀넥 시험: `import_to_turtleneck`(사용자 동의 `consent: true` 필수)이 노트를 터틀넥 자료 라이브러리에 넣고, `turtleneck_study`가 노트 전용 터틀넥 대화 `peer-notes-note-<id>`에서 출제·채점 이벤트를 보냅니다. 시험·답안·채점은 터틀넥의 `~/.university-agent/study-sessions.db`에 그대로 저장돼 Codex·Claude의 터틀넥과 같은 문제은행을 씁니다. 앱의 노트 툴바 **시험** 버튼이 이 노트의 시험을 보여주고 터틀넥 시험 화면을 엽니다. 실행기는 `PEER_NOTES_TURTLENECK`(스킬 폴더), 없으면 Codex·Claude 플러그인 캐시의 최신 버전을 씁니다. Python은 `PEER_NOTES_PYTHON`으로 바꿀 수 있습니다.
- `import_file`의 PDF 페이지 수와 `export_note_pdf`는 앱 실행 파일을 빌려 쓰므로, 앱 안에 든 core로 실행해야 해요.
- 쓸 때마다 `notes/mcp-edits.jsonl`에 바뀐 페이지가 기록되고, 열린 앱이 1초 안에 그 페이지를 다시 읽어요. 앱이 들고 있던 옛 내용으로 덮어쓰지 않게 하려는 장치예요.
- 표의 행·열 구조 편집은 현재 앱에서 합니다.

노트의 **Export Note as HTML…**은 `<이름>.html`과 `<이름>.assets` 폴더를 나란히 만듭니다. 함께 옮기면 로컬 이미지·GIF·영상, PDF/이미지 페이지, 글씨와 펜 획, 하위 노트를 오프라인에서 볼 수 있습니다. 웹 임베드는 링크이므로 인터넷이 필요합니다. 기존 HTML 파일이나 자산 폴더는 덮어쓰지 않습니다.

등록 예 (Codex `~/.codex/config.toml`):

```toml
[mcp_servers.peer-notes]
command = "/path/to/Twill.app/Contents/Resources/peer-notes-core"
args = ["/Users/<you>/Library/Application Support/PeerNotes", "mcp"]
```

Claude Code·Claude 데스크톱은 같은 command/args를 `mcpServers`에 넣으면 돼요.

## 보안 및 데이터 흐름

1. 각 기기에서 자체 CA와 서버·클라이언트 인증서를 생성합니다. 비밀키 파일은 사용자 전용 권한으로 생성합니다.
2. 초대 URI는 이름, IP:포트, CA 공개 인증서, SHA-256 지문을 담습니다. QR은 이 URI를 그대로 인코딩합니다. QR 자체에 비밀키는 없습니다.
3. 양쪽에 상대 초대를 등록하면 **TLS 1.3만 허용하는 상호 인증**으로 연결합니다. 등록되지 않은 인증서는 거부됩니다.
4. 파일 이름·길이·SHA-256을 먼저 보내고, 수신기는 임시 파일에 기록한 뒤 해시가 일치할 때만 최종 위치로 이동합니다. 송신기는 수신 확인 해시를 검사합니다.
5. 연결 실패나 전송 중단 시 최대 3회 재시도합니다. 중단된 임시 파일은 제거하며, 이미 같은 해시의 파일이 있다면 중복 전송을 성공으로 처리합니다.

초대 URI는 신뢰 등록 기능을 하므로 신뢰할 수 있는 경로로 교환하고 지문을 직접 비교해야 합니다. 별칭과 mDNS 광고 내용은 인증 전에도 LAN에서 볼 수 있으므로 비밀 정보를 별칭으로 사용하지 마세요. 데이터 폴더는 사용자 전용 권한(0700)으로 설정하고, 비밀키 파일은 0600으로 생성하며 더 느슨한 권한이 발견되면 사용을 거부합니다. **비밀키와 수신 파일의 저장 시 암호화는 아직 없습니다.** 분실한 기기를 취소하는 UI, 키 회전, 접근 권한 범위, 파일별 승인은 후속 작업입니다. 현재 페어링된 기기는 파일을 수신함에 넣을 수 있습니다.

## 다음 단계 설계

### 로컬 우선 노트와 분할·병합

- 과목과 노트 메타데이터는 로컬 SQLite에 저장하고, PDF·필기·음성 원본은 콘텐츠 해시 기반 불변 블롭으로 저장합니다. 네트워크가 없어도 읽기와 편집이 가능해야 합니다.
- 노트는 페이지 ID들의 순서 목록입니다. 분할은 페이지 참조 목록을 둘로 나누고, 병합은 참조 목록을 이어 붙입니다. 원본 블롭은 복사하지 않습니다. 작업 로그로 실행 취소와 기기 간 병합을 구현합니다.
- 녹음과 전사는 노트 파일 안에 넣지 않고 별도 객체로 둡니다. 노트별 연결은 녹음 ID와 시작·종료 타임스탬프를 참조하여 기존 노트도 비파괴적으로 분할합니다.
- 동시 편집 충돌은 자동 덮어쓰기 대신 양쪽 변경을 남기고 사용자에게 병합 선택을 제공합니다. 블롭은 해시로 중복 제거하며 기기별 복제 정책은 로컬에서 정합니다.

### 녹음, 압축, 전사

- 독립 녹음은 각 기기에서 네트워크 없이 계속됩니다. 동시 녹음은 공통 세션 ID를 공유하지만 각 기기 원본을 별도로 보존하고, 시간 동기화 오차와 마이크 지연을 메타데이터로 기록합니다. 원격 시작·종료는 해당 기기의 명시적 허용이 필요합니다.
- 음성은 Opus 모노 16–24 kbps를 후보로 두고 강의 음질 및 전사 정확도를 측정해 기본값을 결정합니다. 무손실 원본 삭제는 검증과 사용자 선택 뒤에만 합니다.
- 전사는 로컬 엔진으로 수행하고 원본 녹음의 시간 구간에 연결합니다. macOS 26 이상에서는 Apple Speech가 자동 전사하며, 완성된 녹음은 Cohere Transcribe 2로 선택적으로 다시 전사할 수 있습니다.

### Cohere Transcribe 2 (선택형 로컬 재전사)

[모델 카드](https://huggingface.co/CohereLabs/cohere-transcribe-2.0)의 한국어·단어 시간표시 기능을 사용합니다. 녹음 중에는 실행하지 않으며, 모델의 정확도와 Mac에서의 속도는 아직 직접 비교하지 않았습니다. 모델은 2B라 메모리와 저장 공간을 많이 쓸 수 있습니다.

Python 3.11 이상 가상 환경에 모델 카드가 지정한 최신 Transformers와 PyTorch·오디오 지원을 설치한 뒤, 그 Python 실행 파일의 절대 경로를 `PEER_NOTES_COHERE_PYTHON` 환경 변수로 설정해 앱을 시작하세요. 녹음 목록에서 **Cohere Transcribe 2**를 누르면 처음 실행할 때 모델 가중치를 내려받고 해당 녹음만 로컬에서 후처리합니다. 모델과 종속 패키지는 앱 번들에 포함되지 않습니다. 실패하면 기존 전사는 그대로 보존됩니다. 새 녹음을 시작하면 후처리 프로세스를 종료해 마이크 녹음을 우선합니다.
- 변경 이벤트와 블롭을 재연결 후 교환합니다. 녹음 중 실시간 네트워크에 의존하지 않으며, 동기화 완료 전에도 모든 로컬 기능을 사용합니다.

### 연결 범위

- Phase 1은 LAN mDNS와 수동 IP:포트 직접 연결입니다. 같은 LAN이 아니어도 연결 가능한 공인 IPv6 또는 포트 전달 주소는 수동 등록할 수 있습니다.
- NAT 우회, 홀 펀칭, 임의 WAN 연결은 **보장하지 않습니다**. 이후 사용자 소유 상시 접속 기기를 선택적 중계 노드로 둘 수 있으나, 중계는 종단 간 암호화된 데이터만 전달해야 합니다. 운영자 서버나 계정은 필수로 만들지 않습니다.

## 현재 제한

- SwiftUI 패키지는 개발용 실행 파일이며 정식 `.app` 번들, 코드 서명, 자동 업데이트는 없습니다.
- QR 생성은 구현되어 있지만 카메라 스캔은 아직 없습니다. 다른 기기에서 URI를 복사해 가져와야 합니다.
- mDNS 자동 탐색은 후보 주소를 보여주지만 기존 초대 주소를 자동 갱신하지 않습니다. IP가 바뀌면 새 초대를 가져와야 합니다.
- 전송 최대 크기는 1 GiB이며 이어받기 없이 처음부터 재시도합니다. 수신 상대별 디렉터리, 저장 공간 상한, 접근 권한 정책은 후속 작업입니다.
- 실제 두 대의 macOS 기기, 서로 다른 LAN, WAN, 절전 복귀 환경은 아직 검증하지 않았습니다.

## AI 패널

노트 툴바의 **AI** 버튼으로 노트 옆에서 Claude·Codex·Gemini와 대화합니다. Orca·Zed처럼 Agent Client Protocol(ACP)로 이 Mac의 에이전트를 띄우고, 각자 본인 구독 계정을 씁니다(API 키 불필요). 세션마다 Twill MCP가 연결되어 에이전트가 노트를 읽고 고치고 터틀넥 시험을 만들 수 있습니다. 도구 사용 허용 요청은 패널에서 버튼으로 답합니다.

설정(⌘,)의 **AI 계정**에서 에이전트 설치와 로그인을 합니다. 연결용 프로그램(`@agentclientprotocol/claude-agent-acp`, `@agentclientprotocol/codex-acp`, `@google/gemini-cli`)은 npm으로 `~/Library/Application Support/Twill Agents`에 내려받으며 Node.js가 필요합니다. 로그인은 각 에이전트의 자체 명령(`claude auth login`, `codex login`, `gemini`)을 터미널에서 열어 진행하므로 앱은 계정 비밀값을 다루지 않습니다.

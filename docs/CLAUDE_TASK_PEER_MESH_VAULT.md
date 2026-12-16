# Claude 작업 지시서: Lapal Mesh + Vault

이 문서는 Claude가 `peer-notes` 저장소에서 바로 실행할 수 있는 작업 순서다.
목표는 토렌트식 파일 배포가 아니라, 사용자가 명시적으로 묶은 피어 사이에서 작은 문서 변경·상태·채팅을 실시간으로 주고받는 앱 내부 Mesh와, Turtleneck 웹에 의존하지 않는 로컬 암호 저장소를 만드는 것이다.

## 반드시 지킬 제품 경계

1. 1차 목표는 **Lapal 앱 내부의 앱 레벨 Mesh**다. 시스템 전체 트래픽을 라우팅하는 macOS VPN/Network Extension은 이번 작업에 넣지 않는다.
2. 피어 연결은 직접 연결을 먼저 시도하고, 불가능할 때만 암호화된 릴레이로 떨어진다. 릴레이는 평문을 볼 수 없어야 한다.
3. 피어 간 전송은 사용자가 승인한 저장소·노트·블록만 허용한다. 임의 파일 공유, 임의 LAN 라우팅, 토렌트식 공개 배포를 만들지 않는다.
4. 비밀번호·쿠키·API 키·학교 로그인·provider credential은 Mesh payload, 로그, 릴레이, MCP에 절대 넣지 않는다.
5. 암호 알고리즘을 새로 만들지 않는다. 현재 Keychain broker와 CryptoKit을 재사용하고, 전송 계층은 기존 상호 TLS를 유지하거나 iroh/libp2p 같은 검증된 QUIC/P2P 계층을 비교한 뒤 선택한다.

## 현재 코드에서 이어갈 위치

- `core/src/lib.rs`: 현재 mDNS, 상호 TLS 1.3, `serve_named`, `send`
- `core/src/main.rs`: `offer`, `pair`, `peers`, `discover`, `serve`, `send` CLI
- `core/src/notes.rs`: 노트·페이지·블록 저장소
- `macos/Sources/Lapal/Library.swift`: 코어 CLI 호출과 변경 감시
- `macos/Sources/Lapal/SessionVault.swift`: Keychain broker + AES-GCM 세션 저장소
- `macos/Sources/Lapal/Backup.swift`: 로컬 백업/복구
- `macos/Sources/Lapal/Turtleneck.swift`, `Exams.swift`: Turtleneck 의존 화면과 시험 상태
- `docs/ARCHITECTURE.md`, `docs/PRODUCT_DIRECTION.md`: 기존 P2P 방향과 공개 계약

현재 LAN 전송을 삭제하거나 전체 저장소를 한 번에 동기화하는 식의 대규모 재작성은 하지 않는다.

## 0단계 — 먼저 RFC와 위협 모델 작성

작업 전에 `docs/PEER_MESH_RFC.md`를 만들고 다음을 명시한다.

- 사용자/기기/피어/저장소의 구분
- 직접 연결, 릴레이 연결, 오프라인 큐의 상태 전이
- 어떤 메타데이터가 조정 서버에 보이고 어떤 payload가 절대 보이지 않는지
- 피어 추가, 승인, 일시정지, 철회, 키 교체 흐름
- 공격 모델: 잘못된 초대 링크, 재생 공격, 중간자, 폐기된 기기, 릴레이 운영자, quota 우회
- 실패 시 UX: 재시도/일시정지/오프라인 유지/재인증

RFC가 없으면 기능 구현을 확장하지 않는다.

## 1단계 — Mesh identity와 pairing

### 코어

`core/src/mesh/`를 추가한다.

- `DeviceIdentity`: 기기별 장기 공개키와 서명키. 개인키는 Keychain에서만 읽고 파일·로그에는 저장하지 않는다.
- `PeerRecord`: `peer_id`, 별칭, 공개키 fingerprint, 허용 resource scope, 상태, 마지막 접속, quota.
- `PairOffer`: 일회성 nonce, 만료 시각, 발급 기기 fingerprint, 승인할 resource scope.
- `PairState`: `pending`, `approved`, `paused`, `revoked`.
- 모든 메시지에 `schemaVersion`, `messageId`, `senderPeerId`, `timestamp`, `sequence`를 넣고 중복·재생을 거부한다.

CLI 계약을 추가한다.

```text
mesh identity
mesh pair-offer <scope-json>
mesh pair-accept <offer>
mesh peers
mesh peer-pause <peer-id>
mesh peer-revoke <peer-id>
mesh status
```

기존 `offer/pair/peers`는 호환 shim으로 남긴다.

### 앱 UI

설정에 `Mesh` 화면을 추가한다.

- 내 기기 fingerprint와 연결 상태
- 승인 대기 피어/승인된 피어/일시정지/철회된 피어
- 피어별 허용 범위(저장소·노트·블록 종류)
- 직접 연결/릴레이 연결 상태와 마지막 handshake
- `Pause all sharing` 즉시 버튼
- 피어 철회 시 현재 세션을 끊고 새 키를 요구

## 2단계 — 실시간 data plane

토렌트가 아니라 작은 양방향 이벤트 스트림을 구현한다.

```text
presence → handshake → subscribe(scope) → event stream → ack → heartbeat
```

이벤트 종류는 우선 다음만 허용한다.

- `note.patch`: 텍스트/체크리스트/코드/블록 위치의 작은 변경
- `note.cursor`: 선택적 커서·현재 페이지 상태
- `transcript.append`: 확정된 전사 조각만, 임시 partial은 기본 전송 금지
- `job.progress`: 전사/OCR/문제 생성의 진행률·상태만
- `chat.message`: 사용자가 공유한 짧은 메시지
- `asset.offer`: 사용자가 명시적으로 승인한 작은 자산의 해시·크기·MIME만

전체 SQLite 파일, 녹음 원본, 전체 시험 DB를 Mesh로 보내지 않는다. 자산은 `asset.offer` 승인 후 별도 chunk 전송으로만 보낸다.

필수 동작:

- 직접 연결 우선, 연결 실패 시 암호화 릴레이 fallback
- heartbeat와 reconnect backoff
- `messageId`/`sequence` 기반 idempotency
- ACK와 미확인 이벤트의 제한된 오프라인 큐
- 연결이 끊겨도 UI가 멈추지 않는 backpressure
- 동일 블록 동시 수정은 덮어쓰지 말고 conflict event로 남긴다
- relay/direct/queued 상태를 UI에 표시한다

전송은 기존 mTLS를 먼저 재사용해 vertical slice를 완성한다. NAT 통과와 릴레이가 필요해 현재 계층이 부족하면 iroh(QUIC + direct/relay) 또는 rust-libp2p를 별도 비교하고, 의존성 추가 이유와 라이선스를 RFC에 기록한다. WebRTC를 macOS 네이티브 앱의 기본 계층으로 바로 넣지 않는다.

## 3단계 — quota와 제한된 전송

전송량 제한은 “암호화되어 있으니 무제한”이 아니라 제품 기능으로 강제한다.

- 피어별 일일 payload quota
- 메시지 최대 크기
- 연결별 동시 stream 수
- asset chunk 최대 크기와 최대 파일 크기
- relay 사용 시간/바이트 제한
- quota 초과 시 `paused by quota` 상태와 재개 시각 표시
- quota 계산은 암호화 전 논리 payload 기준으로 하되, 압축 우회가 되지 않도록 명세에 고정
- 기본값은 상수로 두되 설정에서 변경 가능하게 한다. 테스트 기본값은 작은 값(예: 10 MiB/day, 256 KiB/message)으로 둔다.

quota는 피어가 보내는 값이 아니라 수신 기기에서 검증한다. quota와 scope 모두 서명된 pairing record에 포함한다.

## 4단계 — Turtleneck 웹을 대체하는 Lapal Vault

Turtleneck의 웹 화면을 그대로 복제하지 않는다. 먼저 암호/세션/피어 키를 Lapal 안에서 안전하게 보관하고, 이후 필요한 학습 상태만 옮긴다.

### 저장 모델

- Keychain에는 루트 키와 기기 장기 비밀키만 둔다.
- `~/Library/Application Support/Lapal/vault/`에는 AES-GCM envelope만 둔다.
- 레코드마다 `recordId`, `kind`, `version`, `createdAt`, `updatedAt`, `aad`, `ciphertext`를 가진다.
- AAD에는 `recordId + kind + schemaVersion + deviceId`를 넣어 레코드 교체 공격을 막는다.
- 키 교체는 새 키로 전체 rewrap하고, 실패하면 이전 파일을 보존한 채 복구한다.
- 화면·로그·MCP 응답에는 비밀값을 절대 출력하지 않는다.

### API/UI

```text
vault status
vault list-metadata
vault rotate-key
vault lock
vault unlock
```

앱 설정에 `Vault` 화면을 추가한다.

- 암호화 상태/마지막 검증/키 교체 시각
- `Lock now`, `Verify`, `Rotate key`
- provider credential은 “외부 provider가 관리”로 표시하고 raw secret은 노출하지 않는다
- Keychain 잠금 시 앱은 멈추지 않고 read-only/fallback 상태로 전환한다
- Vault 복구는 암호화된 내보내기 파일 + 사용자가 정한 복구 암호를 사용하되, 복구 암호를 앱 로그/AI/MCP에 보내지 않는다

기존 `SessionVault`의 migration/fallback 테스트를 재사용한다. Turtleneck 시험·학교 자료 DB 전체를 즉시 Vault로 옮기지 말고, 데이터 소유권·스키마·마이그레이션 RFC를 먼저 낸다.

## 5단계 — 테스트와 검증

최소 acceptance criteria:

1. 두 로컬 프로세스가 pairing 후 heartbeat와 `note.patch`를 1초 안에 주고받는다.
2. 같은 테스트를 직접 연결과 relay 연결 각각에서 통과한다.
3. relay 로그에는 평문 노트/메시지/키가 나타나지 않는다.
4. 중복 message, 오래된 sequence, 잘못된 서명, 폐기된 peer는 거부된다.
5. quota 초과 시 추가 payload는 거부되고, 앱은 멈추지 않는다.
6. 연결을 끊었다가 재연결하면 ACK 이후 이벤트만 재전송되고 중복 적용되지 않는다.
7. Keychain 접근 불가를 주입한 테스트에서 fallback/read-only 상태가 되고 비밀값이 legacy store로 가지 않는다.
8. Vault 키 교체 도중 강제 종료해도 이전 또는 새 envelope 중 하나가 완전히 복구된다.
9. 기존 `./macos/checks/run.sh`, `cargo test --manifest-path core/Cargo.toml`가 모두 통과한다.
10. 새 UI는 창을 닫았다 다시 만들지 않고 현재 창 안에서 상태를 갱신한다. OCR/AI 작업 중 하단바가 움직이지 않아야 한다.

## Claude의 작업 방식

- 먼저 RFC와 현재 코드 독해 결과를 출력한다.
- 그 다음 가장 작은 vertical slice(로컬 pairing → heartbeat → note.patch → quota → UI 상태)를 구현한다.
- 각 단계마다 테스트와 빌드를 실행하고, 실패하면 원인과 다음 재개 지점을 남긴다.
- 기존 Turtleneck 호출을 삭제하지 말고 Lapal Vault/Mesh로 대체할 수 있는 경계를 먼저 만든다.
- 새 창/새 브라우저 탭을 반복해서 만들지 않는다. 기존 화면의 한 패널과 작업 큐를 재사용한다.
- 모든 진행률은 `job_id`, `phase`, `done`, `total`, `error`, `resumeToken` 형태로 저장해 중단 후 재개 가능하게 한다.

# 릴리스 정책

개발은 비공개 저장소에서 하고, 공개 저장소 `K-Lunatic/lapal`에는 릴리스한 소스와 설치 파일만 올립니다.

1. `macos/Info.plist`의 `CFBundleShortVersionString`을 올리고 `CHANGELOG.md`에 변경을 적습니다.
2. 전체 테스트(`cargo test`, `macos/checks/run.sh`)를 통과시키고 개발 저장소에 커밋합니다.
3. `bash macos/release/publish.sh`를 실행합니다.
   - 최신 터틀넥 릴리스를 받아 SHA-256을 확인한 뒤 앱 안에 넣습니다.
   - `Lapal-<버전>.dmg`, `.pkg`, 각각의 `.sha256`, 서명한 `update.json`을 만듭니다.
   - 소스 스냅샷을 공개 저장소에 커밋하고 `v<버전>` 태그와 GitHub Release를 만듭니다.
4. 설치한 앱은 `update.json`의 배포 서명이 맞을 때만 새 버전을 설치합니다.

## Supporter 빌드 (먼저 쓰기)

새 기능은 Supporter 빌드로 먼저 나가고, 약 8주 뒤 공개 릴리스에 들어갑니다.

1. 개발 저장소에 커밋한 뒤 `bash macos/release/publish-early.sh "새 기능 한 줄 설명"`을 실행합니다.
   - 비공개 저장소 `K-Lunatic/lapal-early`의 Release에 `Lapal-<버전>-supporter-<빌드>.dmg`, `.pkg`, 체크섬을 올립니다. GitHub Sponsors 등급이 이 저장소 접근을 엽니다.
   - 공개 저장소의 `early-channel` 사전 릴리스에 서명한 `early.json`(버전·안내·다운로드 페이지만)을 올립니다. 설치 파일은 공개하지 않습니다.
2. 8주 뒤 `bash macos/release/publish.sh <그 Supporter 빌드의 커밋>`으로 같은 기능을 공개합니다.
3. 빌드 번호는 커밋 수라서, Supporter 빌드가 공개 릴리스보다 번호가 높습니다. Supporter는 공개 릴리스가 따라잡을 때까지 Supporter 빌드로 업데이트합니다.

Supporter 빌드가 퍼지는 것을 막는 장치는 두지 않습니다. 8주 뒤 공개될 기능이라 그럴 이유가 적고, 막는 데 드는 비용이 더 큽니다.

배포 서명 키는 `~/.lapal/release-key`에만 있고 저장소에 넣지 않습니다. 키를 잃으면 이미 설치한 앱은 새 키로 서명한 업데이트를 받을 수 없으니 따로 백업해 두세요.

릴리스 태그는 덮어쓰지 않습니다. 현재 앱은 Apple 코드 서명·공증을 하지 않아 처음 열 때 Gatekeeper 경고가 뜰 수 있습니다. 공식 Release에서 받은 파일의 SHA-256을 확인한 뒤 실행하세요.

공개 릴리스에는 비밀번호, 쿠키, 개인 강좌 ID, 강의 자료, 녹음, 데이터베이스를 넣지 않습니다.

# 릴리스 정책

개발은 비공개 저장소에서 하고, 공개 저장소 `K-Lunatic/twill`에는 릴리스한 소스와 설치 파일만 올립니다.

1. `macos/Info.plist`의 `CFBundleShortVersionString`을 올리고 `CHANGELOG.md`에 변경을 적습니다.
2. 전체 테스트(`cargo test`, `macos/checks/run.sh`)를 통과시키고 개발 저장소에 커밋합니다.
3. `bash macos/release/publish.sh`를 실행합니다.
   - 최신 터틀넥 릴리스를 받아 SHA-256을 확인한 뒤 앱 안에 넣습니다.
   - `Twill-<버전>.dmg`, `.pkg`, 각각의 `.sha256`, 서명한 `update.json`을 만듭니다.
   - 소스 스냅샷을 공개 저장소에 커밋하고 `v<버전>` 태그와 GitHub Release를 만듭니다.
4. 설치한 앱은 `update.json`의 배포 서명이 맞을 때만 새 버전을 설치합니다.

배포 서명 키는 `~/.peer-notes/release-key`에만 있고 저장소에 넣지 않습니다. 키를 잃으면 이미 설치한 앱은 새 키로 서명한 업데이트를 받을 수 없으니 따로 백업해 두세요.

릴리스 태그는 덮어쓰지 않습니다. 현재 앱은 Apple 코드 서명·공증을 하지 않아 처음 열 때 Gatekeeper 경고가 뜰 수 있습니다. 공식 Release에서 받은 파일의 SHA-256을 확인한 뒤 실행하세요.

공개 릴리스에는 비밀번호, 쿠키, 개인 강좌 ID, 강의 자료, 녹음, 데이터베이스를 넣지 않습니다.

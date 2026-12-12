# Lapal

[English](README.en.md)

**필기 · 녹음 · AI를 한 노트에 담는 macOS 학습 친구**

Lapal = **Lapel**(옷깃에 꽂아 강의를 담는 라펠 마이크) + **Pal**(함께 공부하는 친구).

Lapal은 강의를 들으며 쓴 필기, 녹음과 전사, 강의 자료를 한 노트 안에 엮고, 그 위에서 AI가 함께 공부하도록 돕는 앱입니다. 모든 노트와 녹음은 이 Mac에 저장되며, 계정이나 운영 서버가 없습니다.

## 할 수 있는 것

- **노트와 필기:** 블록 노트, PDF·이미지 위 필기와 타이핑, 하위 노트, 저장소(과목)별 정리
- **녹음과 전사:** 압축 녹음, 기기 안 자동 받아쓰기, 녹음 시점에 맞춘 필기 다시 보기, 교수님 강조 구간 표시
- **AI와 함께:** 노트 안의 AI 패널(Claude · Codex · Gemini), AI가 노트를 읽고 고치는 MCP 서버, 사용량이 떨어지면 다른 AI가 이어받기
- **시험 공부:** 노트·녹음·자료에서 개념을 뽑아 시험지 만들기, 틀린 문제 복습, 개념별 출제 범위
- **브라우저:** 노트를 탭과 창으로 열기, 내장 브라우저와 "노트에 추가"
- **터틀넥 기본 탑재:** 학교 LMS(TLS)의 강의 자료·공지·강의·과제를 가져오고, 여러 자료를 골라 받으며, 다운로드 금지 자료는 승인 절차를 거칩니다. 따로 설치한 터틀넥이 더 새 버전이면 그쪽을 씁니다
- **캘린더:** 과제 마감과 일정, 드래그로 여러 날 일정 추가

## 설치

[Releases](../../releases)에서 `Lapal-<버전>.dmg`를 받아 열고, Lapal을 Applications 폴더로 끌어다 놓으세요.

아직 Apple 공증을 받지 않은 빌드라 처음 열 때 경고가 뜰 수 있어요. Finder에서 Lapal을 우클릭하고 **열기**를 누르면 됩니다. 설치한 뒤에는 앱 메뉴의 **업데이트 확인…**으로 새 버전을 받을 수 있어요. 업데이트는 배포용 서명이 맞을 때만 설치됩니다.

## 후원과 먼저 쓰기

Lapal의 모든 기능은 무료이고, 앞으로도 무료로 공개됩니다. [GitHub Sponsors](https://github.com/sponsors/K-Lunatic)로 후원하시면 새 기능을 **약 8주 먼저** 쓰는 Supporter 빌드를 받을 수 있어요. 8주가 지나면 같은 기능이 이 저장소에 MIT로 공개됩니다. 이미 무료로 낸 기능을 유료로 바꾸지 않습니다.

앱 메뉴의 **업데이트 확인…**에서 **Supporter 빌드 보기**를 켜면 새 Supporter 빌드가 나왔을 때 알려줍니다.

## 직접 빌드

macOS 26 SDK, Rust, Swift 명령행 도구가 필요합니다.

```sh
bash macos/build-app.sh          # macos/build/Lapal.app
bash macos/package.sh            # macos/dist/Lapal-<버전>.dmg, .pkg
```

테스트:

```sh
(cd core && cargo test)
bash macos/checks/run.sh
```

구조와 설계 기록은 [docs/](docs/)에 있습니다.

## 개인정보

- 노트, 녹음, 전사, 시험 기록은 `~/Library/Application Support/Lapal`에만 저장됩니다.
- AI에 노트 내용을 보내는 것은 사용자가 AI 패널이나 외부 AI 도구를 직접 쓸 때뿐입니다.
- 강의 자료와 녹음 원본은 이 저장소에 넣지 않습니다.

자세한 내용은 [PRIVACY.md](PRIVACY.md), 보안 기준은 [SECURITY.md](SECURITY.md)를 보세요.

## 라이선스

[MIT](LICENSE). 함께 들어 있는 [터틀넥](https://github.com/K-Lunatic/Turtleneck)도 MIT 라이선스입니다. 릴리스 절차는 [RELEASE.md](RELEASE.md), 변경 기록은 [CHANGELOG.md](CHANGELOG.md)에 있습니다.

<div align="center">

<img src="DiskOUT-eject-transparent.png" width="140" alt="DiskOUT">

# DiskOUT

**한국어** · [English](README.en.md) · [日本語](README.ja.md) · [简体中文](README.zh-Hans.md)

## “디스크가 제대로 추출되지 않음”, 이제 그만.

<img src="DiskOUT-warning-ko.png" width="620" alt="디스크가 제대로 추출되지 않음 경고가 네 번 쌓인 macOS 한국어 알림 화면">

**DiskOUT은 경고를 숨기는 앱이 아닙니다.**

덮개를 닫거나 설정한 유휴 잠자기 전에 외장 디스크의 정상 추출을 시도해, 경고가 뜰 상황을 예방합니다.

[![Download Latest](https://img.shields.io/github/v/release/yooongZa/DiskOUT?style=for-the-badge&label=Download&color=007AFF&logo=apple)](https://github.com/yooongZa/DiskOUT/releases/latest)

핵심 기능 무료 · macOS 13+ · Apple Silicon · Apple 공증

[공식 홈페이지](https://diskout.lazinessisthemotherof.dev/) ·
[외장 드라이브 가이드](https://diskout.lazinessisthemotherof.dev/guides/) ·
[다운로드](https://github.com/yooongZa/DiskOUT/releases/latest) ·
[변경 내역](https://github.com/yooongZa/DiskOUT/releases) ·
[이슈 / 피드백](https://github.com/yooongZa/DiskOUT/issues) ·
[이용약관](TERMS.md) · [환불 정책](REFUND_POLICY.md) · [개인정보 처리방침](PRIVACY.md)

</div>

---

## 매번 Finder를 열 필요 없습니다

- 덮개 닫기 자동 추출을 켜두면, MacBook을 닫을 때 대상 디스크의 정상 추출을 시도합니다.
- 설정한 유휴 잠자기 전에도 자동으로 추출합니다.
- DiskOUT이 clean 추출한 디스크는 다음 wake에도 연결되어 있으면 다시 마운트합니다.
- 메뉴와 단축키로 개별 추출, 모두 추출, `추출하고 잠자기`를 바로 실행할 수 있습니다.

> 추출 완료를 확인한 뒤 케이블을 분리하세요. 완료 전이나 추출 실패 후 분리하면 macOS 경고가 나타날 수 있습니다.

## 쓰기 중인 디스크는 구분해서 처리합니다

DiskOUT은 normal unmount(정상 마운트 해제)를 먼저 시도합니다. 개별 추출과 `추출하고 잠자기`는 쓰기 중이면 먼저 확인하고, 추출하지 못하면 이유와 다음 행동을 보여줍니다. Time Machine 디스크와 사용자가 제외한 디스크는 자동 추출하지 않습니다.

추출·마운트·잠자기 자동화, 숫자 표시, 기본 캐릭터 13종은 무료입니다. ‘2026 할로윈’과 ‘2026 크리스마스’는 각각 캐릭터 10종을 담은 팩으로, 가격은 팩당 미화 3.90달러이며 한 번만 결제합니다. 구매한 캐릭터는 일 년 내내 사용할 수 있습니다. 환경설정 → 캐릭터의 드롭다운에서 선택하고 10종의 움직임을 미리 볼 수 있습니다.

---

## 다운로드

<div align="center">

### [최신 릴리즈 받기 →](https://github.com/yooongZa/DiskOUT/releases/latest)

`DiskOUT-X.Y.Z.dmg` · Apple Silicon 전용

</div>

### 설치 (30 초)

1. DMG 더블클릭 → **응용 프로그램** 폴더로 드래그
2. 첫 실행 시 macOS 가 한 번 묻습니다 → **열기** 클릭
3. 메뉴바에 기본 캐릭터와 마운트된 외장 드라이브 개수가 표시됩니다.

### 시스템 요구사항

- macOS 13 (Ventura) 이상
- Apple Silicon (M1 / M2 / M3 / M4)

---

## 사용법

| 동작 | 방법 |
|---|---|
| Finder 열기 / 개별 추출 | 드라이브 이름을 누르면 Finder에서 열립니다. ⏏ 버튼, 우클릭 또는 Control-클릭으로 해당 드라이브를 추출합니다. |
| 모두 추출 | 메뉴 "모두 추출" 또는 <kbd>⌥</kbd><kbd>⌘</kbd><kbd>E</kbd> |
| 미사용 드라이브 추출 | 메뉴바 아이콘을 우클릭하면 자동 제외 장치와 Time Machine, 사용 중인 드라이브는 그대로 둡니다. |
| 추출 + 잠자기 | 메뉴 "추출하고 잠자기" — 모두 성공해야 잠자기 시작 |
| 마운트 안 된 외장 마운트 | 메뉴 하단 섹션 클릭 또는 <kbd>⌃</kbd><kbd>⌘</kbd><kbd>E</kbd> |
| 마운트 + Finder 열기 | 마운트 안 된 외장에 <kbd>⌘</kbd>+클릭 |
| 환경설정 | 메뉴 "설정…" 또는 <kbd>⌘</kbd><kbd>,</kbd> |

### 자동 실행

환경설정 → General의 **“로그인 시 자동 실행”**에서 설정합니다. macOS가 추가 승인을 요청하면 시스템 설정 → 일반 → 로그인 항목에서 한 번 허용해주면 됩니다.

---

## FAQ

<details>
<summary><b>App Store(앱 스토어) 에 안 올라온 이유는?</b></summary>

mount / eject 같은 디스크 조작은 sandbox(샌드박스) 환경에서 제약이 많습니다. 안정성을 충분히 확보하기 어려워 Developer ID 직접 배포 노선으로 갔습니다. 대신 Apple 공증(notarization) 을 받아서 Gatekeeper 는 문제 없이 통과합니다.

</details>

<details>
<summary><b>안전한가요? 데이터 손실 위험은?</b></summary>

DiskOUT이 관리하는 모든 추출은 Disk Arbitration(디스크 중재)의 `kDADiskUnmountOptionWhole`로 물리 디스크 전체 normal unmount(정상 마운트 해제)를 먼저 시도합니다. 강제 마운트 해제 설정이 켜진 개별 추출·“추출하고 잠자기”·뚜껑 닫기는 busy(사용 중) 응답 또는 2초 동안 clean callback(정상 완료 응답)이 없을 때 `Whole|Force`를 1회 시도합니다. idle sleep(유휴 잠자기), display sleep(화면 잠자기), forced sleep(강제 잠자기)은 Force를 사용하지 않습니다. clean 추출된 동일 물리 디스크가 다음 wake(깨우기)에도 연결되어 있으면 재마운트를 시도합니다.

단, force 단계까지 가도 추출되지 않는 디스크는 그대로 두고 알림만 띄웁니다 — 데이터 위험을 감수하면서 강제 추출하지 않습니다.

</details>

<details>
<summary><b>무료인가요?</b></summary>

추출·마운트·잠자기 자동화, 숫자 표시, 기본 캐릭터 13종은 무료입니다. ‘2026 할로윈’과 ‘2026 크리스마스’는 각각 캐릭터 10종을 담은 팩으로, 가격은 팩당 미화 3.90달러이며 한 번만 결제합니다. 구매한 캐릭터는 일 년 내내 사용할 수 있습니다. 환경설정 → 캐릭터의 드롭다운에서 선택하고 10종의 움직임을 미리 볼 수 있습니다.

</details>

<details>
<summary><b>Premium을 새 Mac으로 옮길 수 있나요?</b></summary>

네. 구매 후 환경설정 → Premium의 `복구 코드 복사…`에서 recovery code(복구 코드)를 안전한 곳에 보관하면 새 Mac에서 Premium을 이전할 수 있습니다. 이전이 완료되면 기존 Mac의 권한은 다음 온라인 확인 때 해제됩니다. 서버 확인에 연결할 수 없는 동안에는 마지막으로 검증된 권한을 최대 30일간 사용할 수 있습니다.

</details>

<details>
<summary><b>GitHub 아이디 없어도 다운로드 받을 수 있나요?</b></summary>

네. `yooongZa/DiskOUT` 은 public 저장소이고, GitHub Releases 의 DMG 도 anonymous 다운로드가 됩니다. GitHub 가입 / 로그인 없이도 그냥 받으실 수 있습니다.

</details>

<details>
<summary><b>Intel Mac 도 되나요?</b></summary>

현재 빌드는 Apple Silicon 전용입니다. Intel 빌드는 계획에 없습니다.

</details>

<details>
<summary><b>"비정상 추출" 알림이 떠요</b></summary>

DiskOUT 의 자동(잠자기) 추출은 정상 unmount 단계를 먼저 시도하기 때문에 보통은 알림이 뜨지 않습니다. 그래도 뜬다면 보통 다음 경우입니다.

- **사용 중이거나 normal 응답이 늦음**: **강제 마운트 해제 허용**이 ON인 개별 추출·“추출하고 잠자기”·뚜껑 닫기에서 busy 응답 또는 2초 동안 clean callback이 없으면 `Whole|Force`를 1회 시도합니다. idle/display/forced sleep은 Force를 사용하지 않습니다.
- **macOS 가 먼저 추출을 시작한 케이스**: 잠자기 직전 다른 시스템 컴포넌트가 먼저 시도.

해결: 외장에 액세스하던 앱을 종료한 뒤 잠자기, 또는 환경설정에서 **강제 마운트 해제 허용**을 끄세요.

</details>

---

## 알려진 제한

- **클램셸 모드**에서 외장 모니터로 작업하면 덮개를 닫아도 디스크를 계속 사용할 수 있습니다. 다시 연결한 SSD도 바로 마운트됩니다. Mac이 실제로 잠들면 잠자기 설정을 따릅니다.
- **잠자기 원인 판별**: macOS public IOKit 알림은 Apple 메뉴·전원키·앱/명령 같은 정확한 요청자를 알려주지 않습니다. 원인을 active/unknown으로 판정해도 Whole normal은 실행하며, 원인 판별은 Force 허용 여부에만 사용합니다.
- **사용 중 드라이브**: 개별 추출·뚜껑 닫기·“추출하고 잠자기”는 busy 응답 또는 2초 무응답 뒤 force unmount(강제 마운트 해제)를 1회 시도할 수 있어 진행 중인 작업이 끊길 위험이 있습니다. idle/display/forced sleep은 normal Whole만 사용합니다.
- **잠자기 직후 케이블 분리**: 자동 추출의 clean callback(정상 완료 응답)이 오기 전에 케이블을 뽑거나 추출이 실패한 디스크를 뽑으면 macOS 비정상 추출 경고가 나타날 수 있습니다. 성공 알림을 확인한 뒤 분리해야 합니다.
- **재마운트 신뢰도**: DiskOUT이 clean 추출한 정확한 동일 디스크만 다음 wake 후 재마운트합니다. 물리적으로 이미 빠진 디스크는 앱이 다시 마운트할 수 없습니다.

자세한 기술적 제한 사항은 [릴리스 노트](https://github.com/yooongZa/DiskOUT/releases) 참고.

---

## 전체 기능

<details>
<summary>기능 매트릭스 펼치기</summary>

| 기능 | 설명 |
|---|---|
| 메뉴바 드롭다운 | 연결된 외장 드라이브 목록. stale cache(오래된 캐시)는 즉시 표시하고 background refresh(백그라운드 갱신) 완료 후 메뉴를 다시 채워 창 열림 지연을 줄임. 갱신 실패 시 기존 cache 를 유지하고 실패 row(행)를 표시. **갱신 source 는 DA event-driven 인벤토리가 1순위** → SD 카드 삽입으로 `storagekitd` 가 막혀도 메뉴 즉시 정상 |
| **메뉴바 아이콘 = 캐릭터/⏏ + 마운트 개수** | 숫자와 기본 캐릭터 13종은 무료. 캐릭터는 사용량에 따라 쉬기/움직이기/빠르게 움직이기를 제공하고, 할로윈 팩은 실제 0~9개를 숫자 의미가 있는 캐릭터에 자동 연결하고, 10개 이상은 정확한 숫자로 표시. 기본 2개 자전거는 활동에 따라 쉬거나 움직이고, 활동이 많으면 더 빠르게 움직이며 휴식 중 Zzz가 떠오름. 기본 셋의 13개 이상은 숫자로 대체하며 추출 진행·결과가 애니메이션보다 우선. 동작 줄이기와 잠자기에는 재생 정지. |
| **기본 캐릭터 13종** | 0~12개에 맞춰 바뀌며 얼굴과 비율을 통일. 2는 일반 자전거, 3은 끝이 뾰족한 세발낙지, 8은 여덟 다리 문어, 9는 아홉 꼬리 구미호. 보통 활동은 프레임당 120ms, 고활동은 80ms. 자전거는 8프레임, 나머지는 6프레임으로 재생하며 유휴 시 잠드는 모습으로 전환. |
| **할로윈 숫자 캐릭터 0~9** | 0 호박 · 1 숫자 1 모양 지팡이 · 2 할로윈 자전거 · 3 케르베로스 · 4 네 발로 걷는 책상 · 5 마녀 모자를 쓴 별 · 6 여섯 방향 거미줄 · 7 숫자 7 모양 낫 · 8 여덟 다리 거미 · 9 구미호. 실제 디스크 개수에 맞춰 자동으로 바뀌며, 10개 이상은 숫자로 표시. |
| **읽기/쓰기 활동 표시** | 외장에 읽기·쓰기 I/O 가 진행 중이면 메뉴바 숫자 옆 작은 systemBlue `●` + "읽는 중 / 쓰는 중 — 분리하지 마세요" tooltip (업데이트 알림의 빨간 `●` 와 색으로 구분). 메뉴에서는 **그 디스크 항목 옆에만** 파란 `●` — 어떤 디스크가 바쁜지 바로 식별하고, tooltip 으로 읽기·쓰기·둘 다를 구분. 물리 디스크 I/O 카운터(IORegistry)를 1.5s 폴링, 볼륨→물리 매핑은 parent-walk 로 RAID·APFS 합성·직결 모두 처리. 읽기는 background 인덱싱 오탐 방지로 임계가 높음. 추출 뒤 최신 마운트 목록과 물리 매핑이 확인되면 해당 디스크의 파란 점을 제거하고, 아직 마운트된 다른 디스크의 활동 상태는 유지. 외장 있을 때만 가동 (배터리) |
| **디스크 용량 / 사용률** | 드라이브 이름 옆에 남은 용량을 표시합니다. 포인터를 올리면 사용률도 볼 수 있습니다. |
| Finder 열기 / 개별 추출 | 드라이브 이름을 누르면 Finder에서 열립니다. ⏏ 버튼, 우클릭 또는 Control-클릭으로 해당 드라이브를 추출합니다. |
| **쓰는 중 추출 확인** | 쓰는 중인 디스크를 개별 추출하거나 **“추출하고 잠자기”**를 실행하면 확인 대화상자(취소가 기본). 설정이 켜진 뚜껑 닫기는 확인 없이 busy 또는 2초 무응답 뒤 Force가 가능하고, idle/display/forced sleep은 Force하지 않음 |
| **점유 앱 끄고 재시도** | 개별 추출 실패 시 디스크를 잡고 있는 앱 중 *끌 수 있는 일반 앱*이 있으면 알림에 "앱 종료 후 재시도" 버튼. 누르면 graceful 종료(`forceTerminate` 안 씀) → 1회 재추출. Finder · 시스템 데몬 · 자기 자신 제외 |
| 드라이브를 사용하는 앱 | 선택한 드라이브와 그 안에 저장된 디스크 이미지에서 파일을 열어 둔 앱을 표시합니다. 새로고침 버튼이나 ⌘R로 다시 조회합니다. |
| 모두 추출 | 메뉴나 단축키로 실행합니다. 자동 제외 장치도 검사하되 사용하지 않는 드라이브만 정상 추출합니다. |
| **추출하고 잠자기** | 메뉴 항목. 물리 디스크별 DA Whole normal을 병렬 실행하고, **강제 마운트 해제 허용**이 켜져 있으며 busy 또는 2초 동안 clean callback이 없으면 `Whole|Force`를 1회 시도. 10초 안에 모두 clean 성공해야 `pmset sleepnow`를 실행. clean 추출 대상은 실제 wake에서 동일 물리 미디어일 때 재마운트 |
| 전역 단축키 (추출) | 기본 <kbd>⌥</kbd><kbd>⌘</kbd><kbd>E</kbd> (한/영 IME 무관, 물리 키 코드 비교). 환경설정에서 E 기반 preset(프리셋) 변경 가능 |
| 전역 단축키 (마운트) | 기본 <kbd>⌃</kbd><kbd>⌘</kbd><kbd>E</kbd> — 마운트 안 된 외장 일괄 마운트. 환경설정에서 변경 가능 |
| 메뉴바 아이콘 우클릭 또는 Control 클릭 | 자동 제외 장치와 Time Machine을 건너뛰고 사용하지 않는 드라이브만 정상 추출합니다. 설정 → 디스크에서 끄면 메뉴를 엽니다. |
| **마운트 안 된 외장 마운트** | 메뉴에 "마운트 안 된 외장" 섹션 자동 노출 (후보 있을 때만). 클릭 = 마운트, <kbd>⌘</kbd>+클릭 = 마운트 + Finder 열기 |
| **마운트/미마운트 상태 정합성** | Disk Arbitration에서 마운트된 드라이브와 마운트 해제된 드라이브를 함께 확인합니다. 앱 시작 직후 목록이 준비되기 전에는 `diskutil list -plist external`로 조회합니다. |
| **디스크 종류 아이콘** | `diskutil info -plist` 의 SD card 신호가 확인되면 `sdcard` 아이콘, 그 외 외장은 `externaldrive` 계열 아이콘 사용 |
| **시스템 잠자기 시** 자동 추출 | 환경설정 → 디스크에서 설정. idle sleep·Apple 메뉴/전원키·active/unknown 판정 모두 whole-disk DA normal unmount를 시도. 원인 판별은 Force 정책만 결정 |
| **화면 꺼질 때도 자동 추출** (옵션) | 환경설정 → 디스크에서 설정, default OFF. `pmset sleep=0` (자동 sleep 끈) 환경의 도킹 분리 사고 방지. whole-disk DA normal unmount만 시도하고 화면이 켜지면 성공한 디스크를 재마운트 |
| **wake / 화면 켜질 때 재마운트** | DiskOUT이 clean 추출한 정확한 동일 물리 디스크만 재마운트. enumerate(열거) 안 되면 사용자가 분리한 것으로 보고 silent |
| **DMG / sparseimage 제외** | 마운트된 이미지는 `hdiutil info -plist` 1초 timeout + `diskutil info` fallback, unmounted 후보는 `BusProtocol == "Disk Image"` 로 제외 |
| 추출 경로 | 수동·lid·idle·display·forced sleep·“추출하고 잠자기” 등 DiskOUT이 실행하는 모든 추출은 DA `Whole` normal로 시작. 정책과 **강제 마운트 해제 허용**이 모두 허용한 경로는 busy 또는 2초 clean 무응답 시 `Whole|Force`를 물리 디스크·회차당 최대 1회 제출. 물리 분리·unknown error 뒤에는 Force하지 않음 |
| 결과 알림 | **무음** banner + 메뉴바 아이콘 ✓/!/✗ (circle 계열 심볼로 통일). 부재 중 발생하거나 negative 결과 (실패·재마운트 실패·sleep 추출 실패) 만 **알림 센터에 보관**, 본인 trigger + 성공은 banner 만 잠깐 표시 |
| 병렬 추출 | `DispatchGroup` 으로 N개 드라이브 동시 추출 |
| **로그인 시 자동 실행** | 환경설정 → General에서 설정. `SMAppService.mainApp` 사용. `.requiresApproval`이면 혼합 상태와 “로그인 항목 허용 필요” 라벨을 표시하고 시스템 설정으로 안내 |
| **환경설정 창** | <kbd>⌘</kbd><kbd>,</kbd> 또는 메뉴의 “설정…”. 설정 창은 일반(실행·언어·알림·진단), 디스크(자동 추출·제외 디스크·단축키), 캐릭터, 정보 네 탭으로 구성한다. |
| **단축키 충돌 자동 정정** | 추출 / 마운트 / 추출하고 잠자기 단축키가 같은 preset 으로 저장되면 충돌 감지 + 다른 preset 으로 자동 이동 + alert |
| **단축키·권한 안내** | 전역 단축키는 손쉬운 사용 권한 없이 동작합니다. 등록 충돌은 메뉴에서 안내하며, 알림 권한이 차단된 경우 시스템 설정으로 이동할 수 있습니다 |
| **알림 세부 제어** | 전체 알림, 성공 알림, 실패 알림을 각각 토글. 기본은 모두 ON. macOS 시스템 설정에서 알림이 차단됐으면 상태를 표시하고 해당 설정을 바로 열 수 있음 |
| **다국어 (ko + en + ja + zh-Hans)** | `Localizable.xcstrings` 280개 키. 시스템 선호 언어 목록 전체에서 첫 지원 언어를 자동 선택하고, 모두 미지원이면 영어로 fallback. 환경설정 General → Language에서 시스템 따라가기 또는 명시 언어 선택 가능 |
| **자동 업데이트 (Sparkle 2)** | 24시간 주기로 백그라운드 체크. 새 버전 발견 시 다이얼로그 안 띄우고 **메뉴바 아이콘에 작은 systemRed `●` + 메뉴 안 "X.Y.Z 업데이트…" 항목 (같은 빨간 점 prefix)** 으로만 표시 (gentle reminder). 사용자가 클릭하면 상태 메뉴를 닫은 뒤 Sparkle 확인을 시작하고, 확인 중·업데이트 안내·업데이트 없음/오류 modal 단계에서 전면 표시를 제한된 횟수로 다시 요청. EdDSA(Ed25519) + Apple Code Signing 이중 검증. appcast 호스팅은 GitHub Pages, DMG 호스팅은 GitHub Releases — 무료 운영 |
| **Per-disk 자동 추출 제외** | 설정 → 디스크에서 자동 추출을 제외할 볼륨을 고른다. Volume UUID 기반 (케이블 슬롯 바뀌어도 유지). 자동 path 만 영향, 명시적 추출은 그대로. |
| **Time Machine 자동 보호** | TM 백업 디스크 자동 식별 (`Backups.backupdb` / `.com.apple.timemachine.donotpresent` 검사) → 첫 등장 시 자동 추출에서 제외 + 1회 알림. 메뉴에 시계 아이콘 + Time Machine badge(배지) 표기 (macOS 14+, 13은 괄호) |
| **외장 라이브러리 앱 처리** | 환경설정 → 디스크 토글 (default OFF). ON이면 자동 sleep/display sleep 또는 **“추출하고 잠자기”** 직전에 Music / Photos를 정상 종료해 외장 라이브러리 lock을 풀고, wake 후 종료했던 앱만 백그라운드에서 한 번 재실행. 겹친 sleep 이벤트도 재실행 기록을 잃지 않음 |

</details>

---

## 개발자 안내

<details>
<summary>빌드 · 설치 · 기술 메모 펼치기</summary>

### 기술 스택

| 항목 | 값 |
|---|---|
| Bundle ID | `com.yongza.ejectdrives` |
| Hardened Runtime | YES |
| App Sandbox | **NO** (`ENABLE_APP_SANDBOX = NO`) |
| 빌드 시스템 | Xcodegen + xcodebuild |
| 진입점 | `main.swift` (명시적 `NSApplication.shared.run()`) |
| 디스크 작업 | 모든 추출은 `Disk Arbitration API`의 whole-disk normal. 허용된 경로는 busy 또는 2초 clean 무응답 시 whole-disk Force 1회. clean 추출은 정확한 BSD+연결 세대+IOMedia ID가 유지될 때 다음 wake에 whole-disk remount |

### 파일 구성

```
diskOUT/
├── AppDelegate.swift            # 메인 로직 (diskutil 실행, 메뉴 캐시, sleep/wake 처리)
├── LanguageRuntime.swift        # 언어 협상·저장값 검증·안전한 재시작 정책
├── PaddleBilling.swift          # Paddle checkout·서명 lease·Keychain 상태
├── PremiumAccessPolicy.swift    # fail-closed entitlement 검증 정책
├── StatusCharacterAnimator.swift # 0~12 메뉴바 character animation
├── StatusItemPresentation.swift # 무료/Premium 표시와 Preview build 경계
├── Localizable.xcstrings        # ko + en + ja + zh-Hans 번역 (Xcode String Catalog, 280 키)
├── main.swift                   # 명시적 entry point (NSApp.run)
├── Info.plist                   # bundle metadata (xcodegen 자동 생성)
├── DiskOUT.entitlements         # 빈 plist. project.yml 의 entitlements 명시 함정 방지용
├── project.yml                  # xcodegen 설정 (sandbox OFF)
├── DiskOUT.xcodeproj/           # Xcode 프로젝트 (xcodegen 으로 재생성 가능)
├── Tests/LanguageRuntimePolicyTests.swift # 언어 fallback·저장값·재시작 상태 테스트
├── CHANGELOG.md
└── README.md
```

### 빌드

**한 번만 (프로젝트 생성)**

```bash
cd ~/Projects/diskOUT
xcodegen generate                  # project.yml → DiskOUT.xcodeproj
```

**매 빌드**

```bash
cd ~/Projects/diskOUT
BUILD_WORK_DIR="/private/tmp/diskout-build.$(uuidgen)"
xcodebuild -project DiskOUT.xcodeproj -scheme DiskOUT -configuration Release \
  -derivedDataPath "$BUILD_WORK_DIR/DerivedData" build
printf 'Built app: %s\n' "$BUILD_WORK_DIR/DerivedData/Build/Products/Release/DiskOUT.app"
```

설치하려면 아래 rollback(롤백) 가능한 절차를 사용합니다. 또는 Xcode에서 `DiskOUT.xcodeproj`를 열고 <kbd>⌘</kbd><kbd>R</kbd>을 누릅니다.

### 캐릭터 미리보기

환경설정 → 캐릭터의 드롭다운에서 컬렉션을 고르면 앞 10종이 5열×2행으로 나타나 잠들기·기상·활동·고활동을 자동으로 보여줍니다. 무료·보유 항목은 즉시 적용하고, 미구매 시즌 팩은 현재 적용 항목을 유지하며 미리 볼 수 있습니다. 기본 캐릭터 13종은 무료이며 디스크 사용에 따라 자동으로 움직입니다. 유료 시즌 팩 적용은 서명된 권한을 확인하고, 실제 상품 ID가 없는 빌드에는 준비 중으로 표시합니다.

### 로컬 빌드 설치와 복구

새 빌드 검증이 안 끝났을 때 권장. 기존 .app 을 먼저 백업 후 교체.

```bash
set -euo pipefail

# 1. 명시된 임시 경로에 빌드하고 bundle ID 검증
cd ~/Projects/diskOUT
INSTALL_WORK_DIR="/private/tmp/diskout-install.$(uuidgen)"
SOURCE_APP="$INSTALL_WORK_DIR/DerivedData/Build/Products/Release/DiskOUT.app"
TARGET_APP="$HOME/Applications/DiskOUT.app"
BACKUP_APP="$HOME/Applications/DiskOUT.app.backup.$(uuidgen)"
xcodebuild -project DiskOUT.xcodeproj -scheme DiskOUT -configuration Release \
  -derivedDataPath "$INSTALL_WORK_DIR/DerivedData" build
[ "$(plutil -extract CFBundleIdentifier raw -o - "$SOURCE_APP/Contents/Info.plist")" = \
  "com.yongza.ejectdrives" ]

# 2. 정확한 process(프로세스)만 종료하고 기존 앱을 고유 경로에 백업
mkdir -p "$HOME/Applications"
pkill -x DiskOUT 2>/dev/null || true
if [ -e "$TARGET_APP" ]; then
  mv "$TARGET_APP" "$BACKUP_APP"
  printf 'Rollback backup: %s\n' "$BACKUP_APP"
else
  BACKUP_APP=""
  printf 'Rollback backup: none (기존 설치 없음)\n'
fi

# 3. 검증한 산출물만 설치·실행
ditto "$SOURCE_APP" "$TARGET_APP"
xattr -cr "$TARGET_APP"
open "$TARGET_APP"

# 4. 검증
log show --predicate 'subsystem == "com.yongza.ejectdrives"' --info --last 1m
```

문제가 있으면 위에서 출력된 정확한 backup(백업) 경로를 `BACKUP_APP`에 넣고, 현재 앱도 삭제하지 말고 고유한 failed 경로로 옮긴 뒤 복구합니다.

```bash
set -euo pipefail
TARGET_APP="$HOME/Applications/DiskOUT.app"
BACKUP_APP="<위에서 출력된 Rollback backup 절대 경로>"
FAILED_APP="$HOME/Applications/DiskOUT.app.failed.$(uuidgen)"
[ -d "$BACKUP_APP" ]
pkill -x DiskOUT 2>/dev/null || true
mv "$TARGET_APP" "$FAILED_APP"
mv "$BACKUP_APP" "$TARGET_APP"
open "$TARGET_APP"
printf 'Failed build preserved at: %s\n' "$FAILED_APP"
```

검증이 끝난 백업·failed 앱은 Finder의 휴지통으로 옮겨 정리합니다.

### 옵션 변경 위치

대부분은 메뉴의 **설정…** 에서 바로 변경. 코드 수정이 필요한 항목만:

| 바꿀 것 | 위치 |
|---|---|
| 단축키 preset 추가 | `AppDelegate.swift` 의 `SettingsHotkeyPreset` |
| 자동추출 기본값 | `SleepEject.enabled` 의 default 값 |
| 재마운트 backoff 간격 | [AppDelegate.swift](AppDelegate.swift)의 `tryRemount(target:delays:operationID:shouldContinue:)` 호출부 |
| 메뉴 텍스트 | `populateMenu(_:snapshot:isRefreshing:)` 의 문자열 |

키 코드는 Carbon `Events.h` 의 `kVK_ANSI_*` 상수 참조.

### 진단 메모 — `NSStatusBarWindow` height = 0

초기 빌드 중 메뉴바에 status item 이 표시되지 않는 문제 발생. 코드는 100% 정상 동작 (NSLog 출력, statusItem / button / image 모두 정상 생성) 인데 메뉴바엔 안 보였음. 진단:

```
DIAG: NSApp.windows.count=1
DIAG window: class=NSStatusBarWindow frame=(0.0, 0.0, 32.0, 0.0) visible=true level=25
                                                            ^^^ height=0
```

`NSStatusBarWindow` 가 process 안에는 만들어졌지만 `WindowServer` 에 등록되지 않거나 height=0 으로 갇혀 있었음. macOS 26 의 새 정책 또는 status item 시스템의 미묘한 변경으로 추정.

**우회 코드** (`AppDelegate.swift` 의 `setupStatusItem`):

```swift
if let win = button.window {
    let thickness = NSStatusBar.system.thickness
    win.setFrame(NSRect(x: 0, y: 0, width: 32, height: thickness),
                 display: true, animate: false)
    win.orderFrontRegardless()
}
```

이 두 줄이 빠지면 메뉴바에 표시되지 않음.

### 진단 메모 — 외장 드라이브 필터

원래 필터:

```swift
guard !isInternal, isBrowsable, (isEjectable || isRemovable) else { continue }
```

macOS 26 에서는 Thunderbolt 외장 SSD / 일부 USB 가 `isEjectable=false, isRemovable=false` 로 보고되는 케이스 발견. 수정:

```swift
guard !isInternal, isBrowsable, isLocal else { continue }
```

`isLocal` 가드로 네트워크 마운트만 제외. 외장 디스크는 모두 통과.

### 다른 깨알 정보

- **노치 모델**: status items 가 메뉴바 좌측 (앱 메뉴 옆) 에도 배치될 수 있음 — 우측이 가득 차면 노치 너머 좌측에 등장.
- **`com.apple.provenance` xattr**: macOS 의 fileprovider 서비스 (iCloud Drive / OneDrive 등) 가 `~/Documents/` 안의 파일에 자동으로 붙임. codesign 이 이걸 보면 "resource fork, Finder information, or similar detritus not allowed" 로 사인 거부. `xattr -cr` 로 정리해도 곧 다시 붙음. **빌드는 `/tmp/` 등 fileprovider 영향 없는 곳에서 하는 게 안전.**
- **CGWindowList 의 한계**: `kCGWindowOwnerName == "DiskOUT"` 검색으로 윈도우 0개라도 메뉴바에 떠 있을 수 있음. `ControlCenter` 가 status item 의 view 를 자체 윈도우 안에 그리는 케이스가 있어 외부에서는 안 보임.
- **`ProcessRunner` stdout/stderr drain**: `Process` 의 stdout/stderr 를 `readabilityHandler` 로 비동기 drain 하고 종료 후 남은 data 도 회수. `lsof` 는 3초 timeout, `pmset sleepnow` 는 5초 timeout.

</details>

---

<div align="center">

**DiskOUT** · © 2026 LIMOD · All rights reserved

[릴리즈](https://github.com/yooongZa/DiskOUT/releases) ·
[변경 내역](https://github.com/yooongZa/DiskOUT/releases) ·
[이슈](https://github.com/yooongZa/DiskOUT/issues) ·
[이용약관](TERMS.md) · [환불 정책](REFUND_POLICY.md) · [개인정보 처리방침](PRIVACY.md)

</div>

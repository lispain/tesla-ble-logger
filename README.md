# 테슬라 블루투스 주행 기록 앱

TesDrive 없이, 아이폰이 블루투스(BLE)로 테슬라 차량과 직접 연결해서 주행 구간을 기록하는 개인용 앱입니다.
구간 CSV는 TesDrive 내보내기와 같은 열 형식으로 나옵니다.

> ⚠️ 이 코드는 Xcode가 없는 환경에서 작성되어 **빌드 검증이 안 된 상태**입니다.
> GitHub Actions 첫 빌드에서 컴파일 오류가 나올 수 있고, 실차 페어링/기록도 아직 확인되지 않았습니다.

## 구조

- SwiftUI 앱, iOS 16 이상
- BLE 통신: [TeslaBLEKeyKit](https://github.com/misakatao/TeslaBLEKeyKit) 0.1.0 (SPM)
  - `TeslaPrivateKey.generate()` 키 생성, `TeslaPairing.requestPairing(...)` 키 등록 요청
  - `BLEConnection(vin:)` 연결, `TeslaVehicle.getVehicleData()` 차량 데이터 조회
  - 기어(`driveState.shiftState`), 속도, 누적거리(`odometerInHundredthsOfAMile`),
    배터리(`chargeState.batteryLevel`), 차량 위치(`locationState`)
- 기록: 기어 P→D/R 구간 시작, D/R→P 후 60초 주차 시 구간 종료.
  거리는 누적거리 차이, 없으면 GPS 거리 합산. 급가속/급감속/과속은 속도 샘플로 셉니다.
- 개인키와 VIN은 앱 안에서 입력/생성되어 iOS Keychain에만 저장됩니다. 코드에 비밀값이 없습니다.

## IPA 만들기 (맥 없이)

⚠️ **폴더째 올리면 안 됩니다.** zip을 풀어 나온 **내용물**이 저장소 루트에 바로 와야 합니다.
루트에 `project.yml`, `TeslaBLELogger/`, `.github/`가 보여야 하고,
`tesla-ble-logger/project.yml`처럼 한 단계 안에 들어가 있으면 Actions 빌드가 뜨지 않습니다.

1. GitHub에 새 저장소를 만들고, zip을 풀어 나온 내용물 전체를 루트에 올립니다.
   (git으로 올리는 게 가장 확실합니다. 웹 업로드는 숨김 폴더인 `.github`가 빠질 수 있습니다.)
2. 저장소 루트에 `.github/workflows/build-ipa.yml`이 있는지 확인합니다.
   없으면 **Add file → Create new file**에서 파일명을 `.github/workflows/build-ipa.yml`로 입력하고,
   이 패키지의 같은 파일 내용을 그대로 붙여 넣어 커밋합니다.
3. 저장소의 **Actions** 탭 → **Build unsigned IPA** → **Run workflow**를 누릅니다.
   (main 브랜치에 올리면 자동으로 한 번 실행되기도 합니다.)
4. 빌드가 끝나면 실행 결과 하단의 **Artifacts**에서 `TeslaBLELogger-unsigned-ipa`를 내려받습니다.
5. 압축을 풀면 `TeslaBLELogger-unsigned.ipa`가 나옵니다.
6. 빌드가 실패하면 Actions 실행 화면의 빨간 단계 로그를 그대로 복사해서 보내 주세요. 그걸로 고칠 수 있습니다.

## SideStore로 설치

1. IPA 파일을 아이폰으로 옮깁니다 (파일 앱 등).
2. SideStore → My Apps → + → IPA 선택.
3. 설치 후 설정 → 일반 → VPN 및 기기 관리에서 개발자 앱을 신뢰합니다.
4. **LiveContainer 안에 넣지 마세요.** 백그라운드 블루투스/위치 기록과 차량 키 보관 때문에
   SideStore로 따로 설치하는 쪽이 안정적이고 안전합니다.
5. 무료 Apple ID 서명은 7일마다 만료됩니다. SideStore 자동 갱신(Wi-Fi + LocalDevVPN)을 켜 두세요.
   만료된 동안은 기록이 빠집니다.

## 차량 페어링

1. 앱의 **페어링/설정** 탭에서 VIN 17자리를 입력합니다.
2. 차량 근처에서 **차량에 키 등록 요청**을 누릅니다.
3. 차량 화면에 키 추가 안내가 뜨면 카드키를 센터콘솔에 대고 승인합니다.
   (라이브러리 타임아웃이 10초라 카드키를 미리 준비하세요. 실패하면 다시 누르면 됩니다.)
4. 블루투스와 위치 권한을 허용합니다. 위치는 **항상 허용**이어야 백그라운드 기록이 됩니다.
5. **상태** 탭에서 **기록 시작**을 누릅니다. 기어/속도/배터리/누적거리가 뜨면 연결된 겁니다.

## CSV 내보내기

- **구간** 탭 → **CSV 내보내기** → 공유 시트로 파일 앱, 구글 드라이브 등에 저장합니다.
- 열 형식은 TesDrive 내보내기와 같습니다. 출발지/목적지는 소수점 2자리 좌표 문자열입니다.
- 사용 에너지(kWh)는 설정에 배터리 용량을 입력한 경우에만 배터리 변화로 추정합니다.
  비워 두면 에너지와 전비 칸이 비어 나옵니다.

## 알려진 한계

- **빌드/실차 미검증**: 첫 Actions 빌드와 실차 테스트에서 오류가 나올 수 있습니다.
- **백그라운드 기록**: 앱을 강제 종료하면 기록이 멈춥니다. TeslaBLEKeyKit의 BLE 연결은
  CoreBluetooth 상태 복원을 지원하지 않아, 시스템이 앱을 종료한 뒤 블루투스 이벤트로
  자동 재시작되는 경로는 없습니다. 출발 전에 앱이 살아 있는지 확인하세요.
- **속도 단위**: BLE drive_state의 속도 단위가 문서에 없어 mph로 가정해 km/h로 변환합니다.
  실차에서 계기판 속도와 비교해 확인이 필요합니다. (`TeslaBLEService.sample(from:)` 참고)
- **폴링 방식**: 데이터 구독이 없어 주행 중 2초, 주차 중 5초 간격으로 조회합니다.
  짧은 구간이나 기어 전환 시각은 몇 초 오차가 있을 수 있습니다.
- **폰이 차 안에 있어야** 합니다. 블루투스가 끊기면 그 구간은 기록되지 않거나 중간에 확정됩니다.
- 번들 ID는 `com.example.teslablelogger` 자리표시자입니다. 필요하면 `project.yml`에서 바꾸세요.

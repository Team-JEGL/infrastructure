# R2 관리자 패스키 오프라인 계약

기준은 cez/b11291fc의 a5670e9이다. 해당 커밋의 r2-check 디렉터리를 별도
임시 경로에 추출해 PYTHONPATH에 둔다. 이 디렉터리에서 기존 Python 3.14,
webauthn 3.1.0, Playwright 1.58.0과 Chromium으로
`timeout 60 python -B -m unittest -v test_r2_passkey test_gate test_once`를 실행한다.
테스트는 가상 CTAP2, 임시 SQLite, 합성 Snapshot과 MockWire만 사용한다.

## 신뢰 경계

실사용 차단. 호스트만 Transaction(expected, registration_nonce, registration_raw,
trusted_digest, read, ledger, wire)를 구성한다. 외부 입력으로 이 인자를 지정하지 않는다.
expected는 독립적으로 확인한 계정 ID/버킷의 SHA-256 소문자 hex다.
등록 때 신뢰된 호스트가 만든 32바이트 난수로 registration_challenge를 생성하고
별도 신원 확인으로 관리자와 등록 응답 원문을 연결해야 한다. trusted_digest(admin)는
그 원문의 SHA-256 32바이트를 독립 저장소에서 가져온다. 요청 본문에서 계산한 값을
그대로 신뢰하지 않는다. 등록 시도, 신원 확인, 저장소 구현은 제공하지 않는다.
등록 응답 재검증과 두 승인에서 동일한 핀을 요구한다. 핀 부재·폐기·불일치,
UV 또는 단일 장치 판정 실패는 차단한다. 가상 등록은 신원이나 하드웨어 출처 증명이 아니다.

## 거래

1. 한 거래에 한 객체를 유지한다. options()의 JSON을 비공개 관리자 화면에만 제공한다.
   challenge는 공백 없는 UTF-8 JSON 배열의 base64url 인코딩이다.
   [origin, 관리자, MN56, action, nonce, transaction, fingerprint, expires_at] 순서다.
   테스트 전용 origin은 https://mn56-r2.test 이며 관리자는 mn56-r2-admin이다.
2. 첫 작업은 MN56/R2/read-credentials다. approve(응답 JSON 원문 bytes)가
   confirm_target을 반환할 때만 다시 options()를 요청한다. 검증 콜백은 발급한
   Challenge 전체와 서명을 대조하고 Verified(관리자, 발급한 Challenge) 또는 None을 반환한다.
3. 전체 지문과 비공개 대상 및 무료 범위를 대조한 뒤 새 nonce로
   MN56/R2/HeadBucket-once/free-confirmed를 별도 승인한다. 두 단계 모두 같은 키와
   UV가 필요하며 거래와 Unix 만료 초를 공유한다. 거래 수명은 최대 60초다.
   Gate가 원장 소진을 커밋한 뒤 모의 HEAD를 한 번 시도한다. 실패·만료·예외 시
   객체를 폐기하고 재시도하지 않는다. 호스트는 원장 초기화나 복원을 허용하지 않는다.

실제 신뢰 저장소, 비공개 화면, 전송 채널, 키 로더와 실통신은 연결하지 않는다.
카운터 비교는 등록과 해당 거래 내부에 한정된다. 응답·지문·예외를 기록하지 않는다.

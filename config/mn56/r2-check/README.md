# MN56 R2 단일 점검 · 오프라인 전용

실행 차단 유지. HTTP 서비스, 실제 자격 증명 로더, 패스키 검증기, 서명 및 네트워크
전송은 연결하지 않는다. 서비스 토큰만으로 관리자 두 단계 승인을 대체할 수 없다.
cez/c217fa51 bd7b2d6 preflight.py의 HeadBucket 상태 매핑만 따른다.
fal 및 객체 조회가 가능한 check()는 호출하지 않는다.

## 패스키 담당자용 모의 통합 계약

신뢰된 호스트가 Gate(expected, verify, read, ledger, wire)를 거래마다 한 번 구성한다.
expected는 별도로 확인한 소문자 계정 ID + "/" + 버킷 이름의 ASCII SHA-256
소문자 64자리다. read()는 테스트용 불변 Snapshot을 반환한다. ledger는 모든 작업자가
공유하는 절대 Path, wire는 MockWire다. 요청자가 이 의존성을 지정할 수 없어야 한다.

1. gate.challenge()가 반환하는 Challenge(action, nonce, transaction, fingerprint,
   expires_at)를 비공개 관리자 화면에서 확인하고 gate.approve(proof)에 증거를 전달한다.
   nonce와 transaction은 각각 32바이트 난수의 소문자 64자리 hex다. expires_at은
   UTC Unix 초 정수이며 생성부터 최대 60초로 두 단계가 공유한다. 단조 시계도 검사한다.
2. 검증 어댑터의 동기 호출 규약은 verify(expected_challenge, proof) -> Verified(admin,
   challenge) 또는 None이다. 검증된 안정적인 관리자 식별자 문자열과 증거에 결속된
   Challenge 전체를 반환한다. 클라이언트가 보낸 식별자나 기대값을 그대로 반사하지 않는다.
   검증기는 허용된 관리자, 발급자·수신자 MN56, origin·RP ID, 사용자 확인, 만료,
   모든 필드의 무결성을 확인하고 단계별 증거를 원자적으로 한 번만 수락해야 한다.
   필드 직렬화와 서명 검증은 어댑터 책임이다. 테스트의 단순 동등 비교는 인증 기능이 없다.
3. MN56/R2/read-credentials 승인은 읽기만 허용한다. 실제 계산 지문이 expected와
   일치해야 confirm_target을 반환한다. 다시 challenge()를 호출하면 같은 거래와 지문,
   새 nonce, 작업 MN56/R2/HeadBucket-once/free-confirmed가 나온다. 같은 관리자가
   전체 지문과 비공개 대상, 무료 범위를 별도로 확인하고 새 증거로 승인한다.
   원본을 다시 읽지 않는다. 실패 시 해당 Gate는 폐기한다. 재시작 시 진행 중 증거를
   복원하지 않는다. 호스트는 만료된 객체를 폐기한다. 메모리의 물리적 삭제는 보장하지 않는다.

## 단일 호스트 원장 및 전송 경계

test_once.provision이 임시 로컬 SQLite에 대상 하나와 미소모 행 하나를 준비한다.
실행 경로는 mode=rw로 기존 DB만 열며 생성·초기화·재무장하지 않는다.
BEGIN IMMEDIATE와 조건부 UPDATE로 지정 지문의 미소모 행에 두 번째 nonce의 해시를
기록하고 synchronous=EXTRA 커밋이 성공한 뒤에만 모의 전송한다. 소모 기록은
성공 증명이 아니다. 커밋 직후 장애로 전송이 0건이어도 소모 상태를 유지한다.
결과 불명, 재시작, 새 승인도 같은 원장을 다시 사용할 수 없다. DB 잠금·누락·오류는
전송 없이 종료한다. 모든 작업자가 같은 보호된 로컬 파일과 신뢰된 시계를 써야 한다.
파일 교체·복제·과거 백업 복원은 방어 범위 밖이며 발생 시 중단하고 수동 대조한다.

모의 연결은 소켓 개방을 금지하고 계정별 고정 호스트와 /버킷 HEAD만 직렬화한다.
키를 전송기에 전달하지 않는다. 200 reachable, 403 forbidden, 404 not_found 외에는
unknown이다. 리디렉션·재시도가 없다. 실제 TLS·서명·프록시·로그 보장은 검증하지 않았다.
실연동 전 관리자 검증, 비공개 승인 화면, 로깅 차단, 키 출처와 전송 구현을 별도 검토한다.

이 디렉터리에서 `timeout 20 python3 -B -m unittest -v`로 검증한다.

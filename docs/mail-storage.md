# Phase 04·05 이메일 및 오브젝트 저장소

## 로컬 실행

Linux 컨테이너를 지원하는 Docker Compose에서 저장소 루트 기준으로 실행한다. 이 파일은 별도 Compose 프로젝트와 네트워크를 사용한다. 애플리케이션은 호스트의 루프백 포트를 사용하며 SeaweedFS의 내부 관리·데이터 포트에 접근할 수 있는 이 Compose 네트워크에는 연결하지 않는다.

기본 설정 파일은 Git에서 제외된 `secrets/seaweed-s3.json`이다. 다른 위치를 사용하려면 `SEAWEED_S3_CONFIG`에 절대 경로를 지정한다. 아래 구조에서 각 자리표시자를 서로 다른 난수로 바꾸고 호스트에서 본인만 파일을 읽을 수 있게 보호한다. 컨테이너는 이 파일을 읽기 전용으로 마운트하고 SeaweedFS 사용자만 읽을 수 있는 tmpfs에 사본을 만든다.

```json
{
  "identities": [
    {
      "name": "user-service",
      "credentials": [{"accessKey": "<user access key>", "secretKey": "<user secret key>"}],
      "actions": ["Read:user-service", "Write:user-service", "List:user-service"]
    },
    {
      "name": "notification-service",
      "credentials": [{"accessKey": "<notification access key>", "secretKey": "<notification secret key>"}],
      "actions": ["Read:notification-service", "Write:notification-service", "List:notification-service"]
    }
  ]
}
```

```sh
docker compose -f compose.mail-storage.yaml up -d --wait --wait-timeout 90
docker compose -f compose.mail-storage.yaml ps
docker compose -f compose.mail-storage.yaml down
```

| 연결 | 기본값 | 재정의 변수 |
| --- | --- | --- |
| Mailpit SMTP | `127.0.0.1:1025`, 평문 SMTP | `MAILPIT_SMTP_PORT` |
| Mailpit UI/API | `http://127.0.0.1:8025` | `MAILPIT_HTTP_PORT` |
| SeaweedFS S3 | `http://127.0.0.1:8333` | `SEAWEED_S3_PORT` |

SeaweedFS가 시작할 때 두 서비스의 이름으로 버킷을 생성한다. 각 서비스에는 자기 버킷 이름과 자격 증명만 전달한다. `down` 후에도 이름 있는 볼륨에 객체와 메타데이터가 보존된다. Compose 파일 변경으로 문제가 생기면 이전 버전의 파일로 되돌린 뒤 같은 프로젝트의 볼륨을 유지한 채 컨테이너를 재생성한다.

서비스에서는 AWS SDK for Java v2의 `S3Client`와 `S3Presigner`에 동일한 endpoint, region, 자격 증명 공급자와 path-style 설정을 적용한다. 로컬 서명 리전은 `us-east-1`로 통일한다. presigned URL에는 실제 클라이언트가 사용할 호스트를 넣고 서명된 URL을 로그에 남기지 않는다.

Ubuntu CI 러너의 기본 도구로 `bash scripts/mail-storage-smoke.sh`를 실행한다. 스크립트는 임시 자격 증명과 전용 Compose 프로젝트에서 SMTP 수신, S3 객체 작업, presigned GET, 멀티파트 업로드, 서비스 간 접근 거부, 컨테이너 재생성 후 객체 보존을 확인하고 테스트 리소스를 정리한다. 이미지 태그와 digest를 고정하고 각 이미지 인덱스에서 `linux/arm64`를 확인한다.

## 운영 설정

### Resend

- 운영팀이 관리하는 Resend 계정과 발신 서브도메인을 준비한다. Resend가 제시한 SPF와 DKIM DNS 레코드를 등록하고 대시보드에서 도메인 인증 상태를 확인한다. 서비스별 발송 전용 API 키와 인증된 도메인의 발신 주소를 준비한다. [Resend 도메인 인증](https://resend.com/docs/dashboard/domains/introduction)
- SMTP 구성은 호스트 `smtp.resend.com`, 포트 `587`, 필수 STARTTLS, 사용자 `resend`, 비밀번호에 발송용 API 키를 사용한다. API 방식은 HTTPS endpoint `https://api.resend.com`과 같은 용도의 서비스별 키를 설정한다. 자격 증명은 운영 Secret 파일에서 읽는다. [Resend SMTP 설정](https://resend.com/docs/send-with-smtp)
- 공개 무료 한도는 하루 100통, 월 3,000통이다. 실제 계정의 적용 한도와 잔여량, 초과 시 처리 및 청구, 운영 네트워크에서 SMTP 연결과 수신함 도달 여부는 미확인이다. [Resend 요금](https://resend.com/pricing)

### OCI Object Storage

- OCI 테넌시의 네임스페이스, 리전, compartment와 서비스별 비공개 버킷을 정한다. 서비스마다 별도 IAM 주체와 Customer Secret Key 쌍을 사용한다. 필요한 버킷의 객체 조회·업로드·삭제·멀티파트 작업만 허용하고 운영 Secret 파일에서 Access Key와 Secret Key를 읽는다. [OCI Customer Secret Key](https://docs.oracle.com/en-us/iaas/Content/Identity/access/working-with-customer-secret-keys.htm)
- Java SDK에 OCI의 S3 호환 HTTPS endpoint, 대상 리전, 버킷 및 path-style 설정을 외부 설정으로 전달하고 SigV4로 요청한다. endpoint 예시는 `https://<namespace>.compat.objectstorage.<region>.oci.customer-oci.com`이며 실제 리전의 endpoint를 확인한다. 운영에서 SDK 체크섬, 멀티파트, presigned URL과 접근 정책을 검증한다. [OCI 주소 형식](https://docs.oracle.com/en-us/iaas/Content/Object/s3-virtual-style.htm) · [S3 호환 작업](https://docs.oracle.com/en-us/iaas/Content/Object/Tasks/s3compatibleapi_topic-Amazon_S3_Compatibility_API_Support.htm)
- 실제 테넌시의 요금제, 홈 리전, 저장량·요청·송신에 적용되는 무료량과 잔여량, 초과 단가 및 세금은 미확인이다. 집계에는 서비스 전체 사용량을 포함한다. [OCI Always Free](https://docs.oracle.com/en-us/iaas/Content/FreeTier/freetier_topic-Always_Free_Resources.htm) · [OCI 공개 가격](https://www.oracle.com/cloud/storage/pricing/)

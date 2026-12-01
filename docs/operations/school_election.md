# 전교학생회 선거 운영 점검

운영 서버의 저장소에서 `git pull`한 후 호스트에서 실행한다. 현재 Compose의 `app`과
`db` 서비스를 사용한다. Rails 조회 코드는 실행 중인 `app`의 `bin/rails runner -`에
표준 입력으로 전달되므로 이미지 재빌드나 컨테이너 재시작이 필요 없다.

전교투표 관리 화면에서 대상 학교와 `POLL_ID`를 확인한다. `GRADES=all`은 배정된 전체 학급이며,
특정 학년은 `GRADES=4,5,6`처럼 지정한다. 각 학년은 학급 세션의 역사적 학년을 기준으로 선택한다.
기본값인 `POLL_MODE=real`은 정규 선거를 검사한다. 모의 선거는 복제본 ID와
`POLL_MODE=test_run`을 함께 사용한다. 세 명령에 같은 설정을 적용한다.

## 1. 시작 전

```bash
export POLL_ID=123 GRADES=all POLL_MODE=real
./script/school_election_precheck.sh
```

`draft` 상태에서 실행한다. 보고서의 학교 ID, 선거 항목별 기호, 선택 학년의 학급 ID와 대상 인원 수를
운영 화면 및 공식 배정표와 대조한다. 학년을 지정해도 시작 가능 여부는 전체 배정 학급을 기준으로
검사한다. 아직 시작하지 않은 일반 세션은 활성 명단 수를, 재투표 세션은 확정 명단 수를 사용한다.
후보 이름·사진과 공식 배정표의 누락 여부는 운영 화면에서 확인한다.

기본 HTTP 점검 대상은 `https://vote.suksukclass.kr/up`이다. 다른 환경에서는 `HEALTH_URL`에
해당 환경의 `/up` 주소를 지정한다. 점검은 로그인 없이 HTTP 200과 응답 시간을 확인한다.

## 2. 선거 중

```bash
export RUN_DIR=/path/from/precheck
DURATION_SEC=7200 INTERVAL_SEC=10 DB_INTERVAL_SEC=120 ./script/school_election_monitor.sh
```

`RUN_DIR`은 사전 점검이 출력한 경로로 바꾼다. 모니터는 `in_progress` 상태이고 보관되지 않았으며
전교투표 운영이 가능한 선거에서 시작한다. 실행 중 선거가 정상 종료되면 남은 시간 동안 기록을 계속한다.
모니터는 호스트 부하·메모리·디스크, 컨테이너 상태,
`/up`의 응답 코드와 시간, 학급별 진행 수를 기록한다. `voted`는 투표 완료와 기권을 합한 수다.
Docker의 앱 로그에서는 구간별 Rails `Completed` 요청의 상태 코드, 4xx·422·5xx 건수,
평균·최대 응답 시간만 집계한다. 이 수치는 앱 컨테이너 전체 요청 기준이며 `/up` 측정은 별도로 기록한다.
조회는 구간당 최대 5,000줄로 제한하며 한도에 닿으면 표본이 잘렸을 가능성을 기록한다.
진행 중 보고서는 출력된 `REPORT_FILE`에 `tail -f`로 확인한다. `Ctrl-C`로 종료하면 `interrupted`가 남는다.

## 3. 종료 후

```bash
./script/school_election_postcheck.sh
```

운영 화면에서 전교투표 종료를 확정한 다음 실행한다. 전체 현재 세션의 종료 여부를 확인하고,
선택 학년에서는 `Polls::SessionStatusCheck`로 참여·집계를 검사한다. 통과하면 현재 종료 세션에서만
항목별 기호의 득표와 익명 기권·반대 수를 합산한다. 재투표로 대체된 원본 세션은 세 단계의 집계에서 빠진다.
학년 필터를 사용한 경우 해당 학년 합계로 대조한다. 전체 결과를 검산하려면 `GRADES=all`로 실행한다.

각 실행은 `RUN_DIR`에 새 보고서를 만든다. 최초 사용 시 `run.settings`에 `POLL_ID`, `GRADES`,
`POLL_MODE`가 기록된다. 같은 디렉터리를 다시 쓸 때는 학년 목록 순서를 포함해 동일한 값을 지정한다.
설정이 다르면 명령이 중단된다. 경로를 생략하면 `tmp/school_election_runs/` 아래에 새 디렉터리가 생긴다.
결과에는 학생·후보·교사 이름, 학생별 선택, 인증 정보, 로그 원문이 들어가지 않는다.
DB는 읽기 전용 트랜잭션에서 조회한다. `outcome=fail` 또는 0이 아닌 종료 코드는 점검 실패를 뜻한다.
무결성 실패 시 보고서의 학급 세션 ID를 기준으로 운영 화면에서 상태를 확인한다.

## 운영 로그 관리

### Docker 컨테이너 로그

`compose.yaml`에서 `app`과 `db`의 `json-file` 로그를 파일당 `50m` 기준으로 회전하고,
컨테이너별로 현재 파일을 포함해 최대 5개를 보관한다. 평소처럼 `docker compose logs`로 조회하며,
선거 모니터의 `docker logs` 구간별 조회도 같은 형식으로 동작한다.
[Docker 로그 드라이버 문서](https://docs.docker.com/engine/logging/drivers/json-file/)

로그 옵션은 컨테이너 생성 시 적용되므로 배포 시 두 컨테이너를 재생성한다. 선거 운영 시간 밖에 진행하며
기존 데이터 볼륨을 계속 사용한다. 재생성 후에는 새 컨테이너의 로그부터 조회할 수 있다.
[Docker Compose 재생성 문서](https://docs.docker.com/reference/cli/docker/compose/up/)

```bash
docker compose config --quiet
docker compose up -d --no-build --force-recreate app db
docker inspect --format '{{json .HostConfig.LogConfig}}' \
  "$(docker compose ps -q app)" "$(docker compose ps -q db)"
docker compose logs --tail=20 app db
```

두 컨테이너에 `Type=json-file`, `max-size=50m`, `max-file=5`가 적용됐는지 확인한다.

### Nginx 로그 회전

OCI 운영 서버의 Nginx logrotate와 `request_timing.log`는 활성화되어 있다. 호스트를 다시 구성할 때는
Ubuntu·Debian에서 `sudo apt install logrotate`, Oracle Linux에서 `sudo dnf install logrotate`로 설치한다.
패키지가 `logrotate.timer`를 제공하면 `sudo systemctl enable --now logrotate.timer`로 활성화하고
`systemctl list-timers --all logrotate.timer`로 다음 실행 시각을 확인한다. cron 기반 패키지에서는
패키지가 설치한 일일 logrotate 작업이 활성화되어 있는지 확인한다.
[logrotate 실행 방식](https://github.com/logrotate/logrotate/blob/main/logrotate.8.in)

`/etc/logrotate.d/nginx`의 회전 대상에 `/var/log/nginx/request_timing.log`를 포함한다.
`/var/log/nginx/*.log` 규칙을 쓰는 경우 해당 파일도 함께 회전한다. 회전 후에는 기존 `postrotate` 동작이
Nginx 로그 파일을 다시 열도록 한다. 직접 규칙을 구성할 때는 `postrotate`에서 `nginx -s reopen`을
사용할 수 있다. `sudo logrotate -d /etc/logrotate.conf`로 회전 대상과 설정 오류를 확인한다.
[Nginx 로그 회전 문서](https://nginx.org/en/docs/control.html#logs)

### Nginx 응답 시간 로그

Nginx의 `http` 블록에 응답 시간 로그 형식을 정의한다.

```nginx
log_format request_timing
    '$time_iso8601 '
    'method=$request_method uri=$uri status=$status '
    'rt=$request_time '
    'uct=$upstream_connect_time '
    'uht=$upstream_header_time '
    'urt=$upstream_response_time '
    'cf_ray=$http_cf_ray';
```

투표 사이트의 기존 `access_log`와 같은 설정 수준에 다음 줄을 추가한다. 기존 로그를 상위 블록에서
상속받는다면 해당 로그도 새 지시어와 함께 선언한다.

```nginx
access_log /var/log/nginx/request_timing.log request_timing;
```

`$uri`는 쿼리 문자열을 제외한 경로를 기록하고, `$http_cf_ray`는 요청의 `CF-Ray` 헤더를 기록한다.
[Nginx 로그 형식](https://nginx.org/en/docs/http/ngx_http_log_module.html)
[Nginx 경로 변수](https://nginx.org/en/docs/http/ngx_http_core_module.html#var_uri)
[Nginx upstream 변수](https://nginx.org/en/docs/http/ngx_http_upstream_module.html#variables)
[Cloudflare 요청 헤더](https://developers.cloudflare.com/fundamentals/reference/http-headers/#cf-ray)

설정 시 `sudo nginx -t`가 성공하면 `sudo systemctl reload nginx`로 반영한다.
Cloudflare를 경유해 쿼리 문자열을 붙인 `/up` 요청을 보낸 뒤 `sudo tail -n 5 /var/log/nginx/request_timing.log`에서
네 가지 시간 값과 CF-Ray가 기록되고 경로에 쿼리 문자열이 빠졌는지 확인한다.

## 사전 검증

```bash
bash -c 'for entry in script/school_election_*.sh; do bash -n "$entry" || exit 1; done'
```

테스트 환경의 테스트 선거 ID로 `POLL_MODE=test_run`과 `HEALTH_URL`을 지정해 세 단계를 실행한다.
짧은 모니터링은 `DURATION_SEC=15 INTERVAL_SEC=5 DB_INTERVAL_SEC=10`을 사용한다. 종료 전 사후 점검은
실패해야 하며, 종료 확정 뒤에는 운영 화면의 참여·득표 수와 비교한다.

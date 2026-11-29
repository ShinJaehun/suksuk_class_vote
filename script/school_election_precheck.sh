#!/usr/bin/env bash
set -euo pipefail

# Shared setup and Rails report for the three host-side election commands.
APP_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

fail() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

record() {
  printf '%s\n' "$*" >> "$REPORT_FILE" || fail 'Could not write the report.'
}

finish_report() {
  local status=$1 outcome=fail
  case $status in
    0) outcome=pass ;;
    130|143) outcome=interrupted ;;
  esac
  record "finished_at=$(date -Is) outcome=$outcome exit_code=$status"
  printf '%s (%s)\n' "$REPORT_FILE" "$outcome"
}

check_run_settings() {
  local settings_file="$RUN_DIR/run.settings" expected pending
  printf -v expected 'POLL_ID=%s\nGRADES=%s\nPOLL_MODE=%s\n' "$POLL_ID" "$GRADES" "$POLL_MODE"

  if [[ ! -e $settings_file && ! -L $settings_file ]]; then
    pending=$(mktemp "$RUN_DIR/.run-settings.XXXXXXXX") || fail "Could not initialize RUN_DIR settings in $RUN_DIR."
    # Publish the complete file atomically. Concurrent starts use the first settings published.
    if printf '%s' "$expected" > "$pending"; then
      ln -T -- "$pending" "$settings_file" 2>/dev/null || true
    fi
    rm -f -- "$pending"
  fi

  [[ -f $settings_file && ! -L $settings_file && -r $settings_file ]] || fail "Could not read or initialize RUN_DIR settings at $settings_file."
  cmp -s -- "$settings_file" <(printf '%s' "$expected") || \
    fail "RUN_DIR settings mismatch at $settings_file. Use the same POLL_ID, GRADES and POLL_MODE or choose a new RUN_DIR."
}

start_report() {
  local phase=$1
  POLL_ID=${POLL_ID:-}
  GRADES=${GRADES:-all}
  POLL_MODE=${POLL_MODE:-real}
  HEALTH_URL=${HEALTH_URL:-https://vote.suksukclass.kr/up}

  [[ $POLL_ID =~ ^[1-9][0-9]*$ ]] || fail 'POLL_ID must be a positive integer.'
  [[ $GRADES == all || $GRADES =~ ^[1-9][0-9]*(,[1-9][0-9]*)*$ ]] || fail 'GRADES must be all or a comma-separated list of grades.'
  [[ $POLL_MODE == real || $POLL_MODE == test_run ]] || fail 'POLL_MODE must be real or test_run.'
  if [[ $phase != postcheck ]]; then
    [[ $HEALTH_URL =~ ^https?://[[:alnum:].-]+(:[0-9]+)?/up$ ]] || fail 'HEALTH_URL must be an HTTP(S) /up URL without credentials or query parameters.'
  fi

  umask 077
  if [[ -z ${RUN_DIR:-} ]]; then
    mkdir -p "$APP_ROOT/tmp/school_election_runs"
    RUN_DIR=$(mktemp -d "$APP_ROOT/tmp/school_election_runs/poll-$POLL_ID.XXXXXXXX")
  else
    mkdir -p -- "$RUN_DIR"
    RUN_DIR=$(cd -- "$RUN_DIR" && pwd)
  fi
  check_run_settings
  REPORT_FILE=$(mktemp "$RUN_DIR/$phase.XXXXXXXX.log")
  trap 'finish_report "$?"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  record "started_at=$(date -Is) phase=$phase poll_id=$POLL_ID poll_mode=$POLL_MODE grades=$GRADES"
  printf 'RUN_DIR=%s\nREPORT_FILE=%s\n' "$RUN_DIR" "$REPORT_FILE"
  cd "$APP_ROOT"
}

host_snapshot() {
  record "host_sample_at=$(date -Is)"
  if ! awk '
    FILENAME == "/proc/loadavg" { printf "host_load_1m=%s load_5m=%s load_15m=%s\n", $1, $2, $3; load_seen=1 }
    $1 == "MemTotal:" { total=$2 }
    $1 == "MemAvailable:" { available=$2; available_seen=1 }
    END {
      if (!load_seen || !total || !available_seen) exit 1
      printf "host_memory_total_kib=%d memory_available_kib=%d\n", total, available
    }
  ' /proc/loadavg /proc/meminfo 2>/dev/null >> "$REPORT_FILE"; then
    record 'host_metrics=unavailable'
    return 1
  fi
  if ! df -P / 2>/dev/null | awk 'NR == 2 { print "host_root_disk_used=" $5; found=1 } END { if (!found) exit 1 }' >> "$REPORT_FILE"; then
    record 'host_disk_metrics=unavailable'
    return 1
  fi
}

container_snapshot() {
  local rows service id state health app_count=0 db_count=0 failed=0
  APP_CONTAINER=
  if ! rows=$(timeout 8s docker compose ps --all --format '{{.Service}} {{.ID}} {{.State}} {{.Health}}' app db 2>/dev/null); then
    record 'containers=unavailable'
    return 1
  fi

  while read -r service id state health; do
    case $service in
      app) app_count=$((app_count + 1)) ;;
      db) db_count=$((db_count + 1)) ;;
      *) continue ;;
    esac
    record "container=$service state=$state health=${health:-none}"
    if [[ $state != running || ( -n $health && $health != healthy ) ]]; then
      failed=1
    fi
    if [[ $service == app && $state == running ]]; then
      APP_CONTAINER=$id
    fi
  done <<< "$rows"

  if (( app_count != 1 || db_count != 1 )); then
    record "unexpected_container_count app=$app_count db=$db_count"
    return 1
  fi
  return "$failed"
}

http_probe() {
  local metrics status=0
  metrics=$(curl -q -s --connect-timeout 3 --max-time 5 --output /dev/null \
    --write-out 'status=%{http_code} time_total_sec=%{time_total}' --url "$HEALTH_URL" 2>/dev/null) || status=$?
  record "http_probe ${metrics:-unavailable} curl_exit=$status"
  [[ $status == 0 && $metrics == 'status=200 '* ]]
}

poll_report() {
  local phase=$1
  # Rails can log to stdout while booting. Forward only the report's fields.
  if ! timeout 100s docker compose exec -T \
    -e "POLL_ID=$POLL_ID" -e "GRADES=$GRADES" -e "POLL_MODE=$POLL_MODE" -e "OPS_PHASE=$phase" \
    -e 'PGOPTIONS=-c default_transaction_read_only=on -c statement_timeout=15000' \
    app timeout 90s bin/rails runner - 2>/dev/null <<'RUBY' \
    | awk '/^SCHOOL_ELECTION_OPS / { sub(/^SCHOOL_ELECTION_OPS /, ""); print; if ($0 == "db_result=pass") passed=1 }
      END { if (!passed) exit 1 }' >> "$REPORT_FILE"
def report(message)
  puts "SCHOOL_ELECTION_OPS #{message}"
end

def session_label(session)
  "session_id=#{session.id} classroom_id=#{session.classroom_id} grade=#{session.historical_classroom_grade || 'unknown'} status=#{session.status}"
end

def report_progress(sessions, voter_counts)
  participations = PollParticipation.joins(:poll_participant)
    .where(poll_participants: { poll_session_id: voter_counts.keys })
    .group("poll_participants.poll_session_id")
  voted_counts = participations.where(status: %i[completed abstained]).count
  absent_counts = participations.absent.count
  total_done = total_absent = total_pending = 0
  valid = true
  sessions.each do |session|
    voters = voter_counts.fetch(session.id)
    done = voted_counts.fetch(session.id, 0)
    absent = absent_counts.fetch(session.id, 0)
    pending = voters - done - absent
    report "#{session_label(session)} voters=#{voters} voted=#{done} absent=#{absent} pending=#{pending}"
    if pending.negative?
      report "session_id=#{session.id} error=participation_exceeds_roster"
      valid = false
    end
    total_done += done
    total_absent += absent
    total_pending += pending
  end
  report "participation_total voters=#{voter_counts.values.sum} voted=#{total_done} absent=#{total_absent} pending=#{total_pending}"
  valid
end

def precheck(poll, all_sessions, sessions)
  unless poll.draft? && !poll.archived? && poll.school.active? && poll.schoolwide_runtime_available?
    report "error=poll_not_ready_for_precheck"
    return false
  end

  candidates_valid = true
  poll.poll_contests.includes(:poll_options).order(:position, :id).each do |contest|
    options = contest.poll_options
    valid_options = options.all? do |option|
      option.number.positive? && option.name.present? && option.poll_id == poll.id
    end
    valid = contest.title.present? && valid_options
    report "contest_id=#{contest.id} position=#{contest.position} candidate_numbers=#{options.map(&:number).sort.join(',')} referendum=#{contest.referendum?} candidate_fields_valid=#{valid}"
    candidates_valid &&= valid
  end

  voter_total = 0
  sessions.each do |session|
    voters = session.readiness_voter_count
    voter_total += voters
    classroom = session.classroom
    operator_ready = session.operator&.active? && session.operator_id == classroom.teacher_id
    report "#{session_label(session)} voters=#{voters} classroom_active=#{classroom.active?} operator_ready=#{!!operator_ready}"
  end
  report "voters_total=#{voter_total}"

  readiness = Polls::SchoolwideStatusCheck.new(poll: poll, sessions: all_sessions)
  report "schoolwide_start_issue_count=#{readiness.start_issues.size}"
  candidates_valid && readiness.startable?
end

def monitoring_snapshot(sessions)
  # Match readiness_voter_count with grouped queries and avoid loading student rows.
  live_rosters, snapshots = sessions.partition { |session| session.draft? && !session.replacement_of_id }
  active_counts = Student.where(classroom_id: live_rosters.map(&:classroom_id), active: true)
    .group(:classroom_id).count
  snapshot_counts = PollParticipant.where(poll_session_id: snapshots.map(&:id))
    .group(:poll_session_id).count
  counts = live_rosters.to_h { |session| [session.id, active_counts.fetch(session.classroom_id, 0)] }
  counts.merge!(snapshots.to_h { |session| [session.id, snapshot_counts.fetch(session.id, 0)] })
  report_progress(sessions, counts)
end

def postcheck(poll, all_sessions, sessions)
  closed = poll.closed? && poll.started_at && poll.closed_at && !poll.stopped_at && poll.started_at <= poll.closed_at
  open_count = all_sessions.count { |session| !session.closed? }
  report "parent_closed=#{!!closed} schoolwide_current_sessions_not_closed=#{open_count}"

  closed_sessions = poll.current_poll_sessions.closed.where(id: sessions.map(&:id)).preload(
    :classroom, :operator, { poll: { poll_contests: :poll_options } }, { poll_progress: :poll },
    { poll_participants: [:poll_participation, { poll_contest_completions: :poll_contest }] },
    { poll_option_tallies: :poll }, { poll_contest_tallies: :poll }
  ).order(:id)
  counts = {}
  integrity_ok = true
  closed_sessions.each do |session|
    result = Polls::SessionStatusCheck.new(poll_session: session).call
    report "#{session_label(session)} integrity_issue_count=#{result.issues.size}"
    counts[session.id] = result.total_count
    integrity_ok &&= result.valid?
  end
  sessions.reject(&:closed?).each { |session| report "#{session_label(session)} integrity=not_closed" }
  report "participation_scope=closed_sessions"
  participation_ok = report_progress(sessions.select(&:closed?), counts)
  return false unless closed && open_count.zero? && integrity_ok && participation_ok

  # Grade-scoped totals follow the same count-only sources as SchoolResultSummary.
  votes = PollOptionTally.where(poll: poll, poll_session_id: counts.keys).group(:poll_option_id).sum(:votes_count)
  contest_totals = PollContestTally.where(poll: poll, poll_session_id: counts.keys).group(:poll_contest_id)
  abstentions = contest_totals.sum(:abstentions_count)
  rejections = contest_totals.sum(:rejections_count)
  poll.poll_contests.includes(:poll_options).order(:position, :id).each do |contest|
    report "contest_id=#{contest.id} position=#{contest.position} abstentions=#{abstentions.fetch(contest.id, 0)} rejections=#{rejections.fetch(contest.id, 0)}"
    contest.poll_options.sort_by(&:number).each do |option|
      report "contest_id=#{contest.id} candidate_number=#{option.number} votes=#{votes.fetch(option.id, 0)}"
    end
  end
  true
end

def inspect_election
  poll = Poll.find_by(id: ENV.fetch("POLL_ID"))
  unless poll&.election? && poll.school_managed? && poll.school && poll.status
    report "error=not_a_schoolwide_election"
    return false
  end

  mode = poll.test_run? ? "test_run" : "real"
  report "poll_id=#{poll.id} school_id=#{poll.school_id} actual_mode=#{mode} status=#{poll.status} archived=#{poll.archived?}"
  if mode != ENV.fetch("POLL_MODE")
    report "error=poll_mode_mismatch"
    return false
  end

  phase = ENV.fetch("OPS_PHASE")
  if phase == "monitor_start"
    runtime_available = poll.schoolwide_runtime_available?
    report "schoolwide_runtime_available=#{!!runtime_available}"
    unless poll.in_progress? && !poll.archived? && runtime_available
      report "error=poll_not_monitorable_at_start"
      return false
    end
  end

  scope = poll.current_poll_sessions.includes(:classroom).order(:id)
  scope = scope.includes(:operator, classroom: :students) if phase == "precheck"
  all_sessions = scope.to_a
  grades = ENV.fetch("GRADES")
  requested_grades = grades == "all" ? [] : grades.split(",").map(&:to_i).uniq
  available_grades = all_sessions.filter_map(&:historical_classroom_grade).uniq
  missing_grades = requested_grades - available_grades
  sessions = all_sessions.select do |session|
    requested_grades.empty? || requested_grades.include?(session.historical_classroom_grade)
  end
  report "schoolwide_current_sessions=#{all_sessions.size} selected_sessions=#{sessions.size}"
  if sessions.empty? || missing_grades.any?
    report "error=missing_classroom_assignments missing_grades=#{missing_grades.join(',')}"
    return false
  end
  if all_sessions.map(&:classroom_id).uniq.size != all_sessions.size
    report "error=duplicate_current_classroom_sessions"
    return false
  end

  case phase
  when "precheck" then precheck(poll, all_sessions, sessions)
  when "monitor_start", "monitor" then monitoring_snapshot(sessions)
  when "postcheck" then postcheck(poll, all_sessions, sessions)
  end
end

begin
  passed = ActiveRecord::Base.connection_pool.with_connection do |connection|
    connection.transaction(isolation: :repeatable_read) do
      unless connection.select_value("SHOW transaction_read_only") == "on"
        report "error=database_is_not_read_only"
        next false
      end
      inspect_election
    end
  end
  report "db_result=pass" if passed
  exit(passed ? 0 : 1)
rescue StandardError => error
  report "error=database_report_failed error_class=#{error.class.name}"
  exit 1
end
RUBY
  then
    record "rails_report=$phase result=fail"
    return 1
  fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  start_report precheck
  result=0
  host_snapshot || result=1
  container_snapshot || result=1
  http_probe || result=1
  poll_report precheck || result=1
  exit "$result"
fi

#!/bin/bash

set -e

if [ -n "$ZSCAN_DEBUG" ]; then
  set -x
fi

server_url=${endpoint:-https://ziap.zimperium.com}
client_id=${client_id:-}
secret=${client_secret:-}
team_name=${team_name:-Default}
input_pattern=${file_path:-$1}
wait_for_report=${wait_for_report:-true}
report_format=${report_format:-sarif}
report_location=${ZSCAN_REPORT_LOCATION:-$PWD}
report_file_name=${ZSCAN_REPORT_FILE_NAME:-}
branch_name=${BITRISE_GIT_BRANCH:-}
build_number=${BITRISE_BUILD_NUMBER:-}
environment=${ZSCAN_ENVIRONMENT:-}

fail_on_scan_findings=${fail_on_scan_findings:-false}
scan_evaluation_mode=${scan_evaluation_mode:-any_finding}
minimum_severity=${minimum_severity:-low}
retry_attempts=${retry_attempts:-3}
retry_delay_seconds=${retry_delay_seconds:-5}
retry_backoff_factor=${retry_backoff_factor:-2}
status_timeout_minutes=${status_timeout_minutes:-45}
status_poll_interval_seconds=${status_poll_interval_seconds:-${ZSCAN_POLLING_INTERVAL:-30}}
report_timeout_minutes=${report_timeout_minutes:-20}
report_poll_interval_seconds=${report_poll_interval_seconds:-6}

login_url="/api/auth/v1/api_keys/login"
refresh_token_url="/api/auth/v1/api_keys/access"
upload_url="/api/zdev-upload/public/v1/uploads/build"
status_url="/api/zdev-app/public/v1/assessments/status?buildId="
teams_url="/api/auth/public/v1/teams"
complete_upload_url="/api/zdev-app/public/v1/apps"
download_assessment_url="/api/zdev-app/public/v1/assessments"

ci_tool_id="BTRS"
ci_tool_name="Bitrise.io"
response_file=$(mktemp)
trap 'rm -f "$response_file"' EXIT

error() {
  echo "Error: $*" >&2
}

uppercase() {
  printf '%s' "$1" | tr '[:lower:]' '[:upper:]'
}

validate_integer() {
  local name=$1 value=$2 minimum=$3 maximum=$4
  case "$value" in
    ''|*[!0-9]*)
      error "$name must be a whole number between $minimum and $maximum."
      exit 1
      ;;
  esac
  if ! awk -v value="$value" -v minimum="$minimum" -v maximum="$maximum" \
    'BEGIN { exit !(value >= minimum && value <= maximum) }'; then
    error "$name must be between $minimum and $maximum."
    exit 1
  fi
}

validate_integer retry_attempts "$retry_attempts" 1 10
validate_integer retry_delay_seconds "$retry_delay_seconds" 0 60
validate_integer status_timeout_minutes "$status_timeout_minutes" 1 360
validate_integer status_poll_interval_seconds "$status_poll_interval_seconds" 5 300
validate_integer report_timeout_minutes "$report_timeout_minutes" 1 180
validate_integer report_poll_interval_seconds "$report_poll_interval_seconds" 1 120

case "$retry_backoff_factor" in
  ''|*[!0-9.]*|*.*.*)
    error "retry_backoff_factor must be a number between 1 and 5."
    exit 1
    ;;
esac
if ! awk -v value="$retry_backoff_factor" 'BEGIN { exit !(value >= 1 && value <= 5) }'; then
  error "retry_backoff_factor must be between 1 and 5."
  exit 1
fi

case "$(printf '%s' "$fail_on_scan_findings" | tr '[:upper:]' '[:lower:]')" in
  true) fail_on_scan_findings=true ;;
  false) fail_on_scan_findings=false ;;
  *)
    error "fail_on_scan_findings must be true or false."
    exit 1
    ;;
esac

case "$(printf '%s' "$wait_for_report" | tr '[:upper:]' '[:lower:]')" in
  true) wait_for_report=true ;;
  false) wait_for_report=false ;;
  *)
    error "wait_for_report must be true or false."
    exit 1
    ;;
esac

scan_evaluation_mode=$(printf '%s' "$scan_evaluation_mode" | tr '[:upper:]' '[:lower:]')
case "$scan_evaluation_mode" in
  any_finding|unaccepted_finding_only) ;;
  *)
    echo "Warning: unsupported scan_evaluation_mode '$scan_evaluation_mode'; using any_finding."
    scan_evaluation_mode=any_finding
    ;;
esac

minimum_severity=$(printf '%s' "$minimum_severity" | tr '[:upper:]' '[:lower:]')
case "$minimum_severity" in
  informational|low|medium|high|critical) ;;
  *)
    echo "Warning: unsupported minimum_severity '$minimum_severity'; using low."
    minimum_severity=low
    ;;
esac

if [ -z "$input_pattern" ]; then
  error "Provide the APK/IPA file path in the plugin settings or as a command-line argument."
  exit 1
fi
if [ -z "$client_id" ] || [ -z "$secret" ]; then
  error "Provide client_id and client_secret through the plugin inputs."
  exit 1
fi
if ! command -v jq >/dev/null 2>&1; then
  error "jq is required but was not found."
  exit 1
fi

server_url="${server_url%% *}"
server_url="${server_url%/}"
echo "Using zConsole at ${server_url}."

# Keep spaces in paths intact while expanding common shell wildcard patterns.
shopt -s nullglob
old_ifs=$IFS
IFS=$'\n'
matching_files=( $input_pattern )
IFS=$old_ifs
shopt -u nullglob

if [ "${#matching_files[@]}" -eq 0 ]; then
  error "No files found matching pattern: $input_pattern"
  exit 1
fi
if [ "${#matching_files[@]}" -gt 5 ]; then
  error "Pattern matched ${#matching_files[@]} files; the maximum supported is 5."
  exit 1
fi
for input_file in "${matching_files[@]}"; do
  if [ ! -f "$input_file" ]; then
    error "File '$input_file' does not exist or is not a regular file."
    exit 1
  fi
done

normalize_report_formats() {
  local raw formats item has_all=false
  raw=$(printf '%s' "$report_format" | tr '[:upper:]' '[:lower:]' | tr ',;|' '   ')
  formats=()
  for item in $raw; do
    if [ "$item" = "all" ]; then
      has_all=true
      break
    fi
  done
  if [ "$has_all" = true ]; then
    requested_formats=(sarif json pdf)
    return
  fi

  for item in $raw; do
    case "$item" in
      sarif|json|pdf)
        case " ${formats[*]} " in
          *" $item "*) ;;
          *) formats+=("$item") ;;
        esac
        ;;
      *) echo "Warning: ignoring unsupported report format '$item'." ;;
    esac
  done
  if [ "${#formats[@]}" -eq 0 ]; then
    echo "Warning: no supported report formats supplied; defaulting to sarif."
    formats=(sarif)
  fi
  requested_formats=("${formats[@]}")
}

normalize_report_formats

if ! command -v curl >/dev/null 2>&1; then
  error "curl is required but was not found."
  exit 1
fi

response_status=""
response_body=""
curl_status=0

http_request() {
  local result target="$response_file"
  local -a arguments=()
  while [ "$#" -gt 0 ]; do
    if [ "$1" = "--output" ] && [ "$#" -gt 1 ]; then
      target=$2
      shift 2
    else
      arguments+=("$1")
      shift
    fi
  done
  if result=$(curl --silent --location --output "$target" --write-out '%{http_code}' "${arguments[@]}"); then
    curl_status=0
  else
    curl_status=$?
  fi
  response_status=$result
  response_body=""
  if [ "$target" = "$response_file" ]; then
    response_body=$(cat "$response_file")
  fi
}

refresh_access_token() {
  local refresh_payload new_access_token new_refresh_token
  if [ -z "$refresh_token" ]; then
    error "Token refresh response cannot be requested because no refresh token was provided."
    return 1
  fi

  refresh_payload=$(jq -nc --arg token "$refresh_token" '{refreshToken:$token}')
  http_request --request POST "${server_url}${refresh_token_url}" \
    --header 'Content-Type: application/json' \
    --data-binary "$refresh_payload"
  if [ "$curl_status" -ne 0 ] || [ "$response_status" -lt 200 ] || [ "$response_status" -ge 300 ]; then
    error "Token refresh request failed (HTTP ${response_status:-000})."
    return 1
  fi

  new_access_token=$(printf '%s' "$response_body" | jq -r '.accessToken // empty')
  if [ -z "$new_access_token" ]; then
    error "Token refresh response did not contain an access token."
    return 1
  fi

  new_refresh_token=$(printf '%s' "$response_body" | jq -r '.refreshToken // empty')
  access_token=$new_access_token
  [ -z "$new_refresh_token" ] || refresh_token=$new_refresh_token
  AUTH_HEADER="Authorization: Bearer ${access_token}"
}

http_request_with_auth_refresh() {
  local request_status request_curl_status request_body index
  local -a request_arguments=("$@")

  http_request "${request_arguments[@]}"
  if [ "$response_status" != 401 ]; then
    return 0
  fi

  request_status=$response_status
  request_curl_status=$curl_status
  request_body=$response_body
  echo "Received HTTP 401; refreshing access token and retrying the request once."
  if ! refresh_access_token; then
    response_status=$request_status
    curl_status=$request_curl_status
    response_body=$request_body
    return 0
  fi

  for index in "${!request_arguments[@]}"; do
    case "${request_arguments[index]}" in
      "Authorization: Bearer "*) request_arguments[index]=$AUTH_HEADER ;;
    esac
  done
  http_request "${request_arguments[@]}"
}

is_retryable_status() {
  case "$1" in
    408|429|500|502|503|504) return 0 ;;
    *) return 1 ;;
  esac
}

retry_delay() {
  awk -v base="$retry_delay_seconds" -v factor="$retry_backoff_factor" -v attempt="$1" \
    'BEGIN { delay = base * (factor ^ (attempt - 1)); if (delay > 60) delay = 60; printf "%.0f", delay }'
}

sleep_before_retry() {
  local attempt=$1 label=$2 delay
  delay=$(retry_delay "$attempt")
  echo "Warning: $label failed transiently; retrying in ${delay}s (attempt $((attempt + 1)) of $retry_attempts)."
  if [ "$delay" -gt 0 ]; then sleep "$delay"; fi
}

login_payload=$(jq -nc --arg id "$client_id" --arg secret "$secret" '{clientId:$id, secret:$secret}')
http_request --request POST "${server_url}${login_url}" \
  --header 'Content-Type: application/json' \
  --data-binary "$login_payload"
if [ "$curl_status" -ne 0 ] || [ "$response_status" -lt 200 ] || [ "$response_status" -ge 300 ]; then
  error "Unable to authenticate with zConsole (HTTP ${response_status:-000}). Check the endpoint and API credentials."
  exit 1
fi
access_token=$(printf '%s' "$response_body" | jq -r '.accessToken // empty')
refresh_token=$(printf '%s' "$response_body" | jq -r '.refreshToken // empty')
if [ -z "$access_token" ]; then
  error "Authentication response did not contain an access token."
  exit 1
fi
AUTH_HEADER="Authorization: Bearer ${access_token}"

report_formats_to_fetch=("${requested_formats[@]}")
if [ "$fail_on_scan_findings" = true ]; then
  found_json=false
  for format in "${report_formats_to_fetch[@]}"; do
    [ "$format" = json ] && found_json=true
  done
  if [ "$found_json" = false ]; then
    report_formats_to_fetch+=(json)
  fi
fi

mkdir -p "$report_location"
report_paths=()
upload_failures=0
scan_failures=0
successful_uploads=0

fetch_teams_and_assign() {
  local app_id=$1 app_team_id=$2 team_id="" attempt
  if [ "$app_team_id" != "null" ] && [ -n "$app_team_id" ]; then
    echo "Application is already assigned to team $app_team_id; leaving its assignment unchanged."
    return 0
  fi

  sleep "$status_poll_interval_seconds"
  for attempt in $(seq 1 "$retry_attempts"); do
    http_request_with_auth_refresh --request GET "${server_url}${teams_url}" --header "$AUTH_HEADER"
    if [ "$curl_status" -eq 0 ] && [ "$response_status" -ge 200 ] && [ "$response_status" -lt 300 ]; then
      team_id=$(printf '%s' "$response_body" | jq -r --arg name "$team_name" \
        '[.content[]? | select(.name == $name) | .id][0] // empty')
      if [ -z "$team_id" ] && [ "$team_name" != "Default" ]; then
        team_id=$(printf '%s' "$response_body" | jq -r '[.content[]? | select(.name == "Default") | .id][0] // empty')
      fi
      break
    fi
    if [ "$response_status" = 401 ] || [ "$response_status" = 403 ]; then
      echo "Warning: unable to list teams (HTTP $response_status); continuing without team assignment."
      return 0
    fi
    if [ "$curl_status" -eq 0 ] && ! is_retryable_status "$response_status"; then
      echo "Warning: unable to list teams (HTTP $response_status); continuing without team assignment."
      return 0
    fi
    if [ "$attempt" -lt "$retry_attempts" ]; then sleep_before_retry "$attempt" "Team list request"; fi
  done

  if [ -z "$team_id" ]; then
    echo "Warning: team '$team_name' was not found or the team list could not be retrieved; continuing without team assignment."
    return 0
  fi

  for attempt in $(seq 1 "$retry_attempts"); do
    http_request_with_auth_refresh --request PUT "${server_url}${complete_upload_url}/${app_id}/upload" \
      --header "$AUTH_HEADER" \
      --header 'Content-Type: application/json' \
      --data-binary "$(jq -nc --arg team "$team_id" '{teamId:$team}')"
    if [ "$curl_status" -eq 0 ] && [ "$response_status" -ge 200 ] && [ "$response_status" -lt 300 ]; then
      echo "Assigned application to team '$team_name'."
      return 0
    fi
    if [ "$response_status" = 401 ] || [ "$response_status" = 403 ] ||
      { [ "$curl_status" -eq 0 ] && ! is_retryable_status "$response_status"; }; then
      echo "Warning: team assignment failed (HTTP ${response_status:-000}); continuing with scan."
      return 0
    fi
    if [ "$attempt" -lt "$retry_attempts" ]; then sleep_before_retry "$attempt" "Team assignment"; fi
  done
  echo "Warning: team assignment failed; continuing with scan."
}

poll_assessment() {
  local build_id=$1 elapsed=0 malformed=0 analysis assessment_id
  local status_timeout=$((status_timeout_minutes * 60))
  local poll_interval=$status_poll_interval_seconds
  sleep "$poll_interval"
  while [ "$elapsed" -lt "$status_timeout" ]; do
    http_request_with_auth_refresh --request GET "${server_url}${status_url}${build_id}" \
      --header "$AUTH_HEADER" \
      --header 'Content-Type: application/json'
    if [ "$response_status" = 401 ] || [ "$response_status" = 403 ]; then
      error "Assessment status request failed authentication (HTTP $response_status)."
      return 1
    fi
    if [ "$curl_status" -ne 0 ] || is_retryable_status "$response_status" || [ "$response_status" = 404 ]; then
      analysis="transient error"
    elif [ "$response_status" -lt 200 ] || [ "$response_status" -ge 300 ]; then
      error "Assessment status request failed (HTTP $response_status)."
      return 1
    else
      analysis=$(printf '%s' "$response_body" | jq -r \
        'if (.zdevMetadata | type) == "object" and .zdevMetadata.analysis != null then (.zdevMetadata.analysis | tostring) else empty end' 2>/dev/null || true)
      assessment_id=$(printf '%s' "$response_body" | jq -r '.id // empty' 2>/dev/null || true)
      if [ -z "$analysis" ]; then
        malformed=$((malformed + 1))
        if [ "$malformed" -ge "$retry_attempts" ]; then
          error "Assessment status for buildId $build_id was malformed $malformed time(s) in a row."
          return 1
        fi
        echo "Warning: assessment status was malformed; retrying ($malformed of $retry_attempts)."
        analysis="pending"
      elif [ "$analysis" = "Done" ]; then
        if [ -z "$assessment_id" ]; then
          error "Assessment status reported Done for buildId $build_id without an assessment ID."
          return 1
        fi
        ASSESSMENT_ID=$assessment_id
        return 0
      elif [ "$analysis" = "Failed" ]; then
        error "zScan analysis reported Failed for buildId $build_id."
        return 1
      else
        malformed=0
      fi
    fi
    echo "zScan status for buildId $build_id is $analysis."
    sleep "$poll_interval"
    elapsed=$((elapsed + poll_interval))
  done
  error "Timed out after $status_timeout_minutes minute(s) waiting for zScan analysis of buildId $build_id."
  return 1
}

download_one_report() {
  local assessment_id=$1 original_file=$2 format=$3
  local base_name output_file partial_file elapsed=0 attempt metadata_url pdf_url
  local report_timeout=$((report_timeout_minutes * 60))
  local poll_interval=$report_poll_interval_seconds
  base_name=${original_file##*/}
  base_name=${base_name%.*}
  if [ -n "$report_file_name" ] &&
    [ "${#matching_files[@]}" -eq 1 ] &&
    [ "${#requested_formats[@]}" -eq 1 ] &&
    [ "${requested_formats[0]}" = "$format" ]; then
    output_file="$report_location/$report_file_name"
  else
    output_file="$report_location/${base_name}_zscan.${format}"
  fi
  mkdir -p "$(dirname "$output_file")"
  partial_file="${output_file}.part.$$"
  metadata_url="${server_url}${download_assessment_url}/${assessment_id}/report"

  sleep "$poll_interval"
  while [ "$elapsed" -lt "$report_timeout" ]; do
    if [ "$format" = pdf ]; then
      http_request_with_auth_refresh --request GET "$metadata_url" --header "$AUTH_HEADER"
      if [ "$response_status" = 401 ] || [ "$response_status" = 403 ]; then
        error "PDF report metadata request failed authentication (HTTP $response_status)."
        return 1
      fi
      if [ "$curl_status" -ne 0 ] || is_retryable_status "$response_status" ||
        [ "$response_status" = 404 ] || [ "$response_status" = 425 ]; then
        pdf_url=""
      elif [ "$response_status" -lt 200 ] || [ "$response_status" -ge 300 ]; then
        error "PDF report metadata request failed (HTTP $response_status)."
        return 1
      else
        pdf_url=$(printf '%s' "$response_body" | jq -r '.cdn_link // empty' 2>/dev/null || true)
        if [ -z "$pdf_url" ]; then
          error "PDF report metadata did not contain a CDN link for assessment $assessment_id."
          return 1
        fi
      fi
      if [ -n "$pdf_url" ]; then
        http_request --output "$partial_file" --request GET "$pdf_url"
      else
        response_status=404
        curl_status=0
      fi
    else
      http_request_with_auth_refresh --output "$partial_file" --request GET \
        "${server_url}${download_assessment_url}/${assessment_id}/${format}" \
        --header "$AUTH_HEADER"
    fi

    if [ "$curl_status" -eq 0 ] && [ "$response_status" = 200 ]; then
      if [ ! -s "$partial_file" ]; then
        error "$(uppercase "$format") report for assessment $assessment_id was empty."
        rm -f "$partial_file"
        return 1
      fi
      mv "$partial_file" "$output_file"
      echo "Downloaded $(uppercase "$format") report: $output_file"
      REPORT_OUTPUT=$output_file
      if [ "$format" = json ]; then JSON_REPORT_OUTPUT=$output_file; fi
      return 0
    fi
    if [ "$response_status" = 401 ] || [ "$response_status" = 403 ]; then
      error "$(uppercase "$format") report download failed authentication (HTTP $response_status)."
      rm -f "$partial_file"
      return 1
    fi
    if [ "$curl_status" -eq 0 ] &&
      ! is_retryable_status "$response_status" &&
      [ "$response_status" != 404 ] && [ "$response_status" != 425 ]; then
      error "$(uppercase "$format") report download failed (HTTP $response_status)."
      rm -f "$partial_file"
      return 1
    fi
    rm -f "$partial_file"
    echo "$(uppercase "$format") report is not ready yet; retrying."
    sleep "$poll_interval"
    elapsed=$((elapsed + poll_interval))
  done
  error "Timed out after $report_timeout_minutes minute(s) waiting for the $(uppercase "$format") report for assessment $assessment_id."
  rm -f "$partial_file"
  return 1
}

evaluate_scan_report() {
  local report_file=$1 format severity total unaccepted threshold_rank severity_rank
  if ! jq -e 'type == "object"' "$report_file" >/dev/null 2>&1; then
    error "Unable to parse the JSON report required for scan evaluation: $report_file"
    return 1
  fi
  threshold_rank=1
  case "$minimum_severity" in
    informational) threshold_rank=0 ;;
    low) threshold_rank=1 ;;
    medium) threshold_rank=2 ;;
    high) threshold_rank=3 ;;
    critical) threshold_rank=4 ;;
  esac
  echo "Scan Summary:"
  for severity in informational low medium high critical "best practices" unknown; do
    total=$(jq --arg severity "$severity" '
      def finding_severity:
        if (.severity | type) == "string" then (.severity | ascii_downcase)
        elif (.severityOrdinal | type) == "number" then
          (["informational","low","medium","high","critical","best practices"][.severityOrdinal] // "unknown")
        else "unknown" end;
      [.findings[]? | select(finding_severity == $severity)] | length
    ' "$report_file")
    unaccepted=$(jq --arg severity "$severity" '
      def finding_severity:
        if (.severity | type) == "string" then (.severity | ascii_downcase)
        elif (.severityOrdinal | type) == "number" then
          (["informational","low","medium","high","critical","best practices"][.severityOrdinal] // "unknown")
        else "unknown" end;
      [.findings[]? | select(finding_severity == $severity and .accepted_status == false)] | length
    ' "$report_file")
    if [ "$total" -gt 0 ]; then
      echo "  $severity: total=$total, unaccepted=$unaccepted"
    fi

    severity_rank=-1
    case "$severity" in
      informational) severity_rank=0 ;;
      low) severity_rank=1 ;;
      medium) severity_rank=2 ;;
      high) severity_rank=3 ;;
      critical) severity_rank=4 ;;
    esac
    if [ "$severity_rank" -ge "$threshold_rank" ] && [ "$severity_rank" -ge 0 ]; then
      if [ "$scan_evaluation_mode" = any_finding ] && [ "$total" -gt 0 ]; then
        scan_failures=$((scan_failures + 1))
      elif [ "$scan_evaluation_mode" = unaccepted_finding_only ] && [ "$unaccepted" -gt 0 ]; then
        scan_failures=$((scan_failures + 1))
      fi
    fi
  done
  if [ "$scan_failures" -gt 0 ]; then
    echo "Scan findings met the configured criteria (mode=$scan_evaluation_mode, minimum severity=$minimum_severity)."
  else
    echo "Scan findings did not meet the configured criteria (mode=$scan_evaluation_mode, minimum severity=$minimum_severity)."
  fi
}

process_upload() {
  local input_file=$1 upload_json=$2 build_id app_id team_id attempt assessment_id
  local upload_succeeded=false
  for attempt in $(seq 1 "$retry_attempts"); do
    http_request_with_auth_refresh --request POST \
      --header "$AUTH_HEADER" \
      -F "buildFile=@${input_file}" \
      -F "notifyUploader=false" \
      -F "buildNumber=${build_number}" \
      -F "environment=${environment}" \
      -F "branchName=${branch_name}" \
      -F "ciToolId=${ci_tool_id}" \
      -F "ciToolName=${ci_tool_name}" \
      "${server_url}${upload_url}"
    if [ "$curl_status" -eq 0 ] && [ "$response_status" -ge 200 ] && [ "$response_status" -lt 300 ]; then
      upload_succeeded=true
      break
    fi
    if [ "$response_status" = 401 ] || [ "$response_status" = 403 ] ||
      { [ "$curl_status" -eq 0 ] && ! is_retryable_status "$response_status"; }; then
      break
    fi
    if [ "$attempt" -lt "$retry_attempts" ]; then sleep_before_retry "$attempt" "Upload of $input_file"; fi
  done
  if [ "$upload_succeeded" != true ]; then
    error "Failed to upload '$input_file' (HTTP ${response_status:-000})."
    upload_failures=$((upload_failures + 1))
    return 1
  fi

  upload_json=$response_body
  build_id=$(printf '%s' "$upload_json" | jq -r '.buildId // empty')
  if [ -z "$build_id" ]; then
    error "Upload of '$input_file' did not return a buildId."
    upload_failures=$((upload_failures + 1))
    return 1
  fi
  app_id=$(printf '%s' "$upload_json" | jq -r '.zdevAppId // empty')
  team_id=$(printf '%s' "$upload_json" | jq -r '.teamId // "null"')
  successful_uploads=$((successful_uploads + 1))
  echo "Uploaded '$input_file' (buildId: $build_id)."

  if [ -n "$app_id" ]; then
    fetch_teams_and_assign "$app_id" "$team_id"
  fi
  if [ "$wait_for_report" != true ]; then
    echo "wait_for_report is false; skipping assessment polling and report downloads."
    return 0
  fi

  if ! poll_assessment "$build_id"; then
    upload_failures=$((upload_failures + 1))
    return 1
  fi
  assessment_id=$ASSESSMENT_ID

  for format in "${report_formats_to_fetch[@]}"; do
    if ! download_one_report "$assessment_id" "$input_file" "$format"; then
      upload_failures=$((upload_failures + 1))
      return 1
    fi
    if [ "$format" != json ] || [ "$fail_on_scan_findings" != true ]; then
      report_paths+=("$REPORT_OUTPUT")
    fi
  done

  if [ "$fail_on_scan_findings" = true ]; then
    if ! evaluate_scan_report "$JSON_REPORT_OUTPUT"; then
      upload_failures=$((upload_failures + 1))
      return 1
    fi
  fi
  return 0
}

for input_file in "${matching_files[@]}"; do
  echo "Uploading file: $input_file"
  process_upload "$input_file" "" || true
done

if [ "$successful_uploads" -eq 0 ]; then
  error "All ${#matching_files[@]} app upload(s) failed."
  exit 1
fi

if [ "$wait_for_report" = true ] && [ "${#report_paths[@]}" -gt 0 ]; then
  report_paths_csv=$(IFS=,; echo "${report_paths[*]}")
  envman add --key ZSCAN_REPORT_PATH --value "${report_paths[0]}"
  envman add --key ZSCAN_REPORT_PATHS --value "$report_paths_csv"
  echo "Report paths: $report_paths_csv"
fi

if [ "$upload_failures" -gt 0 ]; then
  error "zScan completed with $upload_failures upload or assessment failure(s)."
  exit 1
fi
if [ "$scan_failures" -gt 0 ]; then
  error "zScan findings met the configured failure criteria."
  exit 1
fi

if [ -n "$PLUGIN_DEBUG" ]; then
  ls -la "$report_location"
fi

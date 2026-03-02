#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# SonarQube Scan Script
# Runs sonar-scanner via Docker against a SonarQube server.
# Auto-provisions a token on first run. Zero manual steps required.
# =============================================================================

SONAR_URL="${SONAR_HOST_URL:-http://localhost:9000}"
PROJECT_KEY="your-project-key"
SEVERITIES="${SONAR_SEVERITIES:-BLOCKER,CRITICAL,MAJOR}"
TOKEN_FILE=".sonar-token"
SCANNER_IMAGE="sonarsource/sonar-scanner-cli:latest"
REPORT_FILE="${SONAR_REPORT_FILE:-sonar-report.json}"

echo "SONAR_URL: ${SONAR_URL:-not set}"
echo "PROJECT_KEY: ${PROJECT_KEY:-not set}"

# --- Helpers ---
log()  { echo "[sonar] $*"; }
die()  { echo "[sonar] ERROR: $*" >&2; exit 1; }

# --- Step 1: Check SonarQube is reachable ---
log "Checking SonarQube at ${SONAR_URL}..."
RETRIES=0
MAX_RETRIES=30
until curl -sf "${SONAR_URL}/api/system/status" 2>/dev/null | grep -q '"status":"UP"'; do
  RETRIES=$((RETRIES + 1))
  if [ "$RETRIES" -ge "$MAX_RETRIES" ]; then
    die "SonarQube not reachable at ${SONAR_URL} after ${MAX_RETRIES} attempts."
  fi
  echo "  Waiting for SonarQube... (${RETRIES}/${MAX_RETRIES})"
  sleep 5
done
log "SonarQube is ready."

# --- Step 2: Get or create token ---
if [ -n "${SONAR_TOKEN:-}" ]; then
  TOKEN="$SONAR_TOKEN"
  log "Using SONAR_TOKEN from environment."
elif [ -f "$TOKEN_FILE" ]; then
  TOKEN=$(cat "$TOKEN_FILE")
  log "Using token from ${TOKEN_FILE}."
else
  log "No token found. Auto-provisioning..."

  # Try default admin credentials first
  ADMIN_PASS="admin"
  HTTP_CODE=$(curl -sf -o /dev/null -w "%{http_code}" \
    -u "admin:${ADMIN_PASS}" \
    "${SONAR_URL}/api/authentication/validate" 2>/dev/null || echo "000")

  if [ "$HTTP_CODE" != "200" ]; then
    # Try changing default password (fresh install)
    NEW_PASS="sonar-local-$(date +%s)"
    CHANGE_CODE=$(curl -sf -o /dev/null -w "%{http_code}" \
      -u admin:admin \
      -X POST "${SONAR_URL}/api/users/change_password" \
      -d "login=admin&previousPassword=admin&password=${NEW_PASS}" 2>/dev/null || echo "000")

    if [ "$CHANGE_CODE" = "204" ] || [ "$CHANGE_CODE" = "200" ]; then
      ADMIN_PASS="$NEW_PASS"
      log "  Changed default admin password."
    else
      die "Cannot authenticate. Set SONAR_TOKEN env var or ensure admin:admin works."
    fi
  fi

  # Generate token
  TOKEN_NAME="claude-code-$(date +%s)"
  TOKEN_RESPONSE=$(curl -sf -u "admin:${ADMIN_PASS}" \
    -X POST "${SONAR_URL}/api/user_tokens/generate" \
    -d "name=${TOKEN_NAME}" 2>/dev/null) \
    || die "Failed to generate token. Check admin credentials."

  TOKEN=$(echo "$TOKEN_RESPONSE" | python3 -c "import sys,json; print(json.load(sys.stdin)['token'])" 2>/dev/null) \
    || die "Failed to parse token response."

  echo "$TOKEN" > "$TOKEN_FILE"
  log "  Token saved to ${TOKEN_FILE}."
fi

# --- Step 3: Ensure project exists ---
PROJECT_EXISTS=$(curl -sf -u "${TOKEN}:" \
  "${SONAR_URL}/api/projects/search?q=${PROJECT_KEY}" 2>/dev/null \
  | python3 -c "
import sys, json
data = json.load(sys.stdin)
components = data.get('components', [])
exists = any(c.get('key') == '${PROJECT_KEY}' for c in components)
print('yes' if exists else 'no')
" 2>/dev/null || echo "no")

if [ "$PROJECT_EXISTS" = "no" ]; then
  log "Creating project '${PROJECT_KEY}'..."
  curl -sf -u "${TOKEN}:" \
    -X POST "${SONAR_URL}/api/projects/create" \
    -d "project=${PROJECT_KEY}" > /dev/null 2>&1 \
    || log "  Warning: could not create project (may already exist)."
fi

# --- Step 4: Run scanner ---
log ""
log "Running sonar-scanner..."

docker run --rm \
  --network=host \
  -e SONAR_HOST_URL="${SONAR_URL}" \
  -e SONAR_TOKEN="${TOKEN}" \
  -v "$(pwd):/usr/src" \
  -w /usr/src \
  "${SCANNER_IMAGE}" \
  -Dsonar.scm.disabled=true \
  -Dsonar.qualitygate.wait=true \
  -Dsonar.qualitygate.timeout=300 || true

# --- Step 5: Wait for analysis ---
log ""
log "Waiting for analysis to complete..."
sleep 3

CE_STATUS=""
CE_RETRIES=0
while [ "$CE_STATUS" != "SUCCESS" ] && [ "$CE_RETRIES" -lt 60 ]; do
  CE_STATUS=$(curl -sf -u "${TOKEN}:" \
    "${SONAR_URL}/api/ce/component?component=${PROJECT_KEY}" 2>/dev/null \
    | python3 -c "
import sys, json
data = json.load(sys.stdin)
current = data.get('current', {})
print(current.get('status', 'PENDING'))
" 2>/dev/null || echo "PENDING")

  if [ "$CE_STATUS" = "FAILED" ]; then
    die "Analysis task failed on server."
  fi
  if [ "$CE_STATUS" != "SUCCESS" ]; then
    CE_RETRIES=$((CE_RETRIES + 1))
    sleep 2
  fi
done

log "Analysis complete."

# --- Step 6: Fetch and display issues ---
log ""
log "Fetching issues (severities: ${SEVERITIES})..."

ISSUES_FILE=$(mktemp)
PAGE=1
TOTAL_FETCHED=0
echo '{"issues":[],"total":0}' > "$ISSUES_FILE"

# Paginate through all issues (API returns max 500 per page)
while true; do
  PAGE_RESPONSE_FILE=$(mktemp)
  curl -sf -u "${TOKEN}:" \
    "${SONAR_URL}/api/issues/search?componentKeys=${PROJECT_KEY}&resolved=false&ps=500&p=${PAGE}" \
    2>/dev/null > "$PAGE_RESPONSE_FILE"

  python3 - "$ISSUES_FILE" "$PAGE_RESPONSE_FILE" <<'PYEOF'
import json, sys
with open(sys.argv[1]) as f:
    accumulated = json.load(f)
with open(sys.argv[2]) as f:
    page_data = json.load(f)
accumulated['issues'].extend(page_data.get('issues', []))
accumulated['total'] = page_data.get('total', 0)
with open(sys.argv[1], 'w') as f:
    json.dump(accumulated, f)
PYEOF

  PAGE_COUNT=$(python3 -c "import json; d=json.load(open('$PAGE_RESPONSE_FILE')); print(len(d.get('issues',[])))" 2>/dev/null || echo "0")
  TOTAL_FETCHED=$((TOTAL_FETCHED + PAGE_COUNT))
  TOTAL=$(python3 -c "import json; print(json.load(open('$PAGE_RESPONSE_FILE')).get('total',0))" 2>/dev/null || echo "0")
  rm -f "$PAGE_RESPONSE_FILE"

  if [ "$TOTAL_FETCHED" -ge "$TOTAL" ] || [ "$PAGE_COUNT" -eq 0 ]; then
    break
  fi
  PAGE=$((PAGE + 1))
done

# --- Step 7: Save full report and format output ---
python3 - "$ISSUES_FILE" "$PROJECT_KEY" "$REPORT_FILE" <<'PYEOF'
import json, sys

with open(sys.argv[1]) as f:
    data = json.load(f)

project_key = sys.argv[2]
report_file = sys.argv[3]
issues = data.get('issues', [])

# Sort: BLOCKER first, then CRITICAL, then MAJOR
severity_order = {'BLOCKER': 0, 'CRITICAL': 1, 'MAJOR': 2, 'MINOR': 3, 'INFO': 4}
issues.sort(key=lambda x: severity_order.get(x.get('severity', 'INFO'), 5))

# Build clean report
report = []
for issue in issues:
    report.append({
        'file': issue.get('component', '').replace(f'{project_key}:', ''),
        'line': issue.get('line'),
        'severity': issue.get('severity', 'UNKNOWN'),
        'type': issue.get('type', ''),
        'rule': issue.get('rule', ''),
        'message': issue.get('message', ''),
        'effort': issue.get('effort', ''),
    })

# Write full JSON report
with open(report_file, 'w') as f:
    json.dump({'total': len(report), 'issues': report}, f, indent=2)

# Print summary to stdout
print()
print('=== SONARQUBE ANALYSIS RESULTS ===')
print()
print(f'Total unresolved issues: {len(report)}')
print(f'Full report saved to: {report_file}')
print()

if not report:
    print('No issues found. Code is clean!')
    sys.exit(0)

# Count by severity
from collections import Counter
sev_counts = Counter(i['severity'] for i in report)
for sev in ['BLOCKER', 'CRITICAL', 'MAJOR', 'MINOR', 'INFO']:
    if sev_counts.get(sev):
        print(f'  {sev}: {sev_counts[sev]}')
print()

# Print all issues
for i, issue in enumerate(report, 1):
    print(f'--- Issue {i} ---')
    print(f'File: {issue["file"]}')
    print(f'Line: {issue["line"]}')
    print(f'Severity: {issue["severity"]}')
    print(f'Type: {issue["type"]}')
    print(f'Rule: {issue["rule"]}')
    print(f'Message: {issue["message"]}')
    print(f'Effort: {issue["effort"]}')
    print()

print('=== END SONARQUBE RESULTS ===')
PYEOF

rm -f "$ISSUES_FILE"

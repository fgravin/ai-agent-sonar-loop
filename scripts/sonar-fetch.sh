#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# SonarQube Fetch Script
# Fetches issues from a remote SonarQube server (e.g. after CI scan).
# Requires SONAR_TOKEN and SONAR_HOST_URL environment variables.
# =============================================================================

PROJECT_KEY=$(grep '^sonar.projectKey=' sonar-project.properties 2>/dev/null | cut -d= -f2 || echo "")
REPORT_FILE="${SONAR_REPORT_FILE:-sonar-report.json}"

# --- Helpers ---
log()  { echo "[sonar-fetch] $*"; }
die()  { echo "[sonar-fetch] ERROR: $*" >&2; exit 1; }

# --- Validate inputs ---
[ -z "$PROJECT_KEY" ] && die "Cannot read sonar.projectKey from sonar-project.properties"
[ -z "${SONAR_TOKEN:-}" ] && die "SONAR_TOKEN environment variable is required"
[ -z "${SONAR_HOST_URL:-}" ] && die "SONAR_HOST_URL environment variable is required"

SONAR_URL="${SONAR_HOST_URL}"

log "Fetching issues from ${SONAR_URL}"
log "Project: ${PROJECT_KEY}"

# --- Determine branch or PR to query ---
# If on a PR branch, try to get the PR number from gh CLI
BRANCH_PARAM=""
CURRENT_BRANCH=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "")

if command -v gh &>/dev/null && [ -n "$CURRENT_BRANCH" ] && [ "$CURRENT_BRANCH" != "main" ]; then
  PR_NUMBER=$(gh pr view "$CURRENT_BRANCH" --json number --jq '.number' 2>/dev/null || echo "")
  if [ -n "$PR_NUMBER" ]; then
    BRANCH_PARAM="&pullRequest=${PR_NUMBER}"
    log "Fetching issues for PR #${PR_NUMBER}"
  else
    BRANCH_PARAM="&branch=${CURRENT_BRANCH}"
    log "Fetching issues for branch: ${CURRENT_BRANCH}"
  fi
fi

# --- Paginate through all issues ---
ISSUES_FILE=$(mktemp)
PAGE=1
TOTAL_FETCHED=0
echo '{"issues":[],"total":0}' > "$ISSUES_FILE"

while true; do
  PAGE_RESPONSE_FILE=$(mktemp)
  HTTP_CODE=$(curl -sf -o "$PAGE_RESPONSE_FILE" -w "%{http_code}" \
    -u "${SONAR_TOKEN}:" \
    "${SONAR_URL}/api/issues/search?componentKeys=${PROJECT_KEY}&resolved=false&ps=500&p=${PAGE}${BRANCH_PARAM}" \
    2>/dev/null || echo "000")

  if [ "$HTTP_CODE" != "200" ]; then
    rm -f "$PAGE_RESPONSE_FILE"
    # Retry without branch/PR filter if it failed
    if [ -n "$BRANCH_PARAM" ]; then
      log "Branch/PR query failed (HTTP ${HTTP_CODE}), falling back to main branch issues..."
      BRANCH_PARAM=""
      continue
    fi
    die "Failed to fetch issues (HTTP ${HTTP_CODE}). Check SONAR_TOKEN and SONAR_HOST_URL."
  fi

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

# --- Format and save report ---
python3 - "$ISSUES_FILE" "$PROJECT_KEY" "$REPORT_FILE" <<'PYEOF'
import json, sys

with open(sys.argv[1]) as f:
    data = json.load(f)

project_key = sys.argv[2]
report_file = sys.argv[3]
issues = data.get('issues', [])

severity_order = {'BLOCKER': 0, 'CRITICAL': 1, 'MAJOR': 2, 'MINOR': 3, 'INFO': 4}
issues.sort(key=lambda x: severity_order.get(x.get('severity', 'INFO'), 5))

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

with open(report_file, 'w') as f:
    json.dump({'total': len(report), 'issues': report}, f, indent=2)

print()
print('=== SONARQUBE ISSUES (from remote) ===')
print()
print(f'Total unresolved issues: {len(report)}')
print(f'Full report saved to: {report_file}')
print()

if not report:
    print('No issues found. Code is clean!')
    sys.exit(0)

from collections import Counter
sev_counts = Counter(i['severity'] for i in report)
for sev in ['BLOCKER', 'CRITICAL', 'MAJOR', 'MINOR', 'INFO']:
    if sev_counts.get(sev):
        print(f'  {sev}: {sev_counts[sev]}')
print()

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

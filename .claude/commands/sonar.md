---
description: Run SonarQube analysis and fix reported issues
---

Run a SonarQube analysis against the project, fetch the results, and fix all reported issues.

## Steps

1. **Run the scan**:
   - **Local scan** (default): Execute `bash scripts/sonar-scan.sh`. This runs the sonar-scanner via Docker against the SonarQube server at localhost:9000, auto-provisions a token on first run, and outputs all issues in the file `sonar-report.json`.

2. **Parse the output**: All issues are stored in the file `sonar-report.json` Each issue in the structured output contains:
   - `File`: source file path relative to project root
   - `Line`: line number
   - `Severity`: BLOCKER, CRITICAL, or MAJOR
   - `Type`: BUG, VULNERABILITY, or CODE_SMELL
   - `Rule`: SonarQube rule identifier
   - `Message`: description of the problem

3. **Fix each issue** ordered by severity (BLOCKER first, then CRITICAL, then MAJOR, then MINOR):
   - Read the file at the specified line
   - Understand the rule violation from the rule ID and message
   - Apply the minimal fix
   - Skip issues from generated code (`src/client/`)

4. **Verify**: Run `npm run type-check` to ensure fixes don't break typing.

5. **Re-scan**: Run `bash scripts/sonar-scan.sh` again to confirm all issues are resolved. If new issues appear, fix those too.

6. **Report**: Summarize what was fixed — list each file and the change made. Tells how many iterations you have done (number of scans).

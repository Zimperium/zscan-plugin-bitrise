# zscan-plugin-bitrise

## Bitrise.io step for uploads to zScan

This plugin can be used to upload mobile applications to Zimperium (zScan) to be scanned for vulnerabilities. Using a plugin simplifies integrating mobile application security testing into CI/CD process and enables detection and remediation of vulnerabilities earlier in the application SDLC.

For more information on zScan, please see [Continuous Mobile Application Security Scanning](https://www.zimperium.com/zscan/).

## Prerequisites

1. Zimperium [MAPS](https://www.zimperium.com/mobile-app-protection/) license that includes zScan functionality.
2. API credentials with permissions to upload binaries. In your console, head over to the *Authorizations* tab in the *Account Management* section and generate a new API key that at least has the permissions of `zScan Builds - Upload` and `zScan Assessments - View`.  
3. A valid application binary (.ipa, .apk, etc.), either built by the current pipeline or otherwise accessible by the plugin.

## Parameters

### Mandatory

These parameters are mandatory, unless a default value is available as described below.

- **Endpoint**: Zimperium console base URL, e.g., `https://ziap.zimperium.com`
- **Client ID** and **Client Secret**: API credentials that can be obtained from the console. You are required to use a [Bitrise Secret](https://devcenter.bitrise.io/en/builds/secrets.html) for the Client Secret part. We recommend using a [Bitrise Secret](https://devcenter.bitrise.io/en/builds/secrets.html) for the Client ID part as well.
- **File Path**: the path or wildcard pattern for one or more binaries, either absolute or relative to the current workspace. A pattern may match up to five files.
- **Wait for Report**: if set to "true" (default), the step waits for the assessment and downloads reports. If "false", it exits after uploading the binary to zScan.
- **Report Format**: `sarif` (default), `json`, `pdf`, a comma- or whitespace-separated combination, or `all`. For example, `sarif, pdf` downloads both formats from one assessment.
- **Team Name**: name of the team to which this application belongs.  This is required only if submitting the application for the first time; values are ignored if the application already exists in the console and assigned to a team.  If not supplied, the application will be assigned to the 'Default' team.  **Note:** The API key must have additional permissions to be able to manage team assignment: `Common - Teams - Manage` and `zScan Apps - Manage`.

## Optional configuration

- **Fail on Scan Findings** (`fail_on_scan_findings`): when set to `true`, fail the step if findings meet the selected criteria. The step fetches the JSON report from the same assessment if JSON was not requested as an output.
- **Scan Evaluation Mode** (`scan_evaluation_mode`): `any_finding` (default) or `unaccepted_finding_only`.
- **Minimum Severity** (`minimum_severity`): `informational`, `low` (default), `medium`, `high`, or `critical`. Best Practices findings are excluded from gating.
- **Retry and polling controls**: `retry_attempts` (1–10, default 3), `retry_delay_seconds` (0–60, default 5), `retry_backoff_factor` (1–5, default 2), `status_timeout_minutes` (1–360, default 45), `status_poll_interval_seconds` (5–300, default 30), `report_timeout_minutes` (1–180, default 20), and `report_poll_interval_seconds` (1–120, default 6). Transient API failures are retried according to these settings. For authenticated API requests, an HTTP 401 triggers a one-time access-token refresh and request retry; if refresh fails or the retry is unauthorized, the request follows its normal error handling.

Each report is named after its application file with a `_zscan` suffix, for example `MyApp_zscan.sarif`. `ZSCAN_REPORT_PATH` retains the first report path for compatibility; `ZSCAN_REPORT_PATHS` contains all downloaded report paths, comma-separated.

## Usage

Please refer to the Bitrise.io [documentation](https://devcenter.bitrise.io/en/steps-and-workflows/introduction-to-steps/adding-steps-to-a-workflow.html) for details on adding steps to a workflow.  This step can found in the Bitrise [Step Library](https://github.com/bitrise-io/bitrise-steplib).

## Testing locally

The `test` workflow in `bitrise.yml` uploads an APK to the zScan endpoint configured in that workflow and waits for a JSON report. It performs a real scan, so only run it with an APK and credentials intended for that environment.

Set these variables in your shell before running the workflow:

- `ZSCAN_TEST_APK`: path to an APK to upload.
- `ZSCAN_CLIENT_ID`: zScan API client ID.
- `ZSCAN_CLIENT_SECRET`: zScan API client secret.

The checked-in [`bitrise.test.env.yml`](./bitrise.test.env.yml) inventory maps those variables to the test workflow inputs and provides editable, non-sensitive defaults for the endpoint, report format, team, and scan-finding options. It contains no credentials. For example:

```bash
export ZSCAN_TEST_APK="/path/to/test.apk"
export ZSCAN_CLIENT_ID="your-client-id"
read -s ZSCAN_CLIENT_SECRET
export ZSCAN_CLIENT_SECRET
bitrise run test --inventory bitrise.test.env.yml --secret-filtering
```

Enter the client secret at the hidden prompt. Do not put credentials in the inventory file or commit them. First run `bitrise run audit-this-step` to validate the step definition without uploading an APK.

## License

This plugin is licensed under the MIT License. By using this plugin, you agree to the following terms:

```text
MIT License

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## Enhancements

Submitting improvements to the plugin is welcomed and all pull requests will be approved by Zimperium after review.

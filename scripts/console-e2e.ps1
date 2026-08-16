# End-to-end acceptance for the web console.
#
# THE GATE: an operator signs in, records a round with a reading outside its
# limits, a supervisor reviews and signs it, and a report shows it â€” all over
# real HTTP against the real database.
#
# This drives the screens the way a person does: real form posts, real
# cookies, real redirects. A console that only passes unit tests is a console
# nobody has actually used.

[CmdletBinding()]
param([int]$Port = 5196)

. (Join-Path $PSScriptRoot 'dev-env.ps1')

# Stop, not Continue. Under Continue, a failed New-Object leaves a $null and
# every subsequent check quietly evaluates to false without ever reaching its
# Fail branch â€” so the run reports success having tested nothing at all. A
# harness that can pass by doing nothing is worse than no harness.
$ErrorActionPreference = 'Stop'

# Windows PowerShell 5.1 does not load System.Net.Http by default.
Add-Type -AssemblyName System.Net.Http | Out-Null

$repoRoot = Split-Path $PSScriptRoot -Parent
$TENANT   = '00000000-0000-7000-8000-00000000000a'
$ADMIN    = '00000000-0000-7000-8000-0000000000f1'
$APPROVER = '00000000-0000-7000-8000-0000000000f2'
$runTag   = -join ((1..6) | ForEach-Object { '{0:x}' -f (Get-Random -Maximum 16) })
$baseUrl  = "http://127.0.0.1:$Port"
$failures = 0
$passes   = 0
$apiJob   = $null

# Every Pass below is counted, and the run is only green if all of them ran.
# This is the second half of the defence against a harness that exits early
# and calls it success.
$EXPECTED_PASSES = 67

$operatorId = "00000000-0000-7000-8000-c0${runTag}0000"
$reviewerId = "00000000-0000-7000-8000-c1${runTag}0000"
$assetId    = "00000000-0000-7000-8000-a2${runTag}0000"
$paramId    = "00000000-0000-7000-8000-b2${runTag}0000"
$templateId = "00000000-0000-7000-8000-c2${runTag}0000"
$tvId       = "00000000-0000-7000-8000-d2${runTag}0000"
$sectionId  = "00000000-0000-7000-8000-e2${runTag}0000"
$tpId       = "00000000-0000-7000-8000-f2${runTag}0000"
$roleId     = "00000000-0000-7000-8000-b3${runTag}0000"
$supRoleId  = "00000000-0000-7000-8000-b4${runTag}0000"
$patternId  = "00000000-0000-7000-8000-b5${runTag}0000"
$handoverId = "00000000-0000-7000-8000-b6${runTag}0000"

function Step($n) { Write-Host "`n===== $n =====" -ForegroundColor Cyan }
function Fail($m) { Write-Host "FAIL: $m" -ForegroundColor Red; $script:failures++ }
function Pass($m) { Write-Host "PASS: $m" -ForegroundColor Green; $script:passes++ }

# A tiny HTTP client that keeps cookies, so the session behaves as a browser's
# would. Invoke-WebRequest needs interactive mode for some operations, which
# this environment does not have.
function New-Client {
    $handler = New-Object Net.Http.HttpClientHandler
    $handler.CookieContainer = New-Object Net.CookieContainer
    $handler.AllowAutoRedirect = $false
    $c = New-Object Net.Http.HttpClient($handler)
    $c.Timeout = [TimeSpan]::FromSeconds(30)
    return $c
}
function Get-Page($client, $url) {
    $r = $client.GetAsync($url).GetAwaiter().GetResult()
    $body = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult()
    return [pscustomobject]@{
        Status = [int]$r.StatusCode
        Body = $body
        Location = if ($r.Headers.Location) { $r.Headers.Location.ToString() } else { $null }
    }
}
# Count rendered signature blocks. One per signature actually on the record —
# the entry page draws <div class="sig"> once per row it got back from the
# database, so this counts facts rather than words.
function Signatures($body) {
    return ([regex]::Matches($body, '<div class="sig">')).Count
}

# Razor Pages validates an antiforgery token on every POST. A browser gets it
# from the hidden field the form tag helper writes; so does this. Reading it
# from the rendered page rather than disabling the check means the harness is
# proving the protection works, not routing around it.
function Get-Token($client, $url) {
    $page = Get-Page $client $url
    $m = [regex]::Match($page.Body,
        'name="__RequestVerificationToken"[^>]*value="([^"]+)"')
    if (-not $m.Success) {
        $m = [regex]::Match($page.Body,
            'value="([^"]+)"[^>]*name="__RequestVerificationToken"')
    }
    if (-not $m.Success) { throw "no antiforgery token on $url" }
    return $m.Groups[1].Value
}

function Post-Form($client, $url, $fields) {
    $pairs = New-Object 'Collections.Generic.List[Collections.Generic.KeyValuePair[String,String]]'
    foreach ($k in $fields.Keys) {
        $pairs.Add([Collections.Generic.KeyValuePair[String,String]]::new($k, [string]$fields[$k]))
    }
    # ::new, not New-Object â€” New-Object unrolls the list into positional
    # arguments and then cannot find an overload.
    $content = [Net.Http.FormUrlEncodedContent]::new($pairs)
    $r = $client.PostAsync($url, $content).GetAwaiter().GetResult()
    $body = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult()
    return [pscustomobject]@{
        Status = [int]$r.StatusCode
        Body = $body
        Location = if ($r.Headers.Location) { $r.Headers.Location.ToString() } else { $null }
    }
}

# Fetch the page carrying the form, take its token, then post â€” exactly the
# two requests a browser makes.
function Submit($client, $formUrl, $postUrl, $fields) {
    $f = @{} + $fields
    $f['__RequestVerificationToken'] = (Get-Token $client $formUrl)
    return Post-Form $client $postUrl $f
}

Push-Location $repoRoot
try {
    Step '1. seed a plant, an operator and a reviewer'
    & psql -h $env:PGHOST -p $env:PGPORT -U $env:PGUSER -d $env:PGDATABASE `
           -X -q -v ON_ERROR_STOP=1 -c @"
insert into keel.tenant (id, code, name, default_tz_id, created_by)
values ('$TENANT','FIXTURE_A','Demo Plant','Asia/Kolkata',
        '00000000-0000-7000-8000-0000000000ff')
on conflict (id) do nothing;
"@ | Out-Null

    # The password hash is computed by the application, never by the database.
    # Generated here with the same PBKDF2 parameters Keel.Api uses, so this
    # test proves the real verification path rather than a shortcut.
    $iterations = 600000
    $salt = New-Object byte[] 16
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($salt)
    $pw = 'demo-password-1'
    $kdf = New-Object Security.Cryptography.Rfc2898DeriveBytes(
        $pw, $salt, $iterations, [Security.Cryptography.HashAlgorithmName]::SHA256)
    $hash = "pbkdf2-sha256`$$iterations`$$([Convert]::ToBase64String($salt))`$$([Convert]::ToBase64String($kdf.GetBytes(32)))"

    $env:PGUSER = 'keel_app'
    $seed = @"
begin;
set local app.tenant_id = '$TENANT';
set local app.actor_id  = '$ADMIN';
set local app.actor_printed_name = 'Console E2E';

insert into keel.app_user (id, tenant_id, username, printed_name, created_by,
                           identity_verified_at, identity_verified_by,
                           esig_policy_version, esig_policy_accepted_at)
values ('$operatorId', '$TENANT', 'op.$runTag', 'Nadia Operator', '$ADMIN',
        now(), '$ADMIN', 'v1', now()),
       ('$reviewerId', '$TENANT', 'sup.$runTag', 'Kavita Supervisor', '$ADMIN',
        now(), '$ADMIN', 'v1', now());

select keel.set_user_password('$operatorId'::uuid, '$hash', false);
select keel.set_user_password('$reviewerId'::uuid, '$hash', false);

-- Two roles with genuinely different rights, because a permission test where
-- everyone holds every permission tests nothing. The operator can capture,
-- sign for their own work and read reports. Only the supervisor can review,
-- verify, correct and see the configuration.
insert into keel.role (id, tenant_id, code, name)
values ('$roleId',    '$TENANT', 'CE-OP-$runTag',  'Console E2E operator'),
       ('$supRoleId', '$TENANT', 'CE-SUP-$runTag', 'Console E2E supervisor');
-- The operator holds signature.verify deliberately. Annex 11 cl.6 is not
-- "operators may not verify" — it is that the person who performed the work
-- may not be the one who verifies it. Testing that rule with somebody who
-- cannot verify anything at all would prove the wrong thing.
insert into keel.role_permission (role_id, permission_code)
select '$roleId', code from keel.permission
 where code in ('console.access','console.capture','report.run',
                'signature.perform','signature.verify',
                'handover.give','handover.accept',
                'template.author');
-- NOT console.config: authoring a template version needs template.author and
-- nothing else. Granting the operator console.config to make this flow work
-- would have quietly widened what an operator can reach, and the earlier gate
-- caught it — which is what that gate is for.
insert into keel.role_permission (role_id, permission_code)
select '$supRoleId', code from keel.permission
 where code in ('console.access','console.capture','console.config',
                'report.run','entry.review','entry.correct',
                'signature.perform','signature.verify',
                'signature.review','signature.approve',
                'console.users','console.roles','console.devices',
                'handover.give','handover.accept','handover.countersign',
                'override.request','override.authorise','override.extend','override.remove',
                'prooftest.perform','prooftest.verify','mi.inspect','mi.deficiency',
                'mi.authorise_temp','deviation.raise','deviation.investigate','deviation.close',
                'template.author','template.review','template.approve','config.promote');
insert into keel.user_role (tenant_id, user_id, role_id, granted_by)
values ('$TENANT', '$operatorId', '$roleId',    '$ADMIN'),
       ('$TENANT', '$reviewerId', '$supRoleId', '$ADMIN');

insert into keel.asset (id, tenant_id, level_role, asset_type, code, name, tz_id, created_by)
values ('$assetId', '$TENANT', 'WORK_UNIT', 'BOILER', 'CE-BLR-$runTag', 'Console Boiler',
        'Asia/Kolkata', '$ADMIN');
insert into keel.parameter_def (id, tenant_id, code, name, data_type,
                                lsl, usl, alert_hi, action_hi, created_by)
values ('$paramId', '$TENANT', 'ce_pressure_$runTag', 'Main steam pressure', 'NUMERIC',
        0, 12, 9.5, 10.5, '$ADMIN');
insert into keel.template (id, tenant_id, code, name, category, frequency, created_by)
values ('$templateId', '$TENANT', 'ce-round-$runTag', 'Console Round', 'Operations', 'HOURLY', '$ADMIN');

insert into keel.template_version (id, tenant_id, template_id, version, created_by, source_hash,
                                   schedule_pattern_code)
values ('$tvId', '$TENANT', '$templateId', 1, '$ADMIN', sha256('ce'::bytea), '3x8/hourly');
insert into keel.section (id, tenant_id, template_version_id, ordinal, code, title)
values ('$sectionId', '$TENANT', '$tvId', 1, 'main', 'General');
insert into keel.template_parameter (id, tenant_id, section_id, parameter_def_id, ordinal)
values ('$tpId', '$TENANT', '$sectionId', '$paramId', 1);
update keel.template_version set status='IN_REVIEW' where id='$tvId';
update keel.template_version set status='APPROVED', approved_by='$APPROVER', approved_at=now()
 where id='$tvId';
select keel.publish_template_version('$tvId'::uuid, '$APPROVER'::uuid, '2026-01-01T00:00:00Z');
insert into keel.template_assignment
  (tenant_id, template_id, asset_id, user_id, assigned_by)
values ('$TENANT', '$templateId', '$assetId', '$operatorId', '$operatorId');
commit;
"@
    $out = $seed | & psql -h $env:PGHOST -p $env:PGPORT -U keel_app -d $env:PGDATABASE `
              -X -q -t -A -v ON_ERROR_STOP=1
    $env:PGUSER = 'postgres'
    if ($LASTEXITCODE -ne 0) { Fail "seeding failed: $out"; return }
    Pass 'plant, template, operator and supervisor seeded'

    Step '2. start the console'
    $apiJob = Start-Job -ScriptBlock {
        param($root, $port, $dotnetRoot)
        $env:PATH = "$dotnetRoot;$env:PATH"; $env:DOTNET_ROOT = $dotnetRoot
        $env:KEEL_DB = 'Host=localhost;Port=5433;Database=keel_dev;Username=keel_app;Password=keel_dev_only_pw'
        $env:ASPNETCORE_URLS = "http://127.0.0.1:$port"
        Set-Location $root
        dotnet run --project src/Keel.Api --no-launch-profile 2>&1
    } -ArgumentList $repoRoot, $Port, (Join-Path $env:LOCALAPPDATA 'Microsoft\dotnet')

    $ready = $false
    foreach ($i in 1..60) {
        Start-Sleep -Milliseconds 700
        try { if ((Invoke-RestMethod "$baseUrl/health" -TimeoutSec 3).status -eq 'ok') { $ready = $true; break } } catch { }
    }
    if (-not $ready) {
        Receive-Job $apiJob | Select-Object -Last 25 | ForEach-Object { Write-Host "  $_" }
        Fail 'the console did not become healthy'; return
    }
    Pass 'running'

    Step '3. an unauthenticated page redirects to sign-in'
    $anon = New-Client
    $r = Get-Page $anon "$baseUrl/capture"
    if ($r.Status -eq 302 -and $r.Location -like '/login*') {
        Pass "redirected to $($r.Location)"
    } else { Fail "expected a redirect to /login, got $($r.Status) $($r.Location)" }

    Step '4. a wrong password is refused, and says nothing useful to an attacker'
    $r = Submit $anon "$baseUrl/login" "$baseUrl/login" @{ username = "op.$runTag"; password = 'wrong'; next = '/' }
    if ($r.Status -eq 200 -and $r.Body -match 'do not match') {
        Pass 'refused without revealing whether the username exists'
    } else { Fail "expected a refusal page, got $($r.Status)" }

    Step '5. the operator signs in and records a round'

    $op = New-Client
    $r = Submit $op "$baseUrl/login" "$baseUrl/login" @{ username = "op.$runTag"; password = $pw; next = '/' }
    if ($r.Status -ne 302) { Fail "sign-in failed ($($r.Status))"; return }
    Pass 'signed in'

    $r = Get-Page $op "$baseUrl/capture?asset=$assetId&template=$tvId"
    if ($r.Body -notmatch 'Main steam pressure') {
        Fail 'the capture form did not render the template parameter'; return
    }
    Pass 'the form was drawn from the template version in force'

    # 10.8 bar: above the action limit of 10.5, below the spec limit of 12.
    $observed = (Get-Date).ToString('yyyy-MM-ddTHH:mm')
    $r = Submit $op "$baseUrl/capture?asset=$assetId&template=$tvId" "$baseUrl/capture" @{
        asset = $assetId; template = $tvId; observed = $observed
        "p_$tpId" = '10.8'
    }
    if ($r.Status -ne 302 -or $r.Location -notlike '/entry/*') {
        Fail "saving did not redirect to the entry ($($r.Status) $($r.Location))"; return
    }
    $entryUrl = $r.Location
    $entryId = $entryUrl.Split('/')[-1]
    Pass "saved, entry $entryId"

    Step '6. THE GATE: the database classified it, and the screen says so'
    $r = Get-Page $op "$baseUrl$entryUrl"
    if ($r.Body -match 'ACTION') {
        Pass '10.8 against an action limit of 10.5 is shown as ACTION'
    } else { Fail 'the entry page does not show the breach' }

    Step '7. signing without the password is refused'
    $r = Submit $op "$baseUrl$entryUrl" "$baseUrl$entryUrl`?handler=Sign" @{
        id = $entryId; meaning = 'PERFORM'; password = 'not-my-password'
    }
    $after = Get-Page $op "$baseUrl$entryUrl"
    if ($after.Body -match 'not correct') {
        Pass 'refused, and nothing was signed'
    } else { Fail 'a wrong password did not stop the signature' }

    Step '8. the operator signs Performed By'
    $r = Submit $op "$baseUrl$entryUrl" "$baseUrl$entryUrl`?handler=Sign" @{
        id = $entryId; meaning = 'PERFORM'; password = $pw
    }
    # Counting rendered signature blocks, not searching for a name. The first
    # version of this check looked for "Performed By" and "Nadia Operator"
    # anywhere on the page — and passed while nothing was being signed at all,
    # because the topbar prints the signed-in user's name and the meaning
    # dropdown lists every meaning on offer. An assertion that the page chrome
    # can satisfy is not an assertion.
    $after = Get-Page $op "$baseUrl$entryUrl"
    if ((Signatures $after.Body) -eq 1) {
        Pass 'exactly one signature is on the record'
    } else { Fail "expected 1 signature block, found $(Signatures $after.Body)" }

    Step '9. THE SECOND GATE: the same person cannot verify their own work'
    $r = Submit $op "$baseUrl$entryUrl" "$baseUrl$entryUrl`?handler=Sign" @{
        id = $entryId; meaning = 'VERIFY'; password = $pw
    }
    $after = Get-Page $op "$baseUrl$entryUrl"
    if ((Signatures $after.Body) -eq 1 -and $after.Body -match 'cannot also verify') {
        Pass 'refused - EU GMP Annex 11 cl.6, enforced by the database'
    } else { Fail 'the performer was allowed to verify their own entry' }

    Step '9b. THE THIRD GATE: an operator cannot correct a record'
    # Not "the button is hidden" — the URL itself. A permission check that
    # lives in a Razor view is a suggestion; this asserts the server refuses.
    $r = Get-Page $op "$baseUrl/correct/$entryId"
    if ($r.Status -eq 403 -and $r.Body -match 'entry\.correct') {
        Pass '403, and it names the permission that is missing'
    } else { Fail "expected 403 naming entry.correct, got $($r.Status)" }

    $r = Get-Page $op "$baseUrl$entryUrl"
    if ($r.Body -notmatch 'Correct this record') {
        Pass 'and the button is not offered either'
    } else { Fail 'the operator is shown a button they cannot use' }

    $r = Get-Page $op "$baseUrl/setup"
    if ($r.Status -eq 403) {
        Pass 'plant setup is refused to an operator as well'
    } else { Fail "expected 403 on /setup for an operator, got $($r.Status)" }

    Step '10. the supervisor signs Verified By'
    $sup = New-Client
    $r = Submit $sup "$baseUrl/login" "$baseUrl/login" @{ username = "sup.$runTag"; password = $pw; next = '/' }
    if ($r.Status -ne 302) { Fail 'supervisor sign-in failed'; return }

    # The supervisor holds capture permission but is deliberately not assigned
    # this checklist. Permission says they MAY enter data; assignment says what
    # work belongs to them.
    $unassignedCapture = Get-Page $sup "$baseUrl/capture"
    if ($unassignedCapture.Body -match 'No checklists are assigned to you yet') {
        Pass 'unassigned people are not shown unexplained checklist choices'
    } else { Fail 'an unassigned person can see checklist data entry choices' }

    $r = Submit $sup "$baseUrl$entryUrl" "$baseUrl$entryUrl`?handler=Sign" @{
        id = $entryId; meaning = 'VERIFY'; password = $pw
    }
    $after = Get-Page $sup "$baseUrl$entryUrl"
    if ((Signatures $after.Body) -eq 2) {
        Pass 'two signatures, two people, two meanings'
    } else { Fail "expected 2 signature blocks, found $(Signatures $after.Body)" }

    Step '11. the audit trail is on the record and attributable'
    # Same discipline: count table rows in the audit section rather than
    # matching a name that the header also carries.
    $trail = [regex]::Match($after.Body, '(?s)Audit trail.*?</table>')
    $rows = if ($trail.Success) { ([regex]::Matches($trail.Value, '<tr>')).Count - 1 } else { -1 }
    if ($rows -ge 1 -and $trail.Value -match 'Nadia Operator') {
        Pass "the trail carries $rows attributed event(s)"
    } else { Fail "no attributed audit trail on the entry page (rows: $rows)" }

    Step '12. the breach report finds it, and downloads as CSV'
    $from = (Get-Date).AddDays(-1).ToString('yyyy-MM-dd')
    $to   = (Get-Date).AddDays(1).ToString('yyyy-MM-dd')
    # Scoped to THIS run's entry, not to the string "10.8". Every previous run
    # of this suite left a 10.8 in the same tenant and the same day, so a bare
    # value assertion passes whether or not this run's reading is there.
    # A bare value is not a scope.
    $r = Get-Page $sup "$baseUrl/reports/breaches?from=$from&to=$to"
    if ($r.Body -match [regex]::Escape($entryId) -and $r.Body -match 'ACTION') {
        Pass 'the reading appears in the breach report'
    } else { Fail 'the breach report does not show the reading' }

    $csv = Get-Page $sup "$baseUrl/reports/breaches?from=$from&to=$to&format=csv"
    if ($csv.Body -match 'observed_utc,asset,parameter' -and $csv.Body -match '10.8') {
        Pass 'CSV carries a header row and the reading'
    } else { Fail 'the CSV export is wrong' }

    # An .xlsx is a zip. Asserting the magic bytes and that Excel's own parts
    # are inside proves a workbook was produced, not merely that bytes arrived
    # with a spreadsheet content type.
    $xl = $sup.GetAsync("$baseUrl/reports/breaches?from=$from&to=$to&format=xlsx").
              GetAwaiter().GetResult()
    $bytes = $xl.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
    $isZip = $bytes.Length -gt 4 -and $bytes[0] -eq 0x50 -and $bytes[1] -eq 0x4B
    $asText = [Text.Encoding]::ASCII.GetString($bytes)
    if ($isZip -and $asText -match 'xl/worksheets/sheet1\.xml' -and
        $asText -match 'xl/workbook\.xml') {
        Pass "Excel export is a real workbook ($($bytes.Length) bytes)"
    } else { Fail "the xlsx export is not a workbook ($($bytes.Length) bytes)" }

    Step '12b. a report is scoped, not a dump'
    # Scoping to a different asset must EXCLUDE this run's reading. A filter
    # that changes the page but not the rows is the failure this catches.
    $other = Get-Page $sup "$baseUrl/reports/breaches?from=$from&to=$to&asset=$reviewerId"
    $mine  = Get-Page $sup "$baseUrl/reports/breaches?from=$from&to=$to&asset=$assetId"
    if ($mine.Body -match [regex]::Escape($entryId) -and
        $other.Body -notmatch [regex]::Escape($entryId)) {
        Pass 'filtering by equipment actually changes which rows come back'
    } else { Fail 'the equipment filter did not scope the report' }

    if ($mine.Body -match "CE-BLR-$runTag" -and $mine.Body -match 'Keel · ') {
        Pass 'the scope is printed on the report and travels with its exports'
    } else { Fail 'the report does not state what it is scoped to' }

    # The launcher must offer the equipment and rounds to choose from, which is
    # what was missing: date boxes and nothing else.
    $launcher = Get-Page $sup "$baseUrl/reports"
    if ($launcher.Body -match 'name="asset"' -and $launcher.Body -match 'name="template"' -and
        $launcher.Body -match "CE-BLR-$runTag") {
        Pass 'the launcher lets you choose equipment and round before running'
    } else { Fail 'the reports launcher offers no scope selection' }

    Step '12d. template submenus take an operator to the right work'
    $captureNav = Get-Page $op "$baseUrl/"
    $reportNav = Get-Page $sup "$baseUrl/"
    if ($captureNav.Body -match [regex]::Escape("/capture?asset=$assetId&template=$tvId") -and
        $reportNav.Body -match [regex]::Escape("/reports?template=$templateId") -and
        $captureNav.Body -match 'Hourly') {
        Pass 'data entry and reports are grouped into template submenus by frequency'
    } else { Fail 'the template navigation is missing or not grouped by frequency' }

    Step '13. the detailed operations report traces it'
    $r = Get-Page $sup "$baseUrl/reports/summary?from=$from&to=$to"
    if ($r.Body -match "CE-BLR-$runTag" -and $r.Body -match 'Template performance' -and
        $r.Body -match 'Parameter analysis' -and $r.Body -match [regex]::Escape($entryId)) {
        Pass 'the operations report links the asset to template, parameter and record detail'
    } else { Fail 'the detailed operations report is missing traceable detail' }

    $summaryCsv = Get-Page $sup "$baseUrl/reports/summary?from=$from&to=$to&format=csv"
    if ($summaryCsv.Body -match 'record_id,asset,asset_name,template' -and
        $summaryCsv.Body -match [regex]::Escape($entryId)) {
        Pass 'the detailed report CSV carries traceable record detail'
    } else { Fail 'the detailed report CSV is missing record detail' }

    Step '14. the dashboard shows what needs attention'
    $r = Get-Page $sup "$baseUrl/"
    if ($r.Body -match 'Breaches, 24 h') {
        Pass 'dashboard renders'
    } else { Fail 'the dashboard did not render' }

    Step '15. plant setup shows the three limit tiers'
    $r = Get-Page $sup "$baseUrl/setup/parameters"
    if ($r.Body -match "ce_pressure_$runTag" -and $r.Body -match 'Alert' -and $r.Body -match 'Action') {
        Pass 'parameters and their three limit tiers are visible'
    } else { Fail 'the parameters screen is missing content' }

    Step '15a. setting up the plant from the browser'
    # An engineer adds a parameter through the screen, not through a script.
    # Asserting the row comes back is the difference between a form that posts
    # and a form that saves.
    $newParam = "ce_level_$runTag"
    $r = Submit $sup "$baseUrl/setup/parameters/new" "$baseUrl/setup/parameters/new" @{
        code = $newParam; name = 'Console E2E drum level'; dataType = 'NUMERIC'
        uom = ''; dictionary = ''; synonyms = 'drum, level'
        alertLo = '35'; alertHi = '65'; actionLo = '30'; actionHi = '70'
        lsl = '25'; usl = '75'; critical = 'on'
    }
    $list = Get-Page $sup "$baseUrl/setup/parameters?q=$newParam"
    if ($list.Body -match [regex]::Escape($newParam) -and $list.Body -match 'critical') {
        Pass 'a parameter created in the browser comes back with its limits'
    } else { Fail 'the new parameter did not save' }

    # Alert must be reached before action, or the tiers stop meaning what the
    # screen says they mean: a value could be past action without ever having
    # been an alert.
    $r = Submit $sup "$baseUrl/setup/parameters/new" "$baseUrl/setup/parameters/new" @{
        code = "ce_bad_$runTag"; name = 'Nonsense limits'; dataType = 'NUMERIC'
        uom = ''; dictionary = ''; synonyms = ''
        alertHi = '90'; actionHi = '80'
    }
    $after = Get-Page $sup "$baseUrl/setup/parameters/new"
    if ($after.Body -match 'alert limit must be reached before') {
        Pass 'alert above action is refused, with the reason'
    } else { Fail 'nonsensical limit tiers were accepted' }

    $newAsset = "CE-PUMP-$runTag"
    $r = Submit $sup "$baseUrl/setup/assets/new" "$baseUrl/setup/assets/new" @{
        code = $newAsset; name = 'Console E2E pump'; level = 'WORK_UNIT'
        type = 'PUMP'; parent = ''; tz = 'Asia/Kolkata'; criticality = 'B'
    }
    $tree = Get-Page $sup "$baseUrl/setup/assets"
    if ($tree.Body -match [regex]::Escape($newAsset)) {
        Pass 'equipment created in the browser appears in the tree'
    } else { Fail 'the new asset did not save' }

    # Two pieces of equipment with the same code would silently reattribute
    # each other's history.
    $r = Submit $sup "$baseUrl/setup/assets/new" "$baseUrl/setup/assets/new" @{
        code = $newAsset; name = 'Duplicate'; level = 'WORK_UNIT'
        type = ''; parent = ''; tz = ''; criticality = ''
    }
    $after = Get-Page $sup "$baseUrl/setup/assets/new"
    if ($after.Body -match 'already equipment with the code') {
        Pass 'a duplicate equipment code is refused'
    } else { Fail 'a duplicate equipment code was accepted' }

    Step '15g. THE EIGHTH GATE: building a round, and who may put it in force'
    $r = Submit $sup "$baseUrl/setup/templates" "$baseUrl/setup/templates?handler=Create" @{
        code = "ce-built-$runTag"; name = "Console E2E built round"; category = 'Operations'
    }
    if ($r.Status -ne 302 -or $r.Location -notlike '/setup/templates/*') {
        Fail "creating a round did not redirect to it ($($r.Status))"
    } else {
        $tplUrl = $r.Location
        $tplId = $tplUrl.Split('/')[-1]
        Pass 'a round was created'

        # The OPERATOR authors the version, so the supervisor is the only one
        # who can approve it. Two people, two browsers, one constraint
        # underneath doing the actual refusing.
        $r = Submit $op "$baseUrl$tplUrl" "$baseUrl$tplUrl`?handler=NewVersion" @{
            id = $tplId; reason = 'First version, built in the browser'
        }
        $page = Get-Page $op "$baseUrl$tplUrl"
        $verId = ([regex]::Match($page.Body, 'name="version" value="([0-9a-f-]{36})"')).Groups[1].Value
        if ($verId) { Pass 'a draft version was started' }
        else { Fail 'the draft version was not created' }

        $r = Submit $op "$baseUrl$tplUrl`?version=$verId" "$baseUrl$tplUrl`?handler=AddSection" @{
            id = $tplId; version = $verId; code = 'main'; title = 'General'
        }
        $page = Get-Page $op "$baseUrl$tplUrl`?version=$verId"
        $secId = ([regex]::Match($page.Body, 'name="sectionId" value="([0-9a-f-]{36})"')).Groups[1].Value

        # A round that records nothing is not a round.
        $r = Submit $op "$baseUrl$tplUrl`?version=$verId" "$baseUrl$tplUrl`?handler=Submit" @{
            id = $tplId; version = $verId
        }
        $page = Get-Page $op "$baseUrl$tplUrl`?version=$verId"
        if ($page.Body -match 'records nothing') {
            Pass 'a version with no parameters cannot be submitted'
        } else { Fail 'an empty round was submitted for review' }

        $r = Submit $op "$baseUrl$tplUrl`?version=$verId" "$baseUrl$tplUrl`?handler=AddParameter" @{
            id = $tplId; version = $verId; sectionId = $secId
            parameterDefId = $paramId; helpText = 'Read at the header gauge'; required = 'on'
        }
        $r = Submit $op "$baseUrl$tplUrl`?version=$verId" "$baseUrl$tplUrl`?handler=Submit" @{
            id = $tplId; version = $verId
        }
        $page = Get-Page $op "$baseUrl$tplUrl`?version=$verId"
        if ($page.Body -match 'you cannot approve it') {
            Pass 'submitted, and the author is told they cannot approve their own version'
        } else { Fail 'the version did not reach review, or offered self-approval' }

        # THE GATE: the author posting the request directly must still be
        # refused, and by the database rather than by a hidden button.
        $r = Submit $op "$baseUrl$tplUrl`?version=$verId" "$baseUrl$tplUrl`?handler=Publish" @{
            id = $tplId; version = $verId; password = $pw
        }
        $page = Get-Page $op "$baseUrl$tplUrl`?version=$verId"
        if ($page.Body -notmatch 'Published and in force') {
            Pass 'the author is refused even posting the request directly'
        } else { Fail 'an author published their own version' }

        $r = Submit $sup "$baseUrl$tplUrl`?version=$verId" "$baseUrl$tplUrl`?handler=Publish" @{
            id = $tplId; version = $verId; password = $pw
        }
        $page = Get-Page $sup "$baseUrl$tplUrl`?version=$verId"
        if ($page.Body -match 'Kavita Supervisor' -and $page.Body -match 'cannot be edited') {
            Pass 'a second person published it, and it is now frozen'
        } else { Fail 'the version was not published, or is still editable' }
    }

    Step '15c. administering people, roles and devices from the browser'
    # A role first, because a person with no role can do nothing.
    $roleCode = "CE_ADMIN_$runTag"
    $r = Submit $sup "$baseUrl/setup/roles/new" "$baseUrl/setup/roles/new" @{
        code = $roleCode; name = "Console E2E built role"
        perm = 'console.access'
    }
    $roles = Get-Page $sup "$baseUrl/setup/roles"
    if ($roles.Body -match [regex]::Escape($roleCode)) {
        Pass 'a role created in the browser appears with its permission count'
    } else { Fail 'the new role did not save' }

    $newUser = "ce.new.$runTag"
    $r = Submit $sup "$baseUrl/setup/users/new" "$baseUrl/setup/users/new?handler=Create" @{
        username = $newUser; printedName = 'Priya Newcomer'
        email = "priya.$runTag@example.test"; employeeId = "E-$runTag"
    }
    if ($r.Status -ne 302 -or $r.Location -notlike '/setup/users/*') {
        Fail "creating a person did not redirect to them ($($r.Status))"
    } else {
        $userUrl = $r.Location
        Pass 'a person created in the browser'

        # 11.100(a): a username is never reused, so the SAME name must be
        # refused even before anybody has left.
        $r = Submit $sup "$baseUrl/setup/users/new" "$baseUrl/setup/users/new?handler=Create" @{
            username = $newUser; printedName = 'Someone Else'; email = ''; employeeId = ''
        }
        $after = Get-Page $sup "$baseUrl/setup/users/new"
        if ($after.Body -match 'already taken' -or $after.Body -match 'reserv') {
            Pass 'a duplicate username is refused - 21 CFR 11.100(a)'
        } else { Fail 'a username was issued twice' }

        # Until all three of password, verified identity and accepted policy
        # are on file, the account cannot sign.
        # Asserted on the words the DETAIL page actually uses. The first version
        # of this looked for "identity not verified", which is the LIST page's
        # phrasing — a check aimed at the wrong screen fails for a reason that
        # has nothing to do with the rule it is testing.
        $page = Get-Page $sup "$baseUrl$userUrl"
        if ($page.Body -match 'A signature needs all three' -and
            $page.Body -match 'Somebody must record that they checked') {
            Pass 'the new account cannot sign yet, and the page says which parts are missing'
        } else { Fail 'a brand new account was shown as able to sign' }

        $r = Submit $sup "$baseUrl$userUrl" "$baseUrl$userUrl`?handler=Verify" @{
            id = $userUrl.Split('/')[-1]; evidence = 'Company ID checked in person'
        }
        $r = Submit $sup "$baseUrl$userUrl" "$baseUrl$userUrl`?handler=Policy" @{
            id = $userUrl.Split('/')[-1]
        }
        $r = Submit $sup "$baseUrl$userUrl" "$baseUrl$userUrl`?handler=Password" @{
            id = $userUrl.Split('/')[-1]; password = 'a-long-enough-password'; mustChange = 'on'
        }
        $page = Get-Page $sup "$baseUrl$userUrl"
        if ($page.Body -match 'Everything 21 CFR Part 11 asks for is on file' -and
            $page.Body -match 'Kavita Supervisor') {
            Pass 'password, verified identity and accepted policy together make them able to sign'
        } else { Fail 'the account is still not able to sign' }
    }

    # Verifying your own identity defeats the point of somebody verifying it.
    #
    # The id is the one the seed created rather than scraped off the list. The
    # supervisor is already verified, so their page does not render the verify
    # form at all — scraping it looked for something that is deliberately not
    # there, and a test that has to find a form to prove the server refuses a
    # request is testing the wrong layer. The server is asked directly.
    $r = Submit $sup "$baseUrl/setup/users/$reviewerId" `
                     "$baseUrl/setup/users/$reviewerId`?handler=Verify" @{
        id = $reviewerId; evidence = 'I know who I am'
    }
    $after = Get-Page $sup "$baseUrl/setup/users/$reviewerId"
    if ($after.Body -match 'cannot verify your own identity') {
        Pass 'self-verification of identity is refused'
    } else {
        Fail "somebody verified their own identity (post was $($r.Status) -> $($r.Location))"
    }

    $r = Submit $sup "$baseUrl/setup/devices" "$baseUrl/setup/devices?handler=Register" @{
        label = "CE Tablet $runTag"; platform = 'android'; asset = ''
    }
    $devs = Get-Page $sup "$baseUrl/setup/devices"
    $devId = ([regex]::Match($devs.Body,
        'name="deviceId" value="([0-9a-f-]{36})"')).Groups[1].Value
    if ($devs.Body -match "CE Tablet $runTag" -and $devId) {
        Pass 'a device registered in the browser'
    } else { Fail 'the device did not register' }

    # THE GATE for devices: the token is shown once and only its hash is kept,
    # so a second look at the page must not reveal it again.
    $r = Submit $sup "$baseUrl/setup/devices" "$baseUrl/setup/devices?handler=Issue" @{
        deviceId = $devId; actor = $reviewerId
    }
    $once = Get-Page $sup "$baseUrl/setup/devices"
    $token = ([regex]::Match($once.Body, 'class="tokenbox mono">([A-Za-z0-9_-]{20,})<')).Groups[1].Value
    $again = Get-Page $sup "$baseUrl/setup/devices"
    if ($token -and $again.Body -notmatch [regex]::Escape($token)) {
        Pass 'the device token is shown exactly once and never again'
    } else { Fail 'the token was retrievable a second time, or never shown' }

    Step '15b. THE FOURTH GATE: a correction never overwrites'
    $r = Submit $sup "$baseUrl/correct/$entryId" "$baseUrl/correct/$entryId" @{
        "p_$tpId" = '10.2'
        reasonCode = 'TRANSCRIPTION_ERROR'
        reasonText = 'Gauge read 10.2; 10.8 was written down in error.'
    }
    if ($r.Status -ne 302 -or $r.Location -notlike '/entry/*') {
        Fail "the correction did not redirect to the new record ($($r.Status))"
    } else {
        $newUrl = $r.Location
        $newId = $newUrl.Split('/')[-1]
        Pass "corrected, new record $newId"

        # The original must still say 10.8. This is the whole of 11.10(e): a
        # change may not obscure what was previously recorded, which means the
        # old value has to still BE there, not merely be described in a log.
        $old = Get-Page $sup "$baseUrl$entryUrl"
        if ($old.Body -match '10\.8' -and $old.Body -match 'AMENDED' -and
            $old.Body -match [regex]::Escape($newId)) {
            Pass 'the original still reads 10.8, is AMENDED, and links to its replacement'
        } else { Fail 'the original record did not survive the correction intact' }

        $new = Get-Page $sup "$baseUrl$newUrl"
        if ($new.Body -match '10\.2' -and $new.Body -match 'TRANSCRIPTION_ERROR' -and
            $new.Body -match [regex]::Escape($entryId)) {
            Pass 'the correction reads 10.2, carries its reason, and links back'
        } else { Fail 'the correcting record is wrong' }

        # 10.2 is above the alert limit of 9.5 but under the action limit of
        # 10.5, so the database should have classified it ALERT where the value
        # it replaced was ACTION. Asserted on the rendered chip, not on the
        # word: PowerShell's -match is case-insensitive, so "ACTION" also
        # matches the phrase "action 10.5" in the limits column, and the check
        # would have been satisfied by the description of the limit rather than
        # by the verdict against it.
        if ($new.Body -match '<span class="chip alert">' -and
            $new.Body -notmatch '<span class="chip action">') {
            Pass 'and the database re-classified it: 10.2 is ALERT, not ACTION'
        } else { Fail 'the corrected value was not re-classified' }

        $r = Get-Page $sup "$baseUrl/correct/$entryId"
        if ($r.Body -match 'already been corrected') {
            Pass 'the superseded record refuses a second correction - no forked chain'
        } else { Fail 'a superseded record can be corrected again' }

        # A corrected reading must stop counting. Otherwise the plant reports a
        # breach that the record itself says did not happen, and the report and
        # the record disagree in front of an auditor.
        $after = Get-Page $sup "$baseUrl/reports/breaches?from=$from&to=$to"
        if ($after.Body -notmatch [regex]::Escape($entryId) -and
            $after.Body -match [regex]::Escape($newId)) {
            Pass 'the report drops the superseded record and carries the correction'
        } else { Fail 'the corrected-away record is still being reported' }
    }

    Step '15e. THE SIXTH GATE: a bypass needs a compensating measure and an expiry'
    $r = Submit $sup "$baseUrl/safety/overrides" "$baseUrl/safety/overrides?handler=Request" @{
        asset = $assetId; functionRef = "PSHH-$runTag"; functionName = 'High-high pressure trip'
        kind = 'INHIBIT'; reason = 'Transmitter being replaced'
        compensating = ''; hours = '8'; mocRef = ''
    }
    $page = Get-Page $sup "$baseUrl/safety/overrides"
    if ($page.Body -match 'nothing standing in for it') {
        Pass 'a bypass with no compensating measure is refused'
    } else { Fail 'a protection was bypassed with nothing standing in for it' }

    $r = Submit $sup "$baseUrl/safety/overrides" "$baseUrl/safety/overrides?handler=Request" @{
        asset = $assetId; functionRef = "PSHH-$runTag"; functionName = 'High-high pressure trip'
        kind = 'INHIBIT'; reason = 'Transmitter being replaced under WO 44821'
        compensating = 'Continuous manual watch on the local gauge, 30-minute readings.'
        hours = '8'; mocRef = ''
    }
    $page = Get-Page $sup "$baseUrl/safety/overrides"
    if ($page.Body -match "PSHH-$runTag" -and $page.Body -match 'requested') {
        Pass 'requested, and it is REQUESTED rather than in force'
    } else { Fail 'the override request did not land' }

    $ovId = ([regex]::Match($page.Body,
        'name="id" value="([0-9a-f-]{36})"')).Groups[1].Value
    $r = Submit $sup "$baseUrl/safety/overrides" "$baseUrl/safety/overrides?handler=Authorise" @{
        id = $ovId; password = $pw
    }
    $page = Get-Page $sup "$baseUrl/safety/overrides"
    if ($page.Body -match 'Kavita Supervisor' -and
        $page.Body -notmatch '>requested<') {
        Pass 'authorising is a separate, signed act from requesting'
    } else { Fail 'the override was not authorised' }

    Step '15d. THE FIFTH GATE: shift handover, both signatures, item by item'
    # Two shifts and a handover between them, seeded directly because the
    # schedule engine materialises shifts from a pattern and that is proven
    # elsewhere. What is proven HERE is the console workflow on top of it.
    $env:PGUSER = 'keel_app'
    $shiftSeed = @"
begin;
set local app.tenant_id = '$TENANT';
set local app.actor_id  = '$ADMIN';
set local app.actor_printed_name = 'Console E2E';

insert into keel.schedule_pattern (id, tenant_id, code, name, tz_id, created_by,
                                   blocking_exceptions)
values ('$patternId', '$TENANT', 'ce-ho-$runTag', 'Console E2E 2x12', 'Asia/Kolkata',
        '$ADMIN', array['OVERDUE_PROOF_TEST','EXPIRED_ACTIVE_OVERRIDE']);
insert into keel.shift_definition (tenant_id, schedule_pattern_id, ordinal, code,
                                   start_local, duration)
values ('$TENANT', '$patternId', 1, 'DAY',   '06:00', interval '12 hours'),
       ('$TENANT', '$patternId', 2, 'NIGHT', '18:00', interval '12 hours');

-- Three days of shifts, so one of them contains this moment whatever the hour
-- and whatever the server's timezone. Asking for today only produced a window
-- that did not contain the reading captured minutes earlier, and the handover
-- then composed nothing — correctly, because nothing had happened in it.
select keel.materialise_shifts('$patternId'::uuid, '$assetId'::uuid,
                               current_date - 1, current_date + 1);

-- The shift we are IN, and the one after it. That is what a handover is
-- between; picking by shift_code picks an arbitrary day.
insert into keel.handover (id, tenant_id, from_shift_instance_id,
                           to_shift_instance_id, scope_asset_id, method,
                           prepared_started_at)
select '$handoverId', '$TENANT', cur.id, nxt.id,
       '$assetId', 'FACE_TO_FACE', now() - interval '45 minutes'
  from keel.shift_instance cur
  join lateral (
        select n.id from keel.shift_instance n
         where n.scope_asset_id = '$assetId'
           and n.starts_at_utc > cur.starts_at_utc
         order by n.starts_at_utc limit 1
       ) nxt on true
 where cur.scope_asset_id = '$assetId'
   and now() >= cur.starts_at_utc and now() < cur.ends_at_utc;
commit;
"@
    $out = $shiftSeed | & psql -h $env:PGHOST -p $env:PGPORT -U keel_app -d $env:PGDATABASE `
              -X -q -t -A -v ON_ERROR_STOP=1 2>&1
    $env:PGUSER = 'postgres'
    if ($LASTEXITCODE -ne 0) { Fail "handover seeding failed: $out" }
    else {
        # Composition pulls the plant's own facts in. It must find the reading
        # that breached earlier in this run.
        $r = Submit $op "$baseUrl/handover/$handoverId" `
                        "$baseUrl/handover/$handoverId`?handler=Compose" @{ id = $handoverId }
        $page = Get-Page $op "$baseUrl/handover/$handoverId"

        # Counted, not matched. "from the plant" also appears in the Refresh
        # button, so searching for it passes whether or not a single item was
        # composed — the same vacuous assertion this suite has been caught by
        # before. Every item renders a form carrying its own id; those are
        # facts on the page rather than words on it.
        $itemCount = ([regex]::Matches($page.Body, 'name="itemId" value="([0-9a-f-]{36})"') |
                      ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique).Count
        if ($itemCount -gt 0) {
            Pass "the handover composed $itemCount item(s) from what actually happened this shift"
        } else { Fail 'auto-composition produced nothing' }

        # Element 2: the outgoing signature.
        $r = Submit $op "$baseUrl/handover/$handoverId" `
                        "$baseUrl/handover/$handoverId`?handler=HandOver" @{
            id = $handoverId; password = $pw
        }
        $page = Get-Page $op "$baseUrl/handover/$handoverId"
        if ($page.Body -match 'Responsibility Transferred' -and
            $page.Body -match 'Nadia Operator') {
            Pass 'outgoing signed - Responsibility Transferred'
        } else { Fail 'the outgoing signature did not land' }

        # Element 3: the incoming shift cannot accept until every item has
        # been read one at a time. This is the gate that makes a handover
        # different from a notice board.
        $r = Submit $sup "$baseUrl/handover/$handoverId" `
                         "$baseUrl/handover/$handoverId`?handler=Accept" @{
            id = $handoverId; password = $pw
        }
        $page = Get-Page $sup "$baseUrl/handover/$handoverId"
        if ($page.Body -match 'still to acknowledge') {
            Pass 'incoming cannot accept with items unread'
        } else {
            Fail "the handover was accepted with $itemCount item(s) unacknowledged"
        }

        # Acknowledge every outstanding item, then accept.
        $ids = [regex]::Matches($page.Body, 'name="itemId" value="([0-9a-f-]{36})"') |
               ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique
        foreach ($iid in $ids) {
            Submit $sup "$baseUrl/handover/$handoverId" `
                        "$baseUrl/handover/$handoverId`?handler=Ack" @{
                id = $handoverId; itemId = $iid; ackNote = ''
            } | Out-Null
        }
        $r = Submit $sup "$baseUrl/handover/$handoverId" `
                         "$baseUrl/handover/$handoverId`?handler=Accept" @{
            id = $handoverId; password = $pw
        }
        $page = Get-Page $sup "$baseUrl/handover/$handoverId"
        if ($page.Body -match 'Responsibility Assumed' -and
            $page.Body -match 'Kavita Supervisor') {
            Pass "accepted after acknowledging $($ids.Count) item(s) - two signatures, two people"
        } else { Fail 'the incoming signature did not land' }
    }

    Step '15f. THE SEVENTH GATE: a deviation cannot be closed by its investigator'
    $r = Submit $sup "$baseUrl/safety/deviations" "$baseUrl/safety/deviations?handler=Raise" @{
        title = "Drum level excursion $runTag"; classification = 'MAJOR'
        category = 'PROCESS'; asset = $assetId
        description = 'Level fell below the low alarm for four minutes.'
        immediate = 'Feedwater increased manually, level restored.'
    }
    $page = Get-Page $sup "$baseUrl/safety/deviations"
    $devId = ([regex]::Match($page.Body, 'name="id" value="([0-9a-f-]{36})"')).Groups[1].Value
    if ($page.Body -match "Drum level excursion $runTag" -and $devId) {
        Pass 'a deviation was raised'
    } else { Fail 'the deviation did not save' }

    # Closing before there is a root cause and a corrective action is refused.
    $r = Submit $sup "$baseUrl/safety/deviations" "$baseUrl/safety/deviations?handler=Close" @{
        id = $devId; password = $pw
    }
    $page = Get-Page $sup "$baseUrl/safety/deviations"
    if ($page.Body -match "Drum level excursion $runTag" -and
        $page.Body -notmatch 'Closed, and verified') {
        Pass 'it cannot be closed before it has been investigated'
    } else { Fail 'a deviation was closed with no investigation' }

    $r = Submit $sup "$baseUrl/safety/deviations" "$baseUrl/safety/deviations?handler=Investigate" @{
        id = $devId; rootCause = 'Feedwater control valve sticking'
        method = '5-WHY'; corrective = 'Valve overhauled under WO 44900'
        preventive = 'Added to the six-monthly stroke test list'; capa = "CAPA-$runTag"
    }
    # The investigator signing their own closure is the Annex 11 cl.6 rule
    # again, and the database is what refuses it.
    $r = Submit $sup "$baseUrl/safety/deviations" "$baseUrl/safety/deviations?handler=Close" @{
        id = $devId; password = $pw
    }
    $page = Get-Page $sup "$baseUrl/safety/deviations?closed=true"
    if ($page.Body -notmatch 'Closed, and verified by somebody other') {
        Pass 'and the investigator cannot verify their own closure'
    } else { Fail 'the investigator closed their own deviation' }

    Step '16. the printable record carries name, time and MEANING'
    $r = Get-Page $sup "$baseUrl/reports/entry/$entryId"
    if ($r.Body -match 'Performed By' -and $r.Body -match 'Verified By' -and
        $r.Body -match 'Nadia Operator' -and $r.Body -match 'Kavita Supervisor' -and
        $r.Body -match 'Audit trail') {
        Pass '21 CFR 11.50(a) - all three on the human readable form, with the trail'
    } else { Fail 'the printable record is missing signature manifestations' }

    if ($r.Body -match 'Limits at capture' -and $r.Body -match 'action') {
        Pass 'the limits shown are the ones captured with the value'
    } else { Fail 'the printable record does not show the limits at capture' }

    Step '16b. the guide explains the product to whoever is reading it'
    # Written because somebody shown the console said they could not tell how
    # it worked. It is generated per person, so it must name THEIR equipment
    # and reflect THEIR permissions rather than describe a product in general.
    $guide = Get-Page $sup "$baseUrl/guide"
    if ($guide.Body -match 'Record a reading' -and $guide.Body -match 'Correct a record' -and
        $guide.Body -match 'Nobody can') {
        Pass 'the guide lists what this person can do, and what nobody can'
    } else { Fail 'the guide did not render its permission summary' }

    $opGuide = Get-Page $op "$baseUrl/guide"
    if ($opGuide.Body -notmatch 'Correct a record' -and
        $opGuide.Body -match 'Record readings') {
        Pass 'and it says something different to an operator than to a supervisor'
    } else { Fail 'the guide shows the same abilities to everybody' }

    Step '17. signing out ends the session'
    $r = Submit $sup "$baseUrl/" "$baseUrl/login?handler=SignOut" @{}
    $r = Get-Page $sup "$baseUrl/review"
    if ($r.Status -eq 302 -and $r.Location -like '/login*') {
        Pass 'the session no longer works'
    } else { Fail "the session survived sign-out ($($r.Status))" }
}
catch {
    Fail "the run stopped: $($_.Exception.Message)"
    Write-Host $_.ScriptStackTrace -ForegroundColor DarkGray
}
finally {
    Pop-Location
    if ($apiJob) {
        # On failure, the server's own log is the only place the reason lives.
        # Printing it here is the difference between "500" and a diagnosis.
        if ($failures -gt 0) {
            Write-Host "`n--- console log (last 40 lines) ---" -ForegroundColor DarkGray
            Receive-Job $apiJob -ErrorAction SilentlyContinue |
                Select-Object -Last 40 | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray }
        }
        Stop-Job $apiJob -ErrorAction SilentlyContinue
        Remove-Job $apiJob -Force -ErrorAction SilentlyContinue
    }
    $env:PGUSER = 'postgres'
}

Write-Host ''
Write-Host "$passes of $EXPECTED_PASSES checks passed, $failures failed"
if ($failures -gt 0) {
    Write-Host "$failures console e2e check(s) FAILED" -ForegroundColor Red; exit 1
}
if ($passes -lt $EXPECTED_PASSES) {
    Write-Host "INCOMPLETE: only $passes of $EXPECTED_PASSES checks ran. Not a pass." -ForegroundColor Red
    exit 1
}
Write-Host 'WEB CONSOLE END-TO-END PASSED' -ForegroundColor Green
exit 0

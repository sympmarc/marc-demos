#Requires -Version 7.2
<#
.SYNOPSIS
 Synthetic tests for Export-CopilotKnowledge.ps1 duplicate handling, export resumption, and large-export behavior.
.DESCRIPTION
 Runs the real script against mocked Connect-PnPOnline, Invoke-PnPGraphMethod, and Read-Host,
 using generated records only. No Microsoft Graph or tenant access is needed and nothing is
 written outside a temporary folder. Exits with code 1 if any check fails.
 -Scale adds a slow test that generates about 30,000 interaction records (roughly 110 MB of raw JSON),
 runs the export in a separate process, and checks that peak memory stays bounded.
.PARAMETER Scale
 Also run the 30,000-record memory test (takes a few minutes and needs about 1 GB of free disk space).
.EXAMPLE
 .\Test-ExportCopilotKnowledge.ps1
.EXAMPLE
 .\Test-ExportCopilotKnowledge.ps1 -Scale
#>
[CmdletBinding()]
param([switch]$Scale)
$ErrorActionPreference = 'Stop'
$script:ExportScript = Join-Path $PSScriptRoot 'export-CopilotKnowledge.ps1'
$script:Failures = 0
$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("cpk-tests-" + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $testRoot)

function Assert-True([bool]$condition, [string]$name) {
 if ($condition) { Write-Host "  PASS  $name" -ForegroundColor Green }
 else { Write-Host "  FAIL  $name" -ForegroundColor Red; $script:Failures++ }
}
function Get-FileHashText([string]$path) { (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash }
function New-Folder([string]$name) { $p = Join-Path $testRoot $name; [void](New-Item -ItemType Directory -Path $p); $p }

# --- Mocks: functions take precedence over the cmdlets of the same name inside the script ---
function global:Connect-PnPOnline { param($Url, $Tenant, $ClientId, $CertificatePath, $CertificatePassword) }
function global:Invoke-PnPGraphMethod {
 param([string]$Url, $Method, [switch]$Raw)
 $global:TestRequested.Add($Url)
 if ($Url -ceq $global:TestFailUrl) { $global:TestFailUrl = $null; throw 'simulated network failure' }
 if (-not $global:TestResponses.ContainsKey($Url)) { throw "unexpected URL requested: $Url" }
 return $global:TestResponses[$Url]
}
function global:Read-Host {
 param($Prompt, [switch]$AsSecureString)
 if ($AsSecureString) { return (ConvertTo-SecureString 'unused' -AsPlainText -Force) }
 return $global:TestResumeAnswer
}
function global:Get-PnPAccessToken {
 # An unsigned JWT-shaped string whose tid claim is the tenant the mocked session "authenticated" to.
 param([switch]$Decoded)
 if ($global:TestJwtOverride) { return $global:TestJwtOverride }
 $b64 = { param($s) [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($s)).TrimEnd('=').Replace('+', '-').Replace('/', '_') }
 $payload = @{ tid = $global:TestTenantGuid; aud = 'https://graph.microsoft.com' } | ConvertTo-Json -Compress
 return (& $b64 '{"alg":"none","typ":"JWT"}') + '.' + (& $b64 $payload) + '.signature'
}
$tenantGuid = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
$otherTenantGuid = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'
$global:TestTenantGuid = $tenantGuid
$global:TestJwtOverride = $null

function New-Record([string]$id, [string]$session, [string]$type, [string]$text) {
 $idJson = if ($id) { "`"id`":`"$id`"," } else { '' }
 "{$idJson`"sessionId`":`"$session`",`"createdDateTime`":`"2025-01-02T03:04:05.006Z`",`"interactionType`":`"$type`",`"appClass`":`"test`",`"body`":{`"contentType`":`"text`",`"content`":`"$text`"},`"attachments`":[],`"n`":1.0}"
}
function New-PageText([string[]]$records, [string]$nextLink) {
 $next = if ($nextLink) { ",`n  `"@odata.nextLink`": `"$nextLink`"" } else { '' }
 "{`n  `"value`": [ $($records -join ', ') ]$next`n}"
}
$userId = '11111111-1111-1111-1111-111111111111'
$firstUrl = "v1.0/copilot/users/$userId/interactionHistory/getAllEnterpriseInteractions?`$top=100"
$url2 = "https://graph.microsoft.com/v1.0/copilot/users/$userId/interactionHistory/getAllEnterpriseInteractions?`$top=100&`$skiptoken=AbC%2B/9+x%3D%3D&page=2"
$url3 = "https://graph.microsoft.com/v1.0/copilot/users/$userId/interactionHistory/getAllEnterpriseInteractions?`$top=100&`$skiptoken=Zz%2F-_.~9%3D&page=3"
function Set-ThreePageResponses {
 $global:TestRequested = [System.Collections.Generic.List[string]]::new()
 $global:TestFailUrl = $null
 $global:TestResponses = @{
  $firstUrl = New-PageText @((New-Record 'r1' 's1' 'userPrompt' 'one'), (New-Record 'r2' 's1' 'aiResponse' 'two')) $url2
  $url2 = New-PageText @((New-Record 'r3' 's1' 'userPrompt' 'three'), (New-Record 'r4' 's1' 'aiResponse' 'four')) $url3
  $url3 = New-PageText @((New-Record 'r5' 's1' 'userPrompt' 'five')) $null
 }
}
function Invoke-Export([string]$dir, [string]$user = $userId, [string]$tenant = 'contoso.example', [string]$answer = 'Y', [int]$maxPages = 0, [string]$source, [switch]$force, [switch]$skipMarkdown) {
 $global:TestResumeAnswer = $answer
 $flags = @{}
 if ($force) { $flags.Force = $true }
 if ($skipMarkdown) { $flags.SkipMarkdown = $true }
 try {
  if ($source) { & $script:ExportScript -OutputRoot $dir -SourceFolder $source @flags *>&1 | Out-Null }
  else { & $script:ExportScript -OutputRoot $dir -TenantId $tenant -ClientId 'c' -SharePointUrl 'https://example.invalid' -CertificatePath 'x.pfx' -UserId $user -MaxPages $maxPages @flags *>&1 | Out-Null }
  return $null
 } catch { return $_.Exception.Message }
}
function Get-State([string]$dir) { Get-Content -LiteralPath (Join-Path $dir 'Reports\DownloadState.json') -Raw | ConvertFrom-Json }
function Get-ConsolidatedIds([string]$dir) { @((Get-Content -LiteralPath (Join-Path $dir 'Consolidated\CopilotInteractions.json') -Raw | ConvertFrom-Json).id) }
function New-SyntheticPages([string]$folder, [int]$records, [int]$sessions, [int]$bodyChars = 0, [int]$perPage = 100) {
 # Writes page-NNNNN.json files with deterministic records: multi-byte text, pretty-printed and compact
 # records, case-variant, empty, null, and missing session IDs, id-less records, and identical and
 # conflicting duplicate IDs. Returns what a correct export should contain.
 $rnd = [System.Random]::new(7)
 $filler = 'Lorem ipsum dolor sit amet consectetur. ' * [Math]::Max(1, [int]($bodyChars / 40))
 $lines = [System.Collections.Generic.List[string]]::new()
 $keptIds = [System.Collections.Generic.List[string]]::new()
 $sessionKeys = [System.Collections.Generic.HashSet[string]]::new()
 for ($i = 1; $i -le $records; $i++) {
  $idJson = if ($i % 50 -eq 0) { '' } else { "`"id`":`"int-$i`"," }
  $sessionJson = if ($i % 45 -eq 0) { [void]$sessionKeys.Add('<null>'); '' }
   elseif ($i % 30 -eq 0) { [void]$sessionKeys.Add('<null>'); '"sessionId":null,' }
   else {
    $name = "19:s$($rnd.Next($sessions))@thread.v2"
    [void]$sessionKeys.Add($name.ToLowerInvariant())
    if ($i % 40 -eq 0) { $name = $name.ToUpperInvariant() }
    "`"sessionId`":`"$name`","
   }
  $type = if ($i % 2) { 'userPrompt' } else { 'aiResponse' }
  $time = ([datetime]'2025-01-01').AddSeconds($rnd.Next(10000000)).ToString('o')
  $text = "msg $i café 😀 日本語" + $(if ($type -eq 'aiResponse') { " $filler" } else { '' })
  $record = "{ $idJson$sessionJson`"createdDateTime`":`"$time`",`"interactionType`":`"$type`",`"appClass`":`"test`",`"body`":{`"contentType`":`"text`",`"content`":`"$text`"},`"attachments`":[],`"n`":1.0 }"
  if ($i % 7 -eq 0) { $record = $record -replace ',"', ",`n  `"" }
  $lines.Add($record)
  if ($i % 50 -ne 0) { $keptIds.Add("int-$i") }
 }
 $duplicates = 0
 for ($d = 1; $d -le [int]($records / 70); $d++) {
  $source = $lines[$rnd.Next($records)]
  if ($source -notmatch '"id":"int-') { continue }
  $lines.Add($(if ($d % 2) { $source } else { $source -replace 'msg ', 'EDITED ' }))
  $duplicates++
 }
 $page = 0
 for ($offset = 0; $offset -lt $lines.Count; $offset += $perPage) {
  $page++
  $chunk = $lines.GetRange($offset, [Math]::Min($perPage, $lines.Count - $offset))
  [System.IO.File]::WriteAllText((Join-Path $folder ('page-{0:D5}.json' -f $page)), "{`"value`":[$($chunk -join ',')]}")
 }
 [pscustomobject]@{ Pages = $page; TotalRecords = $lines.Count; Duplicates = $duplicates; KeptRecords = $records; KeptIds = $keptIds; Sessions = $sessionKeys.Count
  RawBytes = (Get-ChildItem $folder -Filter 'page-*.json' | Measure-Object Length -Sum).Sum }
}

try {
 Write-Host 'Duplicate records'
 $src = New-Folder 'dup-src'
 $dupPage1 = New-PageText @((New-Record 'A' 's1' 'userPrompt' 'hello'), (New-Record 'B' 's1' 'aiResponse' 'world')) 'https://graph.microsoft.com/v1.0/x'
 $dupPage2 = New-PageText @((New-Record 'B' 's1' 'aiResponse' 'world'), (New-Record 'C' 's1' 'userPrompt' 'again'), (New-Record 'A' 's1' 'userPrompt' 'hello EDITED'), (New-Record '' 's1' 'userPrompt' 'noid1'), (New-Record '' 's1' 'userPrompt' 'noid2')) $null
 [System.IO.File]::WriteAllText("$src\page-00001.json", $dupPage1)
 [System.IO.File]::WriteAllText("$src\page-00002.json", $dupPage2)
 $hash1 = Get-FileHashText "$src\page-00001.json"; $hash2 = Get-FileHashText "$src\page-00002.json"
 $out = New-Folder 'dup-out'
 $err = Invoke-Export $out -source $src
 Assert-True ($null -eq $err) "export from source folder succeeds ($err)"
 Assert-True ((Get-FileHashText "$src\page-00001.json") -eq $hash1 -and (Get-FileHashText "$src\page-00002.json") -eq $hash2) 'raw pages are byte-for-byte unchanged'
 $ids = Get-ConsolidatedIds $out
 Assert-True (($ids | Where-Object { $_ -in 'A', 'B', 'C' } | Sort-Object) -join ',' -eq 'A,B,C') 'consolidated holds each duplicated ID once'
 Assert-True ($ids.Count -eq 5) 'consolidated keeps both records without an id (3 unique + 2 id-less)'
 $csv = @(Import-Csv -LiteralPath "$out\Reports\DuplicateInteractions.csv")
 Assert-True ($csv.Count -eq 2) 'duplicate report lists 2 duplicate occurrences'
 $dupB = $csv | Where-Object Id -eq 'B'; $dupA = $csv | Where-Object Id -eq 'A'
 Assert-True ($dupB.Status -eq 'Identical' -and $dupB.KeptPage -eq 'page-00001.json' -and $dupB.DuplicatePage -eq 'page-00002.json' -and $dupB.DuplicateRecordOnPage -eq '1') 'identical duplicate reported with source pages and positions'
 Assert-True ($dupA.Status -eq 'Conflicting' -and $dupA.DuplicateRecordOnPage -eq '3') 'conflicting duplicate flagged'
 $kept = Get-Content -LiteralPath "$out\Consolidated\CopilotInteractions.json" -Raw
 Assert-True ($kept.Contains('"n":1.0') -and $kept.Contains('"hello"') -and -not $kept.Contains('hello EDITED')) 'first occurrence kept with original text; later conflicting version excluded'
 $markdown = (Get-ChildItem "$out\Conversations" -Filter *.md | Get-Content -Raw) -join "`n"
 Assert-True (([regex]::Matches($markdown, 'Interaction ID: `B`')).Count -eq 1 -and -not $markdown.Contains('EDITED')) 'Markdown renders each interaction once'
 $summary = Get-Content -LiteralPath "$out\Reports\ExportSummary.json" -Raw | ConvertFrom-Json
 Assert-True ($summary.RecordsInRawPages -eq 7 -and $summary.Records -eq 5 -and $summary.DuplicateIds -eq 2 -and $summary.ConflictingDuplicateIds -eq 1 -and $summary.RecordsWithoutId -eq 2) 'summary counts raw, kept, duplicate, conflicting, and id-less records'

 Write-Host 'Normal export and state'
 $dir = New-Folder 'normal'
 Set-ThreePageResponses
 $err = Invoke-Export $dir
 $state = Get-State $dir
 Assert-True ($null -eq $err -and $global:TestRequested.Count -eq 3) "full export downloads 3 pages ($err)"
 Assert-True ($state.Completed -eq $true -and $state.TenantId -ceq $tenantGuid -and $state.UserId -ceq $userId) 'completed state records the canonical tenant GUID (not the typed domain) and the user object ID'
 Assert-True ([System.IO.File]::ReadAllText("$dir\Raw\page-00001.json") -ceq $global:TestResponses[$firstUrl]) 'saved page text equals the response text'
 Assert-True (@(Get-ChildItem $dir -Recurse -Filter *.tmp).Count -eq 0) 'no temp files remain'

 Write-Host 'Interrupted download (failure while fetching page 2)'
 $dir = New-Folder 'fail-page2'
 Set-ThreePageResponses; $global:TestFailUrl = $url2
 $err = Invoke-Export $dir
 $state = Get-State $dir
 Assert-True ($err -like '*simulated network failure*') 'failure surfaces'
 Assert-True ((Test-Path "$dir\Raw\page-00001.json") -and -not (Test-Path "$dir\Raw\page-00002.json")) 'only the completed page exists'
 Assert-True ($state.NextPage -eq 2 -and $state.NextUrl -ceq $url2 -and -not $state.Completed) 'state points at the failed page'
 $hash1 = Get-FileHashText "$dir\Raw\page-00001.json"
 $global:TestRequested.Clear()
 $err = Invoke-Export $dir
 Assert-True ($null -eq $err -and ($global:TestRequested -join '|') -ceq "$url2|$url3") "resume fetches only pages 2 and 3 ($err)"
 Assert-True ((Get-FileHashText "$dir\Raw\page-00001.json") -eq $hash1) 'resume leaves page 1 unchanged'
 Assert-True (@(Get-ConsolidatedIds $dir).Count -eq 5 -and (Get-State $dir).Completed) 'resumed export is complete'

 Write-Host 'Crash between saving a page and updating state'
 $dir = New-Folder 'stale-state'
 Set-ThreePageResponses
 [void](Invoke-Export $dir -maxPages 2)
 $hash2 = Get-FileHashText "$dir\Raw\page-00002.json"
 # Rewind the state as if the update after page 2 never happened.
 [System.IO.File]::WriteAllText("$dir\Reports\DownloadState.json", (@{ NextUrl = $url2; NextPage = 2; Completed = $false; UserId = $userId; TenantId = $tenantGuid } | ConvertTo-Json))
 $global:TestRequested.Clear()
 $err = Invoke-Export $dir
 Assert-True ($null -eq $err -and ($global:TestRequested -join '|') -ceq $url3) "saved page 2 is not downloaded again ($err)"
 Assert-True ((Get-FileHashText "$dir\Raw\page-00002.json") -eq $hash2) 'saved page 2 left unchanged'
 Assert-True ((Get-State $dir).Completed -and @(Get-ConsolidatedIds $dir).Count -eq 5) 'export finishes with all records'

 Write-Host 'Crash after the final page was saved'
 $dir = New-Folder 'stale-final'
 Set-ThreePageResponses
 [void](Invoke-Export $dir)
 [System.IO.File]::WriteAllText("$dir\Reports\DownloadState.json", (@{ NextUrl = $url3; NextPage = 3; Completed = $false; UserId = $userId; TenantId = $tenantGuid } | ConvertTo-Json))
 $global:TestRequested.Clear()
 $err = Invoke-Export $dir
 Assert-True ($null -eq $err -and $global:TestRequested.Count -eq 0 -and (Get-State $dir).Completed) "state is completed without new requests ($err)"

 Write-Host 'Crash before page 1 finished'
 $dir = New-Folder 'first-page'
 Set-ThreePageResponses; $global:TestFailUrl = $firstUrl
 $err = Invoke-Export $dir
 Assert-True ($err -like '*simulated*' -and (Get-State $dir).NextPage -eq 1 -and -not (Get-State $dir).Completed) 'state exists before the first request'
 $err = Invoke-Export $dir
 Assert-True ($null -eq $err -and (Get-State $dir).Completed) "export resumes from page 1 ($err)"

 Write-Host 'Page validation on resume'
 $dir = New-Folder 'truncated'
 Set-ThreePageResponses
 [void](Invoke-Export $dir -maxPages 2)
 [System.IO.File]::WriteAllText("$dir\Raw\page-00002.json", '{ "value": [ {"id":"r3"')
 $err = Invoke-Export $dir
 Assert-True ($err -like '*not a complete Graph response*') 'truncated page is rejected'
 $dir = New-Folder 'gap'
 Set-ThreePageResponses
 [void](Invoke-Export $dir -maxPages 2)
 Remove-Item "$dir\Raw\page-00001.json"
 $err = Invoke-Export $dir
 Assert-True ($err -like '*numbered contiguously*') 'missing page is rejected'
 $dir = New-Folder 'tmp-cleanup'
 Set-ThreePageResponses
 [void](Invoke-Export $dir -maxPages 1)
 $leftover = "$dir\Raw\page-00002.json.$([guid]::NewGuid().ToString('N')).tmp"
 [System.IO.File]::WriteAllText($leftover, 'partial')
 $err = Invoke-Export $dir
 Assert-True ($null -eq $err -and -not (Test-Path $leftover)) "leftover temp file from an interrupted write is removed ($err)"
 $dir = New-Folder 'overwrite'
 Set-ThreePageResponses
 [void](Invoke-Export $dir -maxPages 1)
 [System.IO.File]::WriteAllText("$dir\Reports\DownloadState.json", (@{ NextUrl = $firstUrl; NextPage = 1; Completed = $false; UserId = $userId; TenantId = $tenantGuid } | ConvertTo-Json))
 $global:TestRequested.Clear()
 $err = Invoke-Export $dir -answer 'N'
 Assert-True ($err -like '*already contains pages*' -and $global:TestRequested.Count -eq 0) 'declining resume never overwrites existing pages'

 Write-Host 'Mixing exports'
 $dir = New-Folder 'mixing'
 Set-ThreePageResponses
 [void](Invoke-Export $dir -maxPages 1)
 $err = Invoke-Export $dir -user '22222222-2222-2222-2222-222222222222'
 Assert-True ($err -like '*different*user*') 'different user is rejected'
 $global:TestTenantGuid = $otherTenantGuid
 $err = Invoke-Export $dir
 $global:TestTenantGuid = $tenantGuid
 Assert-True ($err -like '*different tenant*') 'a session authenticated to a different tenant is rejected, even with the same typed -TenantId'
 Assert-True ($global:TestRequested.Count -eq 1) 'no requests were made for rejected runs'

 Write-Host 'Tenant and user identity binding'
 $dir = New-Folder 'identity-domain-alias'
 Set-ThreePageResponses
 [void](Invoke-Export $dir -maxPages 1 -tenant 'contoso.example')
 $global:TestRequested.Clear()
 $err = Invoke-Export $dir -tenant 'CONTOSO.onmicrosoft.com'
 Assert-True ($null -eq $err -and (Get-State $dir).Completed -and (Get-State $dir).TenantId -ceq $tenantGuid) "a different spelling or alias of the same tenant resumes ($err)"
 $dir = New-Folder 'identity-guid-match'
 Set-ThreePageResponses
 $err = Invoke-Export $dir -tenant $tenantGuid.ToUpper()
 Assert-True ($null -eq $err) "-TenantId given as a GUID in different case matches the authenticated tenant ($err)"
 $dir = New-Folder 'identity-guid-mismatch'
 Set-ThreePageResponses
 $err = Invoke-Export $dir -tenant $otherTenantGuid
 Assert-True ($err -like '*does not match -TenantId*' -and $global:TestRequested.Count -eq 0 -and -not (Test-Path "$dir\Reports\DownloadState.json")) 'a -TenantId GUID that differs from the authenticated tenant stops the export before any request or state'
 $dir = New-Folder 'identity-unreadable-token'
 Set-ThreePageResponses
 $global:TestJwtOverride = 'SECRET.TOKEN.VALUE'
 $err = Invoke-Export $dir
 Assert-True ($err -like '*Could not read the tenant ID*' -and $err -notmatch 'SECRET|TOKEN\.VALUE' -and $global:TestRequested.Count -eq 0) 'a token without a readable tenant claim stops the export without echoing the token'
 $noTid = '{"alg":"none"}', '{"aud":"graph"}' | ForEach-Object { [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($_)).TrimEnd('=') }
 $global:TestJwtOverride = "$($noTid[0]).$($noTid[1]).sig"
 $err = Invoke-Export $dir
 $global:TestJwtOverride = $null
 Assert-True ($err -like '*does not contain a valid tenant ID*' -and $global:TestRequested.Count -eq 0) 'a token with no tid claim stops the export'
 $mixedCaseUser = 'ABCDEF01-2345-6789-ABCD-EF0123456789'
 $canonicalUser = $mixedCaseUser.ToLowerInvariant()
 $mixedFirst = "v1.0/copilot/users/$canonicalUser/interactionHistory/getAllEnterpriseInteractions?`$top=100"
 $mixedNext = "https://graph.microsoft.com/v1.0/copilot/users/$canonicalUser/interactionHistory/getAllEnterpriseInteractions?`$top=100&`$skiptoken=u2"
 $global:TestRequested = [System.Collections.Generic.List[string]]::new()
 $global:TestResponses = @{ $mixedFirst = New-PageText @((New-Record 'u1' 's1' 'userPrompt' 'one')) $mixedNext; $mixedNext = New-PageText @((New-Record 'u2' 's1' 'userPrompt' 'two')) $null }
 $dir = New-Folder 'identity-user-case'
 [void](Invoke-Export $dir -maxPages 1 -user $mixedCaseUser)
 Assert-True ((Get-State $dir).UserId -ceq $canonicalUser) 'the user object ID is stored as a canonical lower-case GUID'
 $err = Invoke-Export $dir -user $canonicalUser
 Assert-True ($null -eq $err -and (Get-State $dir).Completed) "the same user in a different letter case resumes ($err)"

 Write-Host 'Legacy or incomplete resume state'
 $legacyStates = [ordered]@{
  'no tenant recorded' = @{ NextUrl = $url2; NextPage = 2; Completed = $false; UserId = $userId }
  'tenant recorded as a typed domain name' = @{ NextUrl = $url2; NextPage = 2; Completed = $false; UserId = $userId; TenantId = 'contoso.example' }
  'no user recorded' = @{ NextUrl = $url2; NextPage = 2; Completed = $false; TenantId = $tenantGuid }
  'user recorded as text' = @{ NextUrl = $url2; NextPage = 2; Completed = $false; UserId = 'someone'; TenantId = $tenantGuid }
  'completed state with no tenant' = @{ NextUrl = $null; NextPage = 4; Completed = $true; UserId = $userId }
 }
 foreach ($name in $legacyStates.Keys) {
  $dir = New-Folder ('legacy-' + ($name -replace '\W', '-'))
  Set-ThreePageResponses
  [void](Invoke-Export $dir -maxPages 1)
  $pageHash = Get-FileHashText "$dir\Raw\page-00001.json"
  [System.IO.File]::WriteAllText("$dir\Reports\DownloadState.json", ($legacyStates[$name] | ConvertTo-Json))
  $global:TestRequested.Clear()
  $err = Invoke-Export $dir
  Assert-True ($err -like '*does not record a verified tenant ID and user object ID*' -and $err -like '*-SourceFolder*-OutputRoot*' -and $global:TestRequested.Count -eq 0 -and (Get-FileHashText "$dir\Raw\page-00001.json") -eq $pageHash) "state with $name is rejected with recovery steps, before any request"
 }
 $dir = New-Folder 'legacy-recovery'
 Set-ThreePageResponses
 [void](Invoke-Export $dir -maxPages 2)
 [System.IO.File]::WriteAllText("$dir\Reports\DownloadState.json", (@{ NextUrl = $url3; NextPage = 3; Completed = $false; UserId = $userId } | ConvertTo-Json))
 $recoveryOut = New-Folder 'legacy-recovery-out'
 $err = Invoke-Export $recoveryOut -source "$dir\Raw"
 Assert-True ($null -eq $err -and @(Get-ConsolidatedIds $recoveryOut).Count -eq 4) "the advised recovery (-SourceFolder into a new folder) rebuilds output from the saved pages ($err)"

 Write-Host 'Output isolation with -SourceFolder'
 $isoSrc = New-Folder 'iso-src'
 [System.IO.File]::WriteAllText("$isoSrc\page-00001.json", (New-PageText @((New-Record 'i1' 'S1' 'userPrompt' 'later message'), (New-Record 'i2' 'S2' 'userPrompt' 'other session')) $null))
 $isoHash = Get-FileHashText "$isoSrc\page-00001.json"
 $isoOut = New-Folder 'iso-out'
 $err = Invoke-Export $isoOut -source $isoSrc
 Assert-True ($null -eq $err -and @(Get-ChildItem "$isoOut\Conversations" -Filter *.md).Count -eq 2) "first reconstruction into an empty output folder works ($err)"
 $outputHashes = (Get-ChildItem $isoOut -Recurse -File | Sort-Object FullName | ForEach-Object { Get-FileHashText $_.FullName }) -join ','
 $err = Invoke-Export $isoOut -source $isoSrc
 Assert-True ($err -like '*already contains * generated file(s)*' -and $err -like '*-Force*') 'a second run into the same output folder is refused without -Force'
 Assert-True ((Get-ChildItem $isoOut -Recurse -File | Sort-Object FullName | ForEach-Object { Get-FileHashText $_.FullName }) -join ',' -ceq $outputHashes) 'the refused run changed nothing'
 $otherSrc = New-Folder 'iso-src-other-export'
 [System.IO.File]::WriteAllText("$otherSrc\page-00001.json", (New-PageText @((New-Record 'x1' 'XS1' 'userPrompt' 'from a different export')) $null))
 $err = Invoke-Export $isoOut -source $otherSrc
 Assert-True ($err -like '*already contains*' -and -not ((Get-ChildItem "$isoOut\Conversations" -Filter *.md | Get-Content -Raw) -join '').Contains('different export')) 'pages from a different export are not mixed into an existing output folder'
 $err = Invoke-Export (New-Folder 'iso-force-no-source') -force
 Assert-True ($err -like '*-Force can only be used together with -SourceFolder*') '-Force without -SourceFolder is rejected'
 $emptySrc = New-Folder 'iso-src-empty'
 $err = Invoke-Export $isoOut -source $emptySrc -force
 Assert-True ($err -like '*No raw page JSON files found*' -and (Get-ChildItem $isoOut -Recurse -File | Sort-Object FullName | ForEach-Object { Get-FileHashText $_.FullName }) -join ',' -ceq $outputHashes) '-Force with a source that has no pages deletes nothing'

 Write-Host 'Stale generated files are removed'
 $staleMd = "$isoOut\Conversations\2020-01-01_deadbeefdeadbeef.md"
 [System.IO.File]::WriteAllText($staleMd, '# stale session from an earlier run')
 [System.IO.File]::WriteAllText("$isoOut\Conversations\my-notes.md", 'user file')
 [System.IO.File]::WriteAllText("$isoOut\Reports\notes.txt", 'user file')
 [System.IO.File]::WriteAllText("$isoOut\Reports\DuplicateInteractions.csv", 'stale')
 $err = Invoke-Export $isoOut -source $isoSrc -force
 Assert-True ($null -eq $err -and -not (Test-Path $staleMd) -and -not (Test-Path "$isoOut\Reports\DuplicateInteractions.csv")) "-Force replaces generated files, including stale Markdown and a stale duplicate report ($err)"
 Assert-True ((Test-Path "$isoOut\Conversations\my-notes.md") -and (Test-Path "$isoOut\Reports\notes.txt")) 'files the script did not generate are left alone'
 Assert-True (@(Get-ChildItem "$isoOut\Conversations" -Filter '20*.md').Count -eq 2 -and (Get-FileHashText "$isoSrc\page-00001.json") -eq $isoHash) 'only the current sessions remain as Markdown, and raw pages are unchanged'
 $changedSrc = New-Folder 'iso-src-changed'
 [System.IO.File]::WriteAllText("$changedSrc\page-00001.json", (New-PageText @((New-Record 'i1' 'S1' 'userPrompt' 'later message')) $null))
 $earlier = (New-Record 'i0' 'S1' 'userPrompt' 'earlier message') -replace '2025-01-02', '2024-06-15'
 [System.IO.File]::WriteAllText("$changedSrc\page-00002.json", (New-PageText @($earlier) $null))
 $changedOut = New-Folder 'iso-out-changed'
 [void](Invoke-Export $changedOut -source $isoSrc)
 $oldNames = @(Get-ChildItem "$changedOut\Conversations" -Filter *.md | ForEach-Object Name)
 $err = Invoke-Export $changedOut -source $changedSrc -force
 $newNames = @(Get-ChildItem "$changedOut\Conversations" -Filter *.md | ForEach-Object Name)
 Assert-True ($null -eq $err -and $newNames.Count -eq 1 -and $newNames[0] -like '2024-06-15_*' -and ($oldNames | Where-Object { $_ -like '2025-01-02_*' }).Count -eq 2) 'a session whose first date changed leaves a single file under its new name, not two'
 $err = Invoke-Export $isoOut -source $isoSrc -force -skipMarkdown
 Assert-True ($null -eq $err -and @(Get-ChildItem "$isoOut\Conversations" -Filter '20*.md').Count -eq 0 -and -not (Test-Path "$isoOut\Reports\ConversationIndex.csv") -and (Test-Path "$isoOut\Consolidated\CopilotInteractions.json")) "-SkipMarkdown leaves no Markdown or conversation index from an earlier run ($err)"
 $dir = New-Folder 'stale-on-resume'
 Set-ThreePageResponses
 [void](Invoke-Export $dir -maxPages 1)
 [System.IO.File]::WriteAllText("$dir\Conversations\2020-01-01_deadbeefdeadbeef.md", '# stale')
 [System.IO.File]::WriteAllText("$dir\Reports\ConversationIndex.csv", 'stale')
 $err = Invoke-Export $dir
 Assert-True ($null -eq $err -and -not (Test-Path "$dir\Conversations\2020-01-01_deadbeefdeadbeef.md") -and ((Import-Csv "$dir\Reports\ConversationIndex.csv").Count -eq 1)) "a resumed export replaces Markdown from its earlier partial run ($err)"

 Write-Host 'Larger dataset consistency (3,000 records)'
 $bigSrc = New-Folder 'big-src'
 $big = New-SyntheticPages $bigSrc -records 3000 -sessions 120
 $bigHashes = Get-ChildItem $bigSrc -Filter 'page-*.json' | ForEach-Object { Get-FileHashText $_.FullName }
 $bigOut = New-Folder 'big-out'
 $err = Invoke-Export $bigOut -source $bigSrc
 Assert-True ($null -eq $err) "export succeeds ($err)"
 Assert-True ((@(Get-ChildItem $bigSrc -Filter 'page-*.json' | ForEach-Object { Get-FileHashText $_.FullName }) -join ',') -ceq ($bigHashes -join ',')) 'raw pages unchanged'
 $consolidatedText = [System.IO.File]::ReadAllText("$bigOut\Consolidated\CopilotInteractions.json")
 $consolidatedRecords = @($consolidatedText | ConvertFrom-Json)
 Assert-True ($consolidatedRecords.Count -eq $big.KeptRecords -and $big.Duplicates -gt 20) "consolidated keeps $($big.KeptRecords) of $($big.TotalRecords) records ($($big.Duplicates) duplicates removed)"
 Assert-True ((@($consolidatedRecords.id | Where-Object { $_ }) -join '|') -ceq ($big.KeptIds -join '|')) 'consolidated keeps first occurrences in page order'
 Assert-True ($consolidatedText.Contains('"n":1.0') -and $consolidatedText.Contains('café 😀 日本語')) 'consolidated keeps original number and multi-byte text'
 $indexRows = @(Import-Csv -LiteralPath "$bigOut\Reports\InteractionIndex.csv")
 Assert-True ($indexRows.Count -eq $big.KeptRecords -and (@($indexRows.Id | Where-Object { $_ }) -join '|') -ceq ($big.KeptIds -join '|')) 'InteractionIndex.csv rows match the consolidated records in order'
 $rawDates = [regex]::Matches($consolidatedText, '"createdDateTime":"([^"]+)"') | ForEach-Object { $_.Groups[1].Value }
 Assert-True ((@($indexRows.Date) -join '|') -ceq ($rawDates -join '|')) 'InteractionIndex.csv Date is the original ISO text'
 $markdown = (Get-ChildItem "$bigOut\Conversations" -Filter *.md | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) }) -join "`n"
 $renderedIds = @([regex]::Matches($markdown, 'Interaction ID: `([^`]*)`') | ForEach-Object { $_.Groups[1].Value })
 Assert-True ($renderedIds.Count -eq $big.KeptRecords -and @($renderedIds | Where-Object { $_ } | Sort-Object -Unique).Count -eq $big.KeptIds.Count) 'Markdown renders every kept interaction exactly once'
 Assert-True ($markdown.Contains('msg 1 café 😀 日本語') -and -not $markdown.Contains('EDITED')) 'Markdown text survives byte-offset reads; conflicting duplicates are not rendered'
 $conversationRows = @(Import-Csv -LiteralPath "$bigOut\Reports\ConversationIndex.csv")
 $bigSummary = Get-Content -LiteralPath "$bigOut\Reports\ExportSummary.json" -Raw | ConvertFrom-Json
 Assert-True ($conversationRows.Count -eq $big.Sessions -and $bigSummary.Sessions -eq $big.Sessions -and ($conversationRows | Measure-Object Records -Sum).Sum -eq $big.KeptRecords) "sessions grouped case-insensitively ($($big.Sessions) sessions, all records assigned)"
 Assert-True ($bigSummary.Records -eq $big.KeptRecords -and $bigSummary.RecordsInRawPages -eq $big.TotalRecords -and $bigSummary.DuplicateIds -eq $big.Duplicates) 'summary matches the generated dataset'
 Assert-True (@(Import-Csv -LiteralPath "$bigOut\Reports\DuplicateInteractions.csv").Count -eq $big.Duplicates) 'duplicate report lists every excluded record'
 Assert-True (@(Get-ChildItem $bigOut -Recurse -Filter *.tmp).Count -eq 0) 'no temp files remain'

 Write-Host 'Session order matches the previous Group-Object behavior'
 $orderSrc = New-Folder 'order-src'
 $orderPage = New-PageText @(
  '{"id":"o1","sessionId":"S-Two","createdDateTime":"2025-01-01T00:00:01Z","interactionType":"userPrompt","body":{"content":"a"}}',
  '{"id":"o2","createdDateTime":"2025-01-01T00:00:02Z","interactionType":"userPrompt","body":{"content":"b"}}',
  '{"id":"o3","sessionId":"","createdDateTime":"2025-01-01T00:00:03Z","interactionType":"userPrompt","body":{"content":"c"}}',
  '{"id":"o4","sessionId":"s-one","createdDateTime":"2025-01-01T00:00:04Z","interactionType":"userPrompt","body":{"content":"d"}}',
  '{"id":"o5","sessionId":null,"createdDateTime":"2025-01-01T00:00:05Z","interactionType":"userPrompt","body":{"content":"e"}}',
  '{"id":"o6","sessionId":"S-One","createdDateTime":"2025-01-01T00:00:06Z","interactionType":"userPrompt","body":{"content":"f"}}') $null
 [System.IO.File]::WriteAllText("$orderSrc\page-00001.json", $orderPage)
 $orderOut = New-Folder 'order-out'
 [void](Invoke-Export $orderOut -source $orderSrc)
 $orderRows = @(Import-Csv -LiteralPath "$orderOut\Reports\ConversationIndex.csv")
 Assert-True ((($orderRows | ForEach-Object { "$($_.SessionId):$($_.Records)" }) -join '|') -ceq ':2|:1|s-one:2|S-Two:1') 'null/missing group first (explicit null present), empty string next, then sorted IDs; case variants merged under the first-seen spelling'
 $orderSrc2 = New-Folder 'order-src2'
 [System.IO.File]::WriteAllText("$orderSrc2\page-00001.json", (New-PageText @(
  '{"id":"p1","createdDateTime":"2025-01-01T00:00:01Z","interactionType":"userPrompt","body":{"content":"a"}}',
  '{"id":"p2","sessionId":"S-Two","createdDateTime":"2025-01-01T00:00:02Z","interactionType":"userPrompt","body":{"content":"b"}}',
  '{"id":"p3","sessionId":"S-One","createdDateTime":"2025-01-01T00:00:03Z","interactionType":"userPrompt","body":{"content":"c"}}') $null))
 $orderOut2 = New-Folder 'order-out2'
 [void](Invoke-Export $orderOut2 -source $orderSrc2)
 Assert-True (((Import-Csv -LiteralPath "$orderOut2\Reports\ConversationIndex.csv") | ForEach-Object { $_.SessionId }) -join '|' -ceq 'S-One|S-Two|') 'a group whose sessionId is only missing sorts last'

 if ($Scale) {
  Write-Host 'Scale: about 30,000 records, peak memory in a separate process'
  $scaleSrc = New-Folder 'scale-src'
  $scaleData = New-SyntheticPages $scaleSrc -records 30000 -sessions 1400 -bodyChars 5000
  $rawMB = [int]($scaleData.RawBytes / 1MB)
  $scaleOut = New-Folder 'scale-out'
  $childCommand = "`$sw = [Diagnostics.Stopwatch]::StartNew(); & '$($script:ExportScript)' -OutputRoot '$scaleOut' -SourceFolder '$scaleSrc' *>`$null; 'SECONDS=' + [int]`$sw.Elapsed.TotalSeconds; 'PEAKMB=' + [int]([Diagnostics.Process]::GetCurrentProcess().PeakWorkingSet64 / 1MB)"
  $childOutput = & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -Command $childCommand
  $peakMB = [int](($childOutput | Where-Object { $_ -like 'PEAKMB=*' }) -replace 'PEAKMB=')
  $seconds = [int](($childOutput | Where-Object { $_ -like 'SECONDS=*' }) -replace 'SECONDS=')
  Write-Host "  Raw size $rawMB MB, $($scaleData.TotalRecords) records: peak working set $peakMB MB, $seconds s"
  # The previous load-everything design peaked at about 5.5x the raw size; streaming should stay near the runtime baseline.
  Assert-True ($peakMB -lt [Math]::Max(300, $rawMB * 3)) 'peak memory stays bounded (under 300 MB or 3x raw size)'
  $scaleSummary = Get-Content -LiteralPath "$scaleOut\Reports\ExportSummary.json" -Raw | ConvertFrom-Json
  Assert-True ($scaleSummary.Records -eq $scaleData.KeptRecords -and $scaleSummary.Sessions -eq $scaleData.Sessions -and $scaleSummary.DuplicateIds -eq $scaleData.Duplicates) 'record, session, and duplicate counts are correct'
  Assert-True (@(Get-ChildItem "$scaleOut\Conversations" -Filter *.md).Count -le $scaleData.Sessions -and (Get-Item "$scaleOut\Consolidated\CopilotInteractions.json").Length -gt 0.9 * $scaleData.RawBytes * ($scaleData.KeptRecords / $scaleData.TotalRecords)) 'Markdown and consolidated output were produced at full size'
 }

 Write-Host 'Pagination link validation'
 $helperTokens = $null; $helperErrors = $null
 $helperAst = [System.Management.Automation.Language.Parser]::ParseFile($script:ExportScript, [ref]$helperTokens, [ref]$helperErrors)
 $helperAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in 'Get-FirstPageUrl', 'Confirm-GraphPageUrl' }, $false) | ForEach-Object { . ([scriptblock]::Create($_.Extent.Text)) }
 $otherUser = '22222222-2222-2222-2222-222222222222'
 $endpointPath = "v1.0/copilot/users/$userId/interactionHistory/getAllEnterpriseInteractions"
 $base = "https://graph.microsoft.com/$endpointPath"
 $acceptedLinks = [ordered]@{
  'token with encoded and base64 characters' = "$base`?`$top=100&`$skiptoken=AbC%2B/9+x%3D%3D&x=1"
  'upper-case host and user ID' = "https://GRAPH.MICROSOFT.COM/v1.0/copilot/users/$($userId.ToUpper())/interactionHistory/getAllEnterpriseInteractions?`$skiptoken=t"
  'OData function-call form' = "$base()?`$skiptoken=t"
  'OData key form' = "https://graph.microsoft.com/v1.0/copilot/users('$userId')/interactionHistory/getAllEnterpriseInteractions?`$skiptoken=t"
  'US Government host' = "https://graph.microsoft.us/$endpointPath`?`$skiptoken=t"
  'DoD host' = "https://dod-graph.microsoft.us/$endpointPath`?`$skiptoken=t"
  'no query' = $base
 }
 $wronglyRejected = @($acceptedLinks.Keys | Where-Object { try { Confirm-GraphPageUrl $acceptedLinks[$_] $userId 'test'; $false } catch { $true } })
 Assert-True ($wronglyRejected.Count -eq 0) "legitimate continuation links are accepted ($($acceptedLinks.Count) forms)$(if ($wronglyRejected) { ': rejected ' + ($wronglyRejected -join ', ') })"
 Assert-True $(try { Confirm-GraphPageUrl $firstUrl $userId 'test'; $true } catch { $false }) 'the first-page request for the selected user is accepted'
 Assert-True $(try { Confirm-GraphPageUrl (Get-FirstPageUrl $otherUser) $userId 'test'; $false } catch { $true }) 'a first-page request for a different user is rejected'
 $rejectedLinks = [ordered]@{
  'http scheme' = "http://graph.microsoft.com/$endpointPath`?`$skiptoken=secret-token"
  'relative link' = "$endpointPath`?`$skiptoken=secret-token"
  'protocol-relative link' = "//evil.example/$endpointPath`?`$skiptoken=secret-token"
  'file scheme' = "file://graph.microsoft.com/$endpointPath"
  'javascript scheme' = 'javascript:alert(1)'
  'unapproved host' = "https://evil.example/$endpointPath`?`$skiptoken=secret-token"
  'approved name as a subdomain of another host' = "https://graph.microsoft.com.evil.example/$endpointPath`?`$skiptoken=secret-token"
  'approved name as a suffix' = "https://evil-graph.microsoft.com/$endpointPath`?`$skiptoken=secret-token"
  'extra subdomain' = "https://eu.graph.microsoft.com/$endpointPath`?`$skiptoken=secret-token"
  'trailing-dot host' = "https://graph.microsoft.com./$endpointPath`?`$skiptoken=secret-token"
  'user info redirecting to another host' = "https://graph.microsoft.com@evil.example/$endpointPath`?`$skiptoken=secret-token"
  'user info on the approved host' = "https://user:pw@graph.microsoft.com/$endpointPath`?`$skiptoken=secret-token"
  'unexpected port' = "https://graph.microsoft.com:8443/$endpointPath`?`$skiptoken=secret-token"
  'explicit default port' = "https://graph.microsoft.com:443/$endpointPath`?`$skiptoken=secret-token"
  'backslash host trick' = "https://evil.example\@graph.microsoft.com/$endpointPath`?`$skiptoken=secret-token"
  'different user ID' = "https://graph.microsoft.com/v1.0/copilot/users/$otherUser/interactionHistory/getAllEnterpriseInteractions?`$skiptoken=secret-token"
  'user ID with extra characters' = "https://graph.microsoft.com/v1.0/copilot/users/${userId}0/interactionHistory/getAllEnterpriseInteractions?`$skiptoken=secret-token"
  'dot-segment path traversal to another user' = "https://graph.microsoft.com/v1.0/copilot/users/$userId/../$otherUser/interactionHistory/getAllEnterpriseInteractions?`$skiptoken=secret-token"
  'percent-encoded slash in path' = "https://graph.microsoft.com/v1.0/copilot/users/$userId%2Finteraction/getAllEnterpriseInteractions?`$skiptoken=secret-token"
  'different endpoint' = "https://graph.microsoft.com/v1.0/users/$userId/messages?`$skiptoken=secret-token"
  'beta API version' = "https://graph.microsoft.com/beta/copilot/users/$userId/interactionHistory/getAllEnterpriseInteractions?`$skiptoken=secret-token"
  'extra path segment' = "$base/extra`?`$skiptoken=secret-token"
  'fragment' = "$base`?`$skiptoken=secret-token#fragment"
  'space in link' = "$base`?`$skiptoken=secret token"
  'CRLF in link' = "$base`?`$skiptoken=secret-token`r`nHost: evil.example"
  'trailing newline' = "$base`?`$skiptoken=secret-token`n"
  'empty link' = ''
  'oversized link' = "$base`?`$skiptoken=" + ('a' * 17000)
 }
 $notRejected = [System.Collections.Generic.List[string]]::new()
 $echoed = [System.Collections.Generic.List[string]]::new()
 foreach ($name in $rejectedLinks.Keys) {
  try { Confirm-GraphPageUrl $rejectedLinks[$name] $userId 'test source'; $notRejected.Add($name) }
  catch { if ($_.Exception.Message -match 'secret-token|evil\.example|pw@' -or $_.Exception.Message -notlike '*(test source)*') { $echoed.Add($name) } }
 }
 Assert-True ($notRejected.Count -eq 0) "malicious or malformed links are rejected ($($rejectedLinks.Count) cases)$(if ($notRejected) { ': accepted ' + ($notRejected -join ', ') })"
 Assert-True ($echoed.Count -eq 0) 'error messages name the source but never echo the link or its token'

 Write-Host 'Pagination links in a live export'
 $dir = New-Folder 'token-exact'
 Set-ThreePageResponses
 $err = Invoke-Export $dir
 Assert-True ($null -eq $err -and ($global:TestRequested -join '|') -ceq "$firstUrl|$url2|$url3") "continuation links are requested exactly as returned ($err)"
 foreach ($case in @(
   @{ Name = 'unapproved host'; Link = "https://evil.example/$endpointPath`?`$skiptoken=secret-token" },
   @{ Name = 'different user ID'; Link = "https://graph.microsoft.com/v1.0/copilot/users/$otherUser/interactionHistory/getAllEnterpriseInteractions?`$skiptoken=secret-token" },
   @{ Name = 'http scheme'; Link = "http://graph.microsoft.com/$endpointPath`?`$skiptoken=secret-token" })) {
  $dir = New-Folder ('live-' + ($case.Name -replace '\W', '-'))
  Set-ThreePageResponses
  $page1 = New-PageText @((New-Record 'r1' 's1' 'userPrompt' 'one')) $case.Link
  $global:TestResponses[$firstUrl] = $page1
  $err = Invoke-Export $dir
  Assert-True ($err -like '*Refusing to use a Microsoft Graph pagination link*nextLink returned with page 1*' -and $err -notmatch 'secret-token|evil\.example') "live nextLink with $($case.Name) is refused without echoing it"
  Assert-True ($global:TestRequested.Count -eq 1 -and $global:TestRequested[0] -ceq $firstUrl) "no request is sent to the $($case.Name) link"
  Assert-True ([System.IO.File]::ReadAllText("$dir\Raw\page-00001.json") -ceq $page1) 'the page that carried the link is still saved unchanged'
  $global:TestRequested.Clear()
  $err = Invoke-Export $dir
  Assert-True ($err -like '*nextLink in saved page 1*' -and $global:TestRequested.Count -eq 0) "resuming does not follow the saved $($case.Name) link"
 }

 Write-Host 'Tampered resume state and saved pages'
 foreach ($case in @(
   @{ Name = 'unapproved host'; Link = "https://evil.example/$endpointPath`?`$skiptoken=secret-token" },
   @{ Name = 'different user ID'; Link = "https://graph.microsoft.com/v1.0/copilot/users/$otherUser/interactionHistory/getAllEnterpriseInteractions?`$skiptoken=secret-token" },
   @{ Name = 'http scheme'; Link = "http://graph.microsoft.com/$endpointPath`?`$skiptoken=secret-token" },
   @{ Name = 'user info'; Link = "https://graph.microsoft.com@evil.example/$endpointPath`?`$skiptoken=secret-token" })) {
  $dir = New-Folder ('state-' + ($case.Name -replace '\W', '-'))
  Set-ThreePageResponses
  [void](Invoke-Export $dir -maxPages 1)
  [System.IO.File]::WriteAllText("$dir\Reports\DownloadState.json", (@{ NextUrl = $case.Link; NextPage = 2; Completed = $false; UserId = $userId; TenantId = $tenantGuid } | ConvertTo-Json))
  $global:TestRequested.Clear()
  $err = Invoke-Export $dir
  Assert-True ($err -like '*(resume state)*' -and $err -notmatch 'secret-token|evil\.example' -and $global:TestRequested.Count -eq 0) "state file pointing at $($case.Name) is rejected before any request"
 }
 $dir = New-Folder 'page-tampered'
 Set-ThreePageResponses
 [void](Invoke-Export $dir -maxPages 1)
 $evilLink = "https://evil.example/$endpointPath`?`$skiptoken=secret-token"
 $tamperedPage = [System.IO.File]::ReadAllText("$dir\Raw\page-00001.json").Replace($url2, $evilLink)
 [System.IO.File]::WriteAllText("$dir\Raw\page-00001.json", $tamperedPage)
 [System.IO.File]::WriteAllText("$dir\Reports\DownloadState.json", (@{ NextUrl = $evilLink; NextPage = 2; Completed = $false; UserId = $userId; TenantId = $tenantGuid } | ConvertTo-Json))
 $global:TestRequested.Clear()
 $err = Invoke-Export $dir
 Assert-True ($err -like '*nextLink in saved page 1*' -and $global:TestRequested.Count -eq 0) 'a saved page and state edited together to use another host are still rejected'
 $dir = New-Folder 'page-tampered-stale'
 Set-ThreePageResponses
 [void](Invoke-Export $dir -maxPages 2)
 [System.IO.File]::WriteAllText("$dir\Reports\DownloadState.json", (@{ NextUrl = $url2; NextPage = 2; Completed = $false; UserId = $userId; TenantId = $tenantGuid } | ConvertTo-Json))
 [System.IO.File]::WriteAllText("$dir\Raw\page-00002.json", [System.IO.File]::ReadAllText("$dir\Raw\page-00002.json").Replace($url3, $evilLink))
 $global:TestRequested.Clear()
 $err = Invoke-Export $dir
 Assert-True ($err -like '*nextLink in saved page 2*' -and $global:TestRequested.Count -eq 0) 'the link recovered from the last saved page is validated before it is followed'
 $dir = New-Folder 'bad-user-id'
 Set-ThreePageResponses
 foreach ($badUser in '../../users', "$userId/../x", "$userId`?`$select=id", 'not-a-guid', '{11111111-1111-1111-1111-111111111111}') {
  $global:TestRequested.Clear()
  $err = Invoke-Export $dir -user $badUser
  Assert-True ($err -like '*object ID (a GUID)*' -and $global:TestRequested.Count -eq 0) "user ID '$badUser' is rejected before any request"
 }

 Write-Host 'Atomic write'
 $tokens = $null; $errors = $null
 $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:ExportScript, [ref]$tokens, [ref]$errors)
 $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Save-TextAtomic' }, $false) | ForEach-Object { . ([scriptblock]::Create($_.Extent.Text)) }
 $target = Join-Path $testRoot 'atomic.json'
 Save-TextAtomic '{"v":1}' $target
 Save-TextAtomic '{"v":2}' $target
 Assert-True ([System.IO.File]::ReadAllText($target) -ceq '{"v":2}') 'existing file is replaced whole'
 $blocked = New-Folder 'blocked-target'
 $threw = $false
 try { Save-TextAtomic '{"v":3}' $blocked } catch { $threw = $true }
 Assert-True ($threw -and @(Get-ChildItem $testRoot -Filter 'blocked-target.*.tmp').Count -eq 0) 'failed replace throws and leaves no temp file'

 Write-Host 'Abandoned temporary files'
 $hex = '0123456789abcdef0123456789abcdef'
 $hexB = 'fedcba9876543210fedcba9876543210'
 $partial = '{ "value": [ {"id":"r3","sessionId'
 $dir = New-Folder 'temp-resume'
 Set-ThreePageResponses
 [void](Invoke-Export $dir -maxPages 1)
 $page1Hash = Get-FileHashText "$dir\Raw\page-00001.json"
 # What a killed process leaves behind: partially written temp files next to the final names.
 $abandoned = @("$dir\Raw\page-00002.json.$hex.tmp", "$dir\Reports\DownloadState.json.$hex.tmp", "$dir\Reports\ExportSummary.json.$hexB.tmp", "$dir\Consolidated\CopilotInteractions.json.$hex.tmp")
 foreach ($file in $abandoned) { [System.IO.File]::WriteAllText($file, $partial) }
 # Near misses and unrelated files must survive: wrong name, length, case, folder, or extra suffix.
 $keepers = @(
  "$dir\Raw\page-00002.json.tmp", "$dir\Raw\page-00002.json.$($hex.Substring(1)).tmp", "$dir\Raw\page-00002.json.$($hex)0.tmp",
  "$dir\Raw\page-00002.json.$($hexB.ToUpper()).tmp", "$dir\Raw\page-2.json.$hex.tmp", "$dir\Raw\notes.json.$hex.tmp",
  "$dir\Raw\page-00002.json.$hexB.tmp.bak", "$dir\Raw\page-00002.json.$hexB.TMP",
  "$dir\Reports\CopilotInteractions.json.$hex.tmp", "$dir\Reports\page-00001.json.$hex.tmp", "$dir\Reports\notes.txt",
  "$dir\Consolidated\DownloadState.json.$hex.tmp", "$dir\Consolidated\unrelated.tmp")
 foreach ($file in $keepers) { [System.IO.File]::WriteAllText($file, 'keep') }
 $lookalikeFolder = "$dir\Raw\page-00003.json.$hex.tmp"
 [void](New-Item -ItemType Directory -Path $lookalikeFolder)
 $global:TestRequested.Clear()
 $err = Invoke-Export $dir
 Assert-True ($null -eq $err -and (Get-State $dir).Completed) "export resumes after an interrupted run left temp files ($err)"
 Assert-True (@($abandoned | Where-Object { Test-Path -LiteralPath $_ }).Count -eq 0) 'abandoned temp files are removed from Raw, Consolidated, and Reports'
 Assert-True (@($keepers | Where-Object { -not (Test-Path -LiteralPath $_) -or [System.IO.File]::ReadAllText($_) -cne 'keep' }).Count -eq 0) 'near-miss names, wrong-folder temp files, and unrelated files are untouched'
 Assert-True ((Test-Path -LiteralPath $lookalikeFolder -PathType Container)) 'a directory with a temp-like name is not removed'
 Assert-True ((Get-FileHashText "$dir\Raw\page-00001.json") -eq $page1Hash -and [System.IO.File]::ReadAllText("$dir\Raw\page-00002.json") -ceq $global:TestResponses[$url2] -and @(Get-ConsolidatedIds $dir).Count -eq 5) 'saved pages and export data are intact and the interrupted page was downloaded complete'

 Write-Host 'Abandoned temporary files with -SourceFolder'
 $tempSrc = New-Folder 'temp-source'
 [System.IO.File]::WriteAllText("$tempSrc\page-00001.json", (New-PageText @((New-Record 't1' 'S1' 'userPrompt' 'hello')) $null))
 $sourceTemp = "$tempSrc\page-00002.json.$hex.tmp"
 [System.IO.File]::WriteAllText($sourceTemp, 'keep')
 $tempOut = New-Folder 'temp-source-out'
 foreach ($sub in 'Raw', 'Reports', 'Consolidated') { [void](New-Item -ItemType Directory -Path "$tempOut\$sub") }
 $outTemps = @("$tempOut\Raw\page-00009.json.$hex.tmp", "$tempOut\Reports\DownloadState.json.$hex.tmp", "$tempOut\Consolidated\CopilotInteractions.json.$hex.tmp")
 foreach ($file in $outTemps) { [System.IO.File]::WriteAllText($file, $partial) }
 [System.IO.File]::WriteAllText("$tempOut\Reports\keep.tmp", 'keep')
 $err = Invoke-Export $tempOut -source $tempSrc
 Assert-True ($null -eq $err -and @($outTemps | Where-Object { Test-Path -LiteralPath $_ }).Count -eq 0) "reconstruction mode also removes abandoned temp files from the output folder ($err)"
 Assert-True ((Test-Path -LiteralPath $sourceTemp) -and [System.IO.File]::ReadAllText($sourceTemp) -ceq 'keep' -and (Test-Path "$tempOut\Reports\keep.tmp")) 'the read-only source folder and unrelated files are never touched'

 Write-Host 'Interrupted renames and in-use temp files (Windows file locks)'
 if ($IsWindows) {
  $lockedTarget = Join-Path $testRoot 'locked-target.json'
  Save-TextAtomic '{"v":1}' $lockedTarget
  $lock = [System.IO.FileStream]::new($lockedTarget, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
  $threw = $false
  try { try { Save-TextAtomic '{"v":2}' $lockedTarget } catch { $threw = $true } } finally { $lock.Dispose() }
  Assert-True ($threw -and [System.IO.File]::ReadAllText($lockedTarget) -ceq '{"v":1}' -and @(Get-ChildItem $testRoot -Filter 'locked-target.json.*.tmp').Count -eq 0) 'an interrupted replace keeps the previous file whole and removes its own temp file'

  $dir = New-Folder 'temp-consolidated-interrupted'
  Set-ThreePageResponses
  [void](Invoke-Export $dir)
  $consolidatedPath = "$dir\Consolidated\CopilotInteractions.json"
  $consolidatedHash = Get-FileHashText $consolidatedPath
  [System.IO.File]::WriteAllText("$dir\Reports\DownloadState.json", (@{ NextUrl = $url3; NextPage = 3; Completed = $false; UserId = $userId; TenantId = $tenantGuid } | ConvertTo-Json))
  $lock = [System.IO.FileStream]::new($consolidatedPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
  try { $err = Invoke-Export $dir } finally { $lock.Dispose() }
  Assert-True ($null -ne $err -and @(Get-ChildItem "$dir\Consolidated" -Filter '*.tmp').Count -eq 0 -and (Get-FileHashText $consolidatedPath) -eq $consolidatedHash) 'a consolidated write that cannot be completed fails cleanly, leaving the previous file intact and no temp file'

  $dir = New-Folder 'temp-in-use'
  Set-ThreePageResponses
  [void](Invoke-Export $dir -maxPages 1)
  $inUse = "$dir\Raw\page-00002.json.$hexB.tmp"
  $lock = [System.IO.FileStream]::new($inUse, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
  try { $err = Invoke-Export $dir } finally { $lock.Dispose() }
  Assert-True ($null -eq $err -and (Test-Path -LiteralPath $inUse) -and (Get-State $dir).Completed) "a temp file still open elsewhere is left in place and does not stop the export ($err)"
  $err = Invoke-Export (New-Folder 'temp-in-use-rerun') -maxPages 1
  Assert-True ($null -eq $err) 'later runs are unaffected'
 } else { Write-Host '  SKIP  file-lock checks need Windows' }
}
finally {
 Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
 foreach ($name in 'Connect-PnPOnline', 'Invoke-PnPGraphMethod', 'Read-Host', 'Get-PnPAccessToken') { Remove-Item "Function:\$name" -ErrorAction SilentlyContinue }
 Remove-Variable TestRequested, TestResponses, TestFailUrl, TestResumeAnswer, TestTenantGuid, TestJwtOverride -Scope Global -ErrorAction SilentlyContinue
}
if ($script:Failures -gt 0) { Write-Host "$script:Failures check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed.' -ForegroundColor Green

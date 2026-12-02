#Requires -Version 7.2
<#
.SYNOPSIS
 Export available Microsoft 365 Copilot interactions and reconstruct readable Markdown.
.DESCRIPTION
 Read-only Microsoft Graph export using certificate-based PnP.PowerShell authentication.
 Saves original paginated API responses, a consolidated JSON array, session Markdown,
 and CSV/JSON reports. Supports resuming interrupted page downloads.
 Reconstructed Markdown is a best-effort derivative, not a verified native chat transcript.
.PREREQUISITES
 PowerShell 7.2 or later, PnP.PowerShell, and an Entra app with the application permission
 AiEnterpriseInteraction.Read.All and administrator consent. Certificate (.pfx) must
 correspond to the public certificate uploaded to the app registration.
.EXAMPLE
 .\Export-CopilotKnowledge.ps1
.EXAMPLE
 .\Export-CopilotKnowledge.ps1 -SourceFolder 'D:\ExistingExport\Raw' -OutputRoot 'D:\Reconstruction'
.NOTES
 Exports can include confidential organizational and personal information.
 Keep raw data in an authorized location. No cross-tenant transfer is performed.
 The user must be given as an object ID (GUID). Pagination links are only followed when they are
 https links to an approved Microsoft Graph host (graph.microsoft.com, graph.microsoft.us, or
 dod-graph.microsoft.us) for this user's getAllEnterpriseInteractions endpoint, whether they come
 from a response, a saved page, or the resume state; anything else stops the export before a
 request is sent.
 -TenantId is only used to connect. The export is bound to the tenant ID read from the authenticated
 session's Graph token and to the user object ID; both are recorded in Reports\DownloadState.json and
 must match when resuming. An output folder from an earlier version without those GUIDs cannot be
 resumed: use a new -OutputRoot (existing pages can be rebuilt with -SourceFolder).
 With -SourceFolder, the script stops if the output folder already holds generated files (consolidated
 JSON, indexes, Markdown) unless -Force is given, which deletes only those generated files first.
 Markdown from earlier runs is always removed before new Markdown is written. Raw pages are never modified.
#>
[CmdletBinding()]
param(
 [string]$OutputRoot,
 [string]$TenantId,
 [string]$ClientId,
 [string]$SharePointUrl,
 [string]$CertificatePath,
 [string]$UserId,
 [string]$SourceFolder,
 [switch]$SkipMarkdown,
 [switch]$Force,
 [int]$MaxPages = 0
)
$ErrorActionPreference = 'Stop'
function Ask([string]$label, [string]$value) {
 if (-not [string]::IsNullOrWhiteSpace($value)) { return $value }
 $answer = Read-Host $label
 if ([string]::IsNullOrWhiteSpace($answer)) { throw "$label is required" }
 return $answer
}
function Save-Json($value, $path) {
 $json = ConvertTo-Json -InputObject $value -Depth 100
 Save-TextAtomic $json $path
}
function Save-TextAtomic([string]$text, [string]$path) {
 # Write to a temp file in the same folder, flush to disk, then replace the target, so an
 # interrupted write never leaves a truncated file under the final name. The temp name does not
 # end in .json, so it is never picked up by the page-*.json scans.
 $tempPath = "$path.$([guid]::NewGuid().ToString('N')).tmp"
 try {
  $stream = [System.IO.FileStream]::new($tempPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write)
  try {
   $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($text)
   $stream.Write($bytes, 0, $bytes.Length)
   $stream.Flush($true)
  } finally { $stream.Dispose() }
  [System.IO.File]::Move($tempPath, $path, $true)
 } catch {
  Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
  throw
 }
}
function ConvertTo-PlainText([System.Text.Json.JsonElement]$value) {
 # Display text of a scalar JSON value; $null for JSON null.
 switch ($value.ValueKind) {
  'String' { return $value.GetString() }
  'Null' { return $null }
  default { return $value.GetRawText() }
 }
}
function Write-ConsolidatedExport([System.IO.FileInfo[]]$pageFiles, [string]$consolidatedPath, [string]$indexCsvPath) {
 # Single streaming pass over the saved pages (one page in memory at a time). For each interaction record:
 #  - Duplicate IDs are detected: the first occurrence (page order, then position in page) is kept.
 #    A duplicate is 'Identical' when the SHA-256 of its original record text matches the kept record,
 #    otherwise 'Conflicting'. Records with no id cannot be matched, so they are never duplicates.
 #  - Kept records are appended to the consolidated JSON array using JsonElement.GetRawText(), not
 #    re-serialized, so their representation matches what Graph returned.
 #  - One InteractionIndex.csv row is streamed out.
 #  - The record's byte offset/length in the consolidated file is added to its session, so Markdown can
 #    later read one session's records at a time instead of keeping every record in memory.
 # Returns counts, the duplicate list, and the sessions (case-insensitive session IDs).
 $options = [System.Text.Json.JsonDocumentOptions]::new()
 $options.MaxDepth = 1024
 $utf8 = [System.Text.UTF8Encoding]::new($false)
 $openBytes = $utf8.GetBytes('[')
 $firstSeparator = $utf8.GetBytes("`n")
 $nextSeparator = $utf8.GetBytes(",`n")
 $firstById = [System.Collections.Generic.Dictionary[string, System.ValueTuple[string, int, string]]]::new([System.StringComparer]::Ordinal)
 $sessionByKey = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
 $sessions = [System.Collections.Generic.List[object]]::new()
 $duplicates = [System.Collections.Generic.List[object]]::new()
 $total = 0
 $kept = 0
 $missingId = 0
 $tempPath = "$consolidatedPath.$([guid]::NewGuid().ToString('N')).tmp"
 $stream = $null
 $csvPipeline = { Export-Csv -LiteralPath $indexCsvPath -NoTypeInformation -Encoding utf8 }.GetSteppablePipeline()
 $progressStep = [Math]::Max(1, [int][Math]::Floor($pageFiles.Count / 200))
 try {
  $csvPipeline.Begin($true)
  $stream = [System.IO.FileStream]::new($tempPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None, 65536)
  $stream.Write($openBytes, 0, $openBytes.Length)
  $position = [long]$openBytes.Length
  $pageNumber = 0
  foreach ($pageFile in $pageFiles) {
   $pageNumber++
   if ($pageNumber % $progressStep -eq 0 -or $pageNumber -eq $pageFiles.Count) {
    Write-Progress -Activity 'Reading pages' -Status "$pageNumber / $($pageFiles.Count) pages, $kept records kept" -PercentComplete (100 * $pageNumber / $pageFiles.Count)
   }
   $document = [System.Text.Json.JsonDocument]::Parse([System.IO.File]::ReadAllText($pageFile.FullName), $options)
   try {
    if ($document.RootElement.ValueKind -ne 'Object') { continue }
    foreach ($property in $document.RootElement.EnumerateObject()) {
     if ($property.Name -cne 'value' -or $property.Value.ValueKind -ne 'Array') { continue }
     $index = -1
     foreach ($element in $property.Value.EnumerateArray()) {
      $index++
      if ($element.ValueKind -eq 'Null') { continue }
      $total++
      $id = $null; $sessionId = $null; $created = $null; $type = $null; $appClass = $null; $sessionIsExplicitNull = $false
      if ($element.ValueKind -eq 'Object') {
       foreach ($field in $element.EnumerateObject()) {
        switch -CaseSensitive ($field.Name) {
         'id' { if ($null -eq $id) { $id = ConvertTo-PlainText $field.Value } }
         'sessionId' {
          if ($null -eq $sessionId) { $sessionId = ConvertTo-PlainText $field.Value }
          if ($field.Value.ValueKind -eq 'Null') { $sessionIsExplicitNull = $true }
         }
         'createdDateTime' { if ($null -eq $created) { $created = ConvertTo-PlainText $field.Value } }
         'interactionType' { if ($null -eq $type) { $type = ConvertTo-PlainText $field.Value } }
         'appClass' { if ($null -eq $appClass) { $appClass = ConvertTo-PlainText $field.Value } }
        }
       }
      }
      $rawBytes = $utf8.GetBytes($element.GetRawText())
      if ([string]::IsNullOrEmpty($id)) { $missingId++ }
      else {
       $hash = [Convert]::ToBase64String([System.Security.Cryptography.SHA256]::HashData($rawBytes))
       if ($firstById.ContainsKey($id)) {
        $original = $firstById[$id]
        $duplicates.Add([pscustomobject]@{
          Id = $id
          Status = $(if ($original.Item3 -ceq $hash) { 'Identical' } else { 'Conflicting' })
          KeptPage = $original.Item1
          KeptRecordOnPage = $original.Item2 + 1
          DuplicatePage = $pageFile.Name
          DuplicateRecordOnPage = $index + 1
         })
        continue
       }
       $firstById[$id] = [System.ValueTuple[string, int, string]]::new($pageFile.Name, $index, $hash)
      }
      $separator = if ($kept -eq 0) { $firstSeparator } else { $nextSeparator }
      $stream.Write($separator, 0, $separator.Length)
      $position += $separator.Length
      $stream.Write($rawBytes, 0, $rawBytes.Length)
      $sessionKey = if ($null -eq $sessionId) { "`0null" } else { $sessionId }
      $session = $null
      if (-not $sessionByKey.TryGetValue($sessionKey, [ref]$session)) {
       $session = [pscustomobject]@{ Name = [string]$sessionId; IsNull = ($null -eq $sessionId); HasExplicitNull = $false; Offsets = [System.Collections.Generic.List[long]]::new(); Lengths = [System.Collections.Generic.List[int]]::new() }
       $sessionByKey[$sessionKey] = $session
       $sessions.Add($session)
      }
      if ($sessionIsExplicitNull) { $session.HasExplicitNull = $true }
      $session.Offsets.Add($position)
      $session.Lengths.Add($rawBytes.Length)
      $position += $rawBytes.Length
      $kept++
      $null = $csvPipeline.Process([pscustomobject]@{ Id = $id; SessionId = $sessionId; Date = $created; Type = $type; AppClass = $appClass })
     }
    }
   } finally { $document.Dispose() }
  }
  $closeBytes = $utf8.GetBytes($(if ($kept -eq 0) { ']' } else { "`n]" }))
  $stream.Write($closeBytes, 0, $closeBytes.Length)
  $stream.Flush($true)
  $stream.Dispose()
  $stream = $null
  $csvPipeline.End()
  [System.IO.File]::Move($tempPath, $consolidatedPath, $true)
  Write-Progress -Activity 'Reading pages' -Completed
 } catch {
  if ($stream) { $stream.Dispose() }
  Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
  throw
 } finally { $csvPipeline.Dispose() }
 # Group-Object (used by the previous version) merges records whose sessionId is null or missing into
 # one group and returns groups sorted by session ID: that group first if any record has an explicit
 # null, last if the property is only missing. Keep that order so ConversationIndex.csv rows match.
 $orderedSessions = @($sessions | Sort-Object @{ Expression = { if ($_.IsNull) { if ($_.HasExplicitNull) { 0 } else { 2 } } else { 1 } } }, Name)
 return [pscustomobject]@{ TotalRecords = $total; Records = $kept; UniqueIds = $firstById.Count; MissingIdRecords = $missingId; Duplicates = $duplicates; Sessions = $orderedSessions }
}
function Read-SessionRecords([System.IO.FileStream]$store, $session) {
 # Reads one session's records back from the consolidated file by byte offset and parses them,
 # so only that session's records are in memory. Returns them in consolidated (page) order.
 $builder = [System.Text.StringBuilder]::new()
 [void]$builder.Append('[')
 for ($i = 0; $i -lt $session.Offsets.Count; $i++) {
  if ($i -gt 0) { [void]$builder.Append(',') }
  $buffer = [byte[]]::new($session.Lengths[$i])
  [void]$store.Seek($session.Offsets[$i], [System.IO.SeekOrigin]::Begin)
  $read = 0
  while ($read -lt $buffer.Length) {
   $n = $store.Read($buffer, $read, $buffer.Length - $read)
   if ($n -le 0) { throw 'Unexpected end of CopilotInteractions.json while reading a session.' }
   $read += $n
  }
  [void]$builder.Append([System.Text.Encoding]::UTF8.GetString($buffer))
 }
 [void]$builder.Append(']')
 return @($builder.ToString() | ConvertFrom-Json)
}
function Get-FirstPageUrl([string]$userId) {
 "v1.0/copilot/users/$userId/interactionHistory/getAllEnterpriseInteractions?`$top=100"
}
function Confirm-GraphPageUrl([string]$url, [string]$userId, [string]$source) {
 # Throws unless $url is this export's first-page request or an absolute https continuation link
 # on an approved Microsoft Graph host (Global, US Government L4, US Government L5/DoD) for exactly
 # this user's getAllEnterpriseInteractions endpoint. Invoke-PnPGraphMethod sends its bearer token to
 # any https URL it is given, so every link from a live response, a saved page, or the resume state
 # must pass this check before a request is made. The path is matched literally (no dot segments, no
 # percent-encoding); the query is only checked for whitespace/control characters, '#', and '\' and is
 # otherwise left untouched because continuation tokens are opaque. The URL is never put in error
 # messages, because the token may be sensitive.
 if ($url -ceq (Get-FirstPageUrl $userId)) { return }
 $allowedHosts = @('graph.microsoft.com', 'graph.microsoft.us', 'dod-graph.microsoft.us')
 $problem = $null
 if ([string]::IsNullOrWhiteSpace($url)) { $problem = 'the link is empty' }
 elseif ($url.Length -gt 16384) { $problem = 'the link is too long' }
 elseif ($url -notmatch '^https://') { $problem = 'the scheme must be https' }
 else {
  $authority = ($url.Substring(8) -split '[/?#\\]', 2)[0]
  if ($authority.Contains('@')) { $problem = 'user information in the link is not allowed' }
  elseif ($authority.Contains(':')) { $problem = 'a port in the link is not allowed' }
  elseif ($allowedHosts -notcontains $authority.ToLowerInvariant()) { $problem = 'the host is not an approved Microsoft Graph host' }
  else {
   $pattern = '^https://[^/?#@:\\\s]+/v1\.0/copilot/users(?:/|\(\x27)' + [regex]::Escape($userId) + '(?:\x27\))?/interactionHistory/getAllEnterpriseInteractions(?:\(\))?(?:\?[^\s#\\\x00-\x1F\x7F]*)?\z'
   $parsed = $null
   if (-not [regex]::IsMatch($url, $pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) { $problem = 'the path is not the getAllEnterpriseInteractions endpoint for the selected user, or the link is malformed' }
   elseif (-not [uri]::TryCreate($url, [System.UriKind]::Absolute, [ref]$parsed) -or $parsed.Scheme -ne 'https' -or $parsed.UserInfo -or -not $parsed.IsDefaultPort -or $allowedHosts -notcontains $parsed.Host) { $problem = 'the link is not a valid https URL' }
  }
 }
 if ($problem) { throw "Refusing to use a Microsoft Graph pagination link ($source): $problem. No request was sent and saved pages are unchanged." }
}
function Remove-AbandonedTempFiles([string]$rawDir, [string]$reportsDir, [string]$consolidatedDir) {
 # A killed or crashed run can leave the temporary file of an atomic write behind. Those files are named
 # "<final name>.<32 hex digits>.tmp" and are created only for the files below, each in its own folder
 # (see Save-TextAtomic and Write-ConsolidatedExport). Only exact matches are removed; every other file,
 # including other .tmp files and directories, is left alone. A file another process still has open
 # cannot be deleted and is reported, not treated as an error. Run only one export per folder at a time.
 $targets = @(
  @{ Dir = $rawDir; Pattern = '^page-\d{5}\.json\.[0-9a-f]{32}\.tmp$' }
  @{ Dir = $reportsDir; Pattern = '^(DownloadState|ExportSummary)\.json\.[0-9a-f]{32}\.tmp$' }
  @{ Dir = $consolidatedDir; Pattern = '^CopilotInteractions\.json\.[0-9a-f]{32}\.tmp$' }
 )
 $removed = 0
 foreach ($target in $targets) {
  if (-not (Test-Path -LiteralPath $target.Dir -PathType Container)) { continue }
  foreach ($file in @(Get-ChildItem -LiteralPath $target.Dir -Filter '*.tmp' -File)) {
   if ($file.Name -cnotmatch $target.Pattern) { continue }
   try { Remove-Item -LiteralPath $file.FullName -Force -ErrorAction Stop; $removed++ }
   catch { Write-Warning "Could not remove abandoned temporary file '$($file.Name)': $($_.Exception.Message)" }
  }
 }
 return $removed
}
function Get-AuthenticatedTenantId {
 # The Graph token that PnP sends with every request names the tenant it was issued for in its 'tid'
 # claim; that, not the typed -TenantId (which may be a domain name or a typo), is the identity this
 # export is bound to. The token is decoded locally and never logged, stored, or put in messages.
 $claims = $null
 try {
  $token = Get-PnPAccessToken
  if ($token -isnot [string]) { throw 'unexpected token type' }
  $parts = $token.Split('.')
  if ($parts.Count -ne 3) { throw 'unexpected token format' }
  $payload = $parts[1].Replace('-', '+').Replace('_', '/')
  $payload = $payload.PadRight($payload.Length + (4 - $payload.Length % 4) % 4, '=')
  $claims = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payload)) | ConvertFrom-Json -ErrorAction Stop
 } catch { throw 'Could not read the tenant ID from the authenticated Microsoft Graph token, so this export cannot be bound to a tenant.' } finally { $token = $null }
 if ($claims.tid -isnot [string] -or $claims.tid -notmatch '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$') { throw 'The authenticated Microsoft Graph token does not contain a valid tenant ID, so this export cannot be bound to a tenant.' }
 return ([guid]$claims.tid).ToString()
}
function Get-ConversationOutputFiles([string]$reportsDir, [string]$conversationsDir) {
 # Markdown files named by this script (<date>_<16 hex>.md) and ConversationIndex.csv. Other files are never listed.
 $files = @(Get-ChildItem -LiteralPath $conversationsDir -Filter '*.md' -File | Where-Object { $_.Name -cmatch '^(\d{4}-\d{2}-\d{2}|unknown-date)_[0-9a-f]{16}\.md$' } | ForEach-Object FullName)
 $index = Join-Path $reportsDir 'ConversationIndex.csv'
 if (Test-Path -LiteralPath $index -PathType Leaf) { $files += $index }
 return $files
}
function Get-DerivedOutputFiles([string]$reportsDir, [string]$consolidatedDir, [string]$conversationsDir) {
 # Every file this script generates from raw pages, so they can be refused or replaced as a set.
 $files = @(Get-ConversationOutputFiles $reportsDir $conversationsDir)
 foreach ($path in @((Join-Path $consolidatedDir 'CopilotInteractions.json'), (Join-Path $reportsDir 'InteractionIndex.csv'), (Join-Path $reportsDir 'DuplicateInteractions.csv'), (Join-Path $reportsDir 'ExportSummary.json'))) {
  if (Test-Path -LiteralPath $path -PathType Leaf) { $files += $path }
 }
 return $files
}
function Save-DownloadState([string]$path, $nextUrl, [int]$nextPage, [string]$tenantId, [string]$userId) {
 Save-Json ([ordered]@{ NextUrl=$nextUrl; NextPage=$nextPage; Completed=([string]::IsNullOrWhiteSpace($nextUrl)); UserId=$userId; TenantId=$tenantId }) $path
}
function Test-SavedPages([string]$rawFolder) {
 # Validates the pages already on disk before an export is resumed: names must be page-NNNNN.json
 # numbered contiguously from 1, each file must be complete JSON with a 'value' array, and every
 # page except the last must carry an @odata.nextLink. Returns the page count and each page's nextLink.
 $options = [System.Text.Json.JsonDocumentOptions]::new()
 $options.MaxDepth = 1024
 $files = @(Get-ChildItem -LiteralPath $rawFolder -Filter 'page-*.json' -File | Sort-Object Name)
 $nextLinks = [System.Collections.Generic.List[string]]::new()
 foreach ($file in $files) {
  $number = if ($file.Name -cmatch '^page-(\d{5})\.json$') { [int]$Matches[1] } else { -1 }
  if ($number -ne $nextLinks.Count + 1) {
   throw "Unexpected or missing page before '$($file.Name)'. Pages must be numbered contiguously from page-00001.json."
  }
  $hasValue = $false
  $nextLink = $null
  try {
   $document = [System.Text.Json.JsonDocument]::Parse([System.IO.File]::ReadAllText($file.FullName), $options)
   try {
    if ($document.RootElement.ValueKind -ne 'Object') { throw 'Not a JSON object.' }
    foreach ($property in $document.RootElement.EnumerateObject()) {
     if ($property.Name -ceq 'value' -and $property.Value.ValueKind -eq 'Array') { $hasValue = $true }
     elseif ($property.Name -ceq '@odata.nextLink' -and $property.Value.ValueKind -eq 'String') { $nextLink = $property.Value.GetString() }
    }
   } finally { $document.Dispose() }
  } catch { throw "Saved page '$($file.Name)' is not a complete Graph response ($($_.Exception.Message)). Remove it and its later pages, or start a new output folder." }
  if (-not $hasValue) { throw "Saved page '$($file.Name)' has no 'value' array." }
  $nextLinks.Add($nextLink)
 }
 for ($i = 0; $i -lt $nextLinks.Count - 1; $i++) {
  if ([string]::IsNullOrWhiteSpace($nextLinks[$i])) { throw "Saved page $($i + 1) has no nextLink but later pages exist; the saved pages are inconsistent." }
 }
 return [pscustomobject]@{ PageCount = $files.Count; NextLinks = $nextLinks }
}
function Extract-CardText($node) {
 if ($null -eq $node) { return @() }
 $out = [System.Collections.Generic.List[string]]::new()
 if ($node -is [string]) { return @($node) }
 if ($node -is [array]) {
  foreach ($child in $node) { foreach ($s in @(Extract-CardText $child)) { if ($s) { $out.Add($s) } } }
  return @($out.ToArray())
 }
 if ($node -is [pscustomobject]) {
  # Standard Adaptive Card text nodes, including RichTextBlock/TextRun.
  if ($node.type -in @('TextBlock','TextRun') -and $node.text) { $out.Add([string]$node.text) }
  foreach ($field in @('body','items','columns','inlines','facts')) {
   if ($node.PSObject.Properties.Name -contains $field) {
    foreach ($s in @(Extract-CardText $node.$field)) { if ($s) { $out.Add($s) } }
   }
  }
  # Some Copilot cards carry JSON serialized into a text field.
  if ($node.type -eq 'RichTextBlock' -and $node.text) {
   $text = [string]$node.text
   try {
    $inner = $text | ConvertFrom-Json -ErrorAction Stop
    if ($inner.finalResponse) { $out.Add([string]$inner.finalResponse) }
    elseif ($inner.body.messageHeader.text) { $out.Add([string]$inner.body.messageHeader.text) }
   } catch { if ($text -notmatch '^\s*\{') { $out.Add($text) } }
  }
 }
 return @($out.ToArray())
}
function Get-Readable($record) {
 $body = [string]$record.body.content
 $pieces = [System.Collections.Generic.List[string]]::new()
 if ($body -and $body -notmatch '^\s*<attachment\s+id=') {
  if ($body -notmatch '^\s*(Searching\.\.\.|Just a sec|Coding and executing|Getting things ready)\s*$') {
   if ($body.TrimStart().StartsWith('{')) {
    try {
     $obj = $body | ConvertFrom-Json -ErrorAction Stop
     if ($obj.finalResponse) { $pieces.Add([string]$obj.finalResponse) }
     elseif ($obj.text) { $pieces.Add([string]$obj.text) }
     else { $pieces.Add('[Structured response; see original JSON]') }
    } catch { $pieces.Add($body) }
   } else { $pieces.Add($body) }
  }
 }
 foreach ($attachment in @($record.attachments)) {
  if ($null -eq $attachment -or -not $attachment.content) { continue }
  if ($attachment.contentType -eq 'application/vnd.microsoft.card.adaptive') {
   try {
    $card = $attachment.content | ConvertFrom-Json -ErrorAction Stop
    foreach ($s in @(Extract-CardText $card)) {
     if (-not [string]::IsNullOrWhiteSpace($s) -and -not $pieces.Contains($s)) { $pieces.Add($s) }
    }
   } catch { $pieces.Add('[Unreadable Adaptive Card; see original JSON]') }
  } else { $pieces.Add("[Attachment: $($attachment.contentType); see original JSON]") }
 }
 return (($pieces | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join "`n`n").Trim()
}

if (-not $OutputRoot) { $OutputRoot = Ask 'Export destination folder' '' }
$OutputRoot = [System.IO.Path]::GetFullPath($OutputRoot)
$raw = Join-Path $OutputRoot 'Raw'
$reports = Join-Path $OutputRoot 'Reports'
$consolidated = Join-Path $OutputRoot 'Consolidated'
$conversationDir = Join-Path $OutputRoot 'Conversations'
foreach ($dir in @($raw,$reports,$consolidated,$conversationDir)) { [void](New-Item -ItemType Directory -Force -Path $dir) }
if ($Force -and -not $SourceFolder) { throw '-Force can only be used together with -SourceFolder.' }
# Clean up before any mode reads or writes the output folder. $raw is still this export's own Raw folder
# here; a -SourceFolder is read-only input and is never cleaned.
$abandonedTempFiles = Remove-AbandonedTempFiles $raw $reports $consolidated
if ($abandonedTempFiles -gt 0) { Write-Host "Removed $abandonedTempFiles abandoned temporary file(s) left by an interrupted earlier run." }

if ($SourceFolder) {
 if (-not (Test-Path -LiteralPath $SourceFolder)) { throw "Source folder not found: $SourceFolder" }
 if (-not (Get-ChildItem -LiteralPath $SourceFolder -Filter 'page-*.json' -File | Select-Object -First 1)) { throw 'No raw page JSON files found in the source folder.' }
 # Reconstruction has no identity to check against, so never write next to output from an earlier run
 # unless the user explicitly asks to replace it. Raw pages are never touched.
 $existingOutputs = @(Get-DerivedOutputFiles $reports $consolidated $conversationDir)
 if ($existingOutputs.Count -gt 0) {
  if (-not $Force) { throw "The output folder already contains $($existingOutputs.Count) generated file(s) from an earlier run (consolidated JSON, indexes, or Markdown). Writing here could mix them with output from a different export. Use a new -OutputRoot, or add -Force to delete those generated files and rebuild them. Raw pages are never modified." }
  $existingOutputs | Remove-Item -Force
  Write-Host "Removed $($existingOutputs.Count) previously generated file(s) (-Force)."
 }
 $raw = $SourceFolder
 Write-Host 'Reconstructing from existing raw pages; no Graph calls.'
} else {
 if (-not (Get-Command Connect-PnPOnline -ErrorAction SilentlyContinue)) { throw 'Install PnP.PowerShell first.' }
 if (-not (Get-Command Invoke-PnPGraphMethod).Parameters.ContainsKey('Raw')) { throw 'Update PnP.PowerShell: Invoke-PnPGraphMethod must support -Raw to preserve the original Graph JSON.' }
 $TenantId = Ask 'Tenant ID or tenant domain' $TenantId
 $ClientId = Ask 'Application (client) ID' $ClientId
 $SharePointUrl = Ask 'SharePoint site URL for PnP connection' $SharePointUrl
 $CertificatePath = Ask 'Certificate PFX path' $CertificatePath
 $UserId = Ask 'User object ID to export' $UserId
 # The user ID becomes part of the request path and of every link validation, so accept only a GUID.
 if ($UserId -notmatch '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$') { throw 'The user ID must be the user''s object ID (a GUID), for example 00000000-0000-0000-0000-000000000000.' }
 $UserId = ([guid]$UserId).ToString()
 $password = Read-Host 'Certificate password' -AsSecureString
 Connect-PnPOnline -Url $SharePointUrl -Tenant $TenantId -ClientId $ClientId -CertificatePath $CertificatePath -CertificatePassword $password
 $password = $null
 # -TenantId is only used to connect; the export is bound to the tenant the session actually authenticated to.
 $tenantGuid = Get-AuthenticatedTenantId
 if ($TenantId -match '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$' -and [guid]$TenantId -ne [guid]$tenantGuid) { throw "The session authenticated to tenant $tenantGuid, which does not match -TenantId $TenantId." }
 $endpoint = Get-FirstPageUrl $UserId
 $stateFile = Join-Path $reports 'DownloadState.json'
 $state = $null
 if (Test-Path -LiteralPath $stateFile) {
  try { $state = Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json -ErrorAction Stop }
  catch { throw "DownloadState.json is unreadable ($($_.Exception.Message)). Use a new output folder." }
  # One export folder holds one user's data from one tenant; refuse to mix exports. Both identities must
  # be recorded as GUIDs, so a state written by an earlier version (no tenant, or a typed domain name) is rejected.
  $guidPattern = '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$'
  if ($state.TenantId -isnot [string] -or $state.TenantId -notmatch $guidPattern -or $state.UserId -isnot [string] -or $state.UserId -notmatch $guidPattern) {
   throw "DownloadState.json in this output folder does not record a verified tenant ID and user object ID (it was created by an earlier version of this script), so it cannot be checked against this session. Use a new -OutputRoot. To rebuild readable output from the pages already saved here, run: -SourceFolder '$raw' -OutputRoot '<new folder>'."
  }
  if ([guid]$state.UserId -ne [guid]$UserId) { throw 'This output folder belongs to a different user. Use a new output folder.' }
  if ([guid]$state.TenantId -ne [guid]$tenantGuid) { throw 'This output folder belongs to a different tenant than the one this session authenticated to. Use a new output folder.' }
 }
 if ($state -and -not $state.Completed -and $state.NextUrl) {
  $resume = Read-Host "Resume previous download at page $($state.NextPage)? (Y/N)"
  if ($resume -match '^[Yy]') {
   $saved = Test-SavedPages $raw
   # Saved pages and the state file live in the export folder, so treat their links as untrusted input.
   for ($i = 0; $i -lt $saved.NextLinks.Count; $i++) {
    if ($saved.NextLinks[$i]) { Confirm-GraphPageUrl $saved.NextLinks[$i] $UserId "nextLink in saved page $($i + 1)" }
   }
   Confirm-GraphPageUrl $state.NextUrl $UserId 'resume state'
   $statePage = [int]$state.NextPage
   $lastPage = $saved.PageCount
   if ($lastPage -eq 0) {
    if ($statePage -ne 1) { throw "The state expects page $statePage but no pages are saved. Use a new output folder." }
   } elseif ($statePage -eq $lastPage + 1) {
    if ($state.NextUrl -cne $saved.NextLinks[$lastPage - 1]) { throw 'The saved resume link does not match the last saved page. Use a new output folder.' }
    $endpoint = $state.NextUrl
    $pageNumber = $statePage
   } elseif ($statePage -eq $lastPage) {
    # The page was saved but the process stopped before the state was updated: continue from the
    # saved page's own nextLink instead of downloading (and replacing) that page again.
    if ($lastPage -gt 1 -and $state.NextUrl -cne $saved.NextLinks[$lastPage - 2]) { throw 'The saved resume link does not match the saved pages. Use a new output folder.' }
    Write-Host "Page $lastPage was saved before the resume state was updated; continuing after it."
    $endpoint = $saved.NextLinks[$lastPage - 1]
    $pageNumber = $lastPage + 1
   } else { throw "The state expects page $statePage but $lastPage pages are saved. Use a new output folder." }
  }
 }
 if (-not $pageNumber) {
  $existing = @(Get-ChildItem -LiteralPath $raw -Filter 'page-*.json' -File)
  if ($existing.Count -gt 0) { throw 'Raw folder already contains pages. Use a new output folder or resume an interrupted export.' }
  $pageNumber = 1
 }
 # Record where this run starts before any request, so an interruption during any page is resumable.
 Save-DownloadState $stateFile $endpoint $pageNumber $tenantGuid $UserId
 $downloaded = 0
 while ($endpoint) {
  if ($MaxPages -gt 0 -and $downloaded -ge $MaxPages) { break }
  $pagePath = Join-Path $raw ('page-{0:D5}.json' -f $pageNumber)
  if (Test-Path -LiteralPath $pagePath) { throw "Refusing to overwrite existing raw page: $pagePath" }
  Confirm-GraphPageUrl $endpoint $UserId "request for page $pageNumber"
  $responseText = Invoke-PnPGraphMethod -Url $endpoint -Method Get -Raw
  if ($responseText -isnot [string] -or [string]::IsNullOrWhiteSpace($responseText)) { throw "Graph did not return a JSON text response for page $pageNumber." }
  # This parsed copy is used only for paging and counts; the original text is what gets saved.
  $response = $responseText | ConvertFrom-Json -ErrorAction Stop
  if ($response -isnot [pscustomobject] -or $response.PSObject.Properties.Name -notcontains 'value') { throw "Page $pageNumber is not a Graph collection response (no 'value' property)." }
  Save-TextAtomic $responseText $pagePath
  $next = $response.'@odata.nextLink'
  $downloaded++
  Write-Host "Saved page $pageNumber ($(@($response.value).Count) records)"
  # The page is already saved as evidence; refuse to follow or record a link that fails validation.
  if ($next) { Confirm-GraphPageUrl $next $UserId "nextLink returned with page $pageNumber" }
  $pageNumber++
  Save-DownloadState $stateFile $next $pageNumber $tenantGuid $UserId
  $endpoint = $next
 }
 if ($endpoint) { Write-Warning 'Export stopped before pagination was exhausted. Run again and choose Resume.' }
}

$pages = @(Get-ChildItem -LiteralPath $raw -Filter 'page-*.json' -File | Sort-Object Name)
if ($pages.Count -eq 0) { throw 'No raw page JSON files found.' }
# Duplicate interaction IDs stay in the untouched raw pages but are excluded from the consolidated
# JSON, indexes, and Markdown so no interaction appears twice in derived output.
$consolidatedFile = Join-Path $consolidated 'CopilotInteractions.json'
$export = Write-ConsolidatedExport $pages $consolidatedFile (Join-Path $reports 'InteractionIndex.csv')
$duplicateReport = Join-Path $reports 'DuplicateInteractions.csv'
$conflicting = @($export.Duplicates | Where-Object Status -eq 'Conflicting').Count
if ($export.Duplicates.Count -gt 0) {
 $export.Duplicates | Export-Csv -LiteralPath $duplicateReport -NoTypeInformation -Encoding utf8
 Write-Warning "$($export.Duplicates.Count) duplicate interaction records ($conflicting with differing content) were excluded from derived output; raw pages are unchanged. See Reports\DuplicateInteractions.csv."
} elseif (Test-Path -LiteralPath $duplicateReport) {
 Remove-Item -LiteralPath $duplicateReport -Force
}
Write-Host "Loaded $($export.Records) interaction records across $($pages.Count) pages."

# Markdown and ConversationIndex.csv from any earlier run must not remain next to this run's output: a
# session's file name includes its first record's date, so a changed session would leave an old file behind.
$staleConversationFiles = @(Get-ConversationOutputFiles $reports $conversationDir)
if ($staleConversationFiles.Count -gt 0) { $staleConversationFiles | Remove-Item -Force }

$sessionIndex = [System.Collections.Generic.List[object]]::new()
if (-not $SkipMarkdown) {
 $groups = $export.Sessions
 $count = 0
 $sessionProgressStep = [Math]::Max(1, [int][Math]::Floor($groups.Count / 200))
 # Records are read back from the consolidated file one session at a time to keep memory flat.
 $store = [System.IO.FileStream]::new($consolidatedFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
 try {
 foreach ($group in $groups) {
  $count++
  if ($count % $sessionProgressStep -eq 0 -or $count -eq $groups.Count) {
   Write-Progress -Activity 'Reconstructing sessions' -Status "$count / $($groups.Count)" -PercentComplete (100*$count/$groups.Count)
  }
  $ordered = @(Read-SessionRecords $store $group | Sort-Object createdDateTime,id)
  $date = [string]$ordered[0].createdDateTime
  try { $date = ([datetimeoffset]$ordered[0].createdDateTime).ToString('yyyy-MM-dd') } catch { $date = 'unknown-date' }
  $sha = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($group.Name))
  $hash = ([Convert]::ToHexString($sha)).Substring(0,16).ToLowerInvariant()
  $fileName = "${date}_${hash}.md"
  $lines = [System.Collections.Generic.List[string]]::new()
  $lines.Add("# Reconstructed Copilot session")
  $lines.Add('')
  $lines.Add("- Session ID: ``$($group.Name)``")
  $lines.Add("- Graph records: $($ordered.Count)")
  $lines.Add('- Status: Graph-derived reconstruction; completeness not independently verified')
  $lines.Add('')
  $rendered = 0
  foreach ($r in $ordered) {
   if ($r.interactionType -notin @('userPrompt','aiResponse')) { continue }
   $text = Get-Readable $r
   if (-not $text) { continue }
   $role = if ($r.interactionType -eq 'userPrompt') { 'User' } else { 'Copilot' }
   $lines.Add("## $role")
   $lines.Add('')
   $lines.Add("- Time: $($r.createdDateTime)")
   $lines.Add("- Interaction ID: ``$($r.id)``")
   $lines.Add("- Application: $($r.appClass)")
   $lines.Add('')
   $lines.Add($text)
   $lines.Add('')
   $rendered++
  }
  $lines.Add("_Rendered messages: $rendered of $($ordered.Count) Graph records. Other records remain in raw JSON._")
  [System.IO.File]::WriteAllLines((Join-Path $conversationDir $fileName), $lines, [System.Text.UTF8Encoding]::new($false))
  $sessionIndex.Add([pscustomobject]@{ SessionId=$group.Name; FileName=$fileName; Records=$ordered.Count; RenderedMessages=$rendered; FirstDate=$ordered[0].createdDateTime; LastDate=$ordered[-1].createdDateTime })
 }
 } finally { $store.Dispose() }
 Write-Progress -Activity 'Reconstructing sessions' -Completed
 $sessionIndex | Export-Csv -LiteralPath (Join-Path $reports 'ConversationIndex.csv') -NoTypeInformation -Encoding utf8
}
$summary = [ordered]@{ Pages=$pages.Count; Records=$export.Records; UniqueInteractionIds=$export.UniqueIds; DuplicateIds=$export.Duplicates.Count; Sessions=$export.Sessions.Count; MarkdownSessions=$sessionIndex.Count; SourceFolder=$raw; GeneratedUTC=[datetime]::UtcNow.ToString('o'); RecordsInRawPages=$export.TotalRecords; ConflictingDuplicateIds=$conflicting; RecordsWithoutId=$export.MissingIdRecords }
Save-Json $summary (Join-Path $reports 'ExportSummary.json')
@'
# Copilot interaction export

Created by Export-CopilotKnowledge.ps1, which requires PowerShell 7.2 or later.

Raw/ contains the original paginated Graph responses as saved by this script.
Consolidated/ contains a convenience array of interaction records.
Conversations/ contains best-effort readable Markdown reconstructed by session.
Reports/ contains indexes, counts, download state, and DuplicateInteractions.csv when present.

Interaction IDs that appear more than once across the raw pages are kept in Raw/ but excluded
after their first occurrence from Consolidated/ and Conversations/; see DuplicateInteractions.csv.

Session IDs can span unrelated topics. Adaptive Cards and embedded application payloads
may not be fully represented in Markdown. Preserve Raw/ as the authoritative evidence.
No native Copilot chat history is restored by this export.
Review all material for confidential information before sharing or transferring.
'@ | Set-Content -LiteralPath (Join-Path $OutputRoot 'README.md') -Encoding utf8
$summary | Format-List
Write-Host "Export saved to: $OutputRoot" -ForegroundColor Green




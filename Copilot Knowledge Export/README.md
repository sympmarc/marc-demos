# Copilot Knowledge Export

Export available Microsoft 365 Copilot interactions through Microsoft Graph and reconstruct readable Markdown session files with one PowerShell script.

This project accompanies [The AI Knowledge Portability Problem](https://sympmarc.com/2026/11/29/the-ai-knowledge-portability-problem-introduction/). It helps preserve conversation evidence for searching, archiving, and reuse. **It does not guarantee complete historical conversation coverage or recreate native Copilot chats elsewhere.**

## What it does

`Export-CopilotKnowledge.ps1`:

1. Prompts for tenant, application, certificate, user object ID, and destination.
2. Connects through PnP.PowerShell using certificate-based application authentication.
3. Downloads available interactions with pagination and resumable state.
4. Saves original Graph JSON pages without parsing and reserializing them.
5. Consolidates records and reports duplicate interaction IDs.
6. Reconstructs readable Markdown sessions, including supported Adaptive Card text.
7. Produces CSV indexes and export reports.

It can also reconstruct previously downloaded raw pages without calling Graph.

## Output

```text
Copilot Export/
├── Raw/
│   ├── page-00001.json
│   └── ...
├── Consolidated/
│   └── CopilotInteractions.json
├── Conversations/
│   └── 2024-01-19_xxxxxxxxxxxxxxxx.md
├── Reports/
│   ├── InteractionIndex.csv
│   ├── ConversationIndex.csv
│   ├── ExportSummary.json
│   ├── DownloadState.json
│   └── DuplicateInteractions.csv
└── README.md
```

`DownloadState.json` applies to live exports. `DuplicateInteractions.csv` appears when duplicates are found. Raw pages are the source evidence; consolidated JSON and Markdown are derivatives.

## Prerequisites

- PowerShell **7.2+** and [PnP.PowerShell](https://pnp.github.io/powershell/)
- An eligible Microsoft 365 tenant and authorization to export the selected user's interactions
- A single-tenant Microsoft Entra app registration
- Microsoft Graph **application** permission `AiEnterpriseInteraction.Read.All`, with administrator consent
- A certificate credential registered on the app

> **Security:** This application permission can read Copilot interactions across the organization, even though the script requests one user's history. Use a dedicated, tightly controlled app. Never publish its private key or the exported conversations.

## Setup

### 1. Install PnP.PowerShell

```powershell
Install-Module PnP.PowerShell -Scope CurrentUser
```

### 2. Register the application

In the [Microsoft Entra admin center](https://entra.microsoft.com/):

1. Open **Entra ID → App registrations → New registration**.
2. Select **Accounts in this organizational directory only**.
3. Under **API permissions**, add Microsoft Graph → **Application permissions** → `AiEnterpriseInteraction.Read.All`.
4. Grant administrator consent.
5. Record the **Application (client) ID** and **Directory (tenant) ID**.

See [getAllEnterpriseInteractions](https://learn.microsoft.com/en-us/microsoft-365/copilot/extensibility/api/ai-services/interaction-export/aiinteractionhistory-getallenterpriseinteractions).

### 3. Configure a certificate

```powershell
$CertPassword = Read-Host 'Certificate password' -AsSecureString

New-PnPAzureCertificate `
    -CommonName 'Copilot Interaction Export' `
    -OutPfx "$HOME/CopilotInteractionExport.pfx" `
    -OutCert "$HOME/CopilotInteractionExport.cer" `
    -CertificatePassword $CertPassword `
    -ValidYears 1 | Out-Null
```

Upload **only the `.cer`** under **App registrations → Your app → Certificates & secrets**. Keep the password-protected `.pfx` private and outside Git repositories.

## Usage

### Export from Graph

```powershell
./Export-CopilotKnowledge.ps1
```

The script prompts for the tenant, app ID, SharePoint URL for the PnP connection, PFX path/password, user **object ID** (GUID), and output destination.

Start with a bounded live test:

```powershell
./Export-CopilotKnowledge.ps1 `
    -OutputRoot 'C:\CopilotExports\Test' `
    -MaxPages 2
```

A warning that pagination is unfinished is expected. For a full export, use a **new** destination and omit `-MaxPages`:

```powershell
./Export-CopilotKnowledge.ps1 `
    -OutputRoot 'C:\CopilotExports\FullExport'
```

### Resume an interrupted download

Run the same command with the same destination and user identity, then choose **Resume**. Saved pages and tenant/user state are checked before continuing. Older state formats may require reconstruction from their saved raw pages into a new output folder. Do not run concurrent exports into one folder.

### Reconstruct existing JSON pages

```powershell
./Export-CopilotKnowledge.ps1 `
    -SourceFolder 'C:\CopilotExports\PreviousExport\Raw' `
    -OutputRoot 'C:\CopilotExports\Reconstructed'
```

This makes no Graph calls. Use a fresh output directory; `-Force` in `-SourceFolder` mode deliberately replaces previously generated derivatives.

## Reading the archive

- **Raw:** Original JSON responses as returned by the Graph client.
- **Consolidated:** One record per interaction ID, retaining the first occurrence when IDs repeat. Raw pages preserve all occurrences; conflicts are reported.
- **Conversations:** Readable Markdown grouped by `sessionId`, not necessarily by topic. A session may span unrelated discussions.
- **Reports:** Interaction/session indexes, counts, duplicate information, and live-export state.

Some responses live in Adaptive Card attachments. Extraction is best-effort, and referenced documents or other attachments may not be included. **A reconstructed Markdown file is not a verified full transcript of the Copilot UI.**

## Use with Portable Topic Knowledge

The [Portable Topic Knowledge skill](https://github.com/sympmarc/marc-demos/tree/master/Portable%20Topic%20Knowledge) can use accessible reconstructed Markdown files to build a topic-focused archive with a knowledge summary and supporting evidence.

For example:

> Export everything we've discussed about Brownell Library.

When prompted, provide the OneDrive location of the reconstructed conversation folder. Review the generated package before moving it to another tenant or AI platform. Imported files remain documents, **not native chat history**.

## Security and limitations

- The API returns **available** interactions, not a guaranteed exhaustive history.
- The app permission is tenant-wide; restrict access and remove it when no longer needed.
- Exports may contain client, financial, medical, or other confidential data. Review before transfer.
- Keep raw JSON, Markdown, reports, and continuation state in a protected location; do not commit them to Git.
- Avoid simultaneous runs into the same output folder.
- An interrupted run can leave a partial CSV report; a successful rerun regenerates it.
- The script does not automatically transfer files or import conversations into another assistant.

## Validation and tests

A live two-page test retrieved **200 records** and reconstructed **44 sessions**. Processing an existing December 2026 export produced **29,142 records across 1,378 Markdown sessions** from **306 raw pages**, with no duplicate IDs. Synthetic automated tests covered pagination, resumption, deduplication, output isolation, and interruption recovery; the latest reported suite passed **118 checks**, including an opt-in scale test. These results do not establish complete historical coverage.

```powershell
./Test-ExportCopilotKnowledge.ps1
./Test-ExportCopilotKnowledge.ps1 -Scale
```

The tests use synthetic records and mocked Graph calls.

## Contributing

Issues and pull requests are welcome, particularly for structured-response extraction, reconstruction fidelity, and larger exports. **Never include real interaction records, credentials, certificates, or confidential data in a contribution.**

## References

- [Microsoft Graph: getAllEnterpriseInteractions](https://learn.microsoft.com/en-us/microsoft-365/copilot/extensibility/api/ai-services/interaction-export/aiinteractionhistory-getallenterpriseinteractions)
- [Microsoft Graph: aiInteraction](https://learn.microsoft.com/en-us/graph/api/resources/aiinteraction)
- [Microsoft Graph: aiInteractionAttachment](https://learn.microsoft.com/en-us/graph/api/resources/aiinteractionattachment)
- [PnP.PowerShell](https://pnp.github.io/powershell/)

## About

Created by **Marc D. Anderson**, Co-Founder and President of Sympraxis Consulting, for [The AI Knowledge Portability Problem](https://sympmarc.com/). The code and documentation were developed with assistance from Microsoft Copilot and GitHub Copilot, with Marc directing and testing the work.

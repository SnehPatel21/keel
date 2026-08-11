# Rebuilds every distributable Keel document from its single HTML source.
#
#   .\scripts\build-docs.ps1                 # all documents
#   .\scripts\build-docs.ps1 -Only Overview  # just one
#
# Each docs\*.html produces a matching .pdf and .docx, so editing a document
# once updates every format -- there is no second copy to forget.
#
# Requirements: Google Chrome or Edge (PDF) and Python 3 (Word). Neither needs
# any package installed; the Word writer emits OOXML directly.

param([string]$Only)

$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$docs = Join-Path $root 'docs'

$sources = Get-ChildItem (Join-Path $docs '*.html') | Sort-Object Name
if ($Only) { $sources = $sources | Where-Object { $_.Name -like "*$Only*" } }
if (-not $sources) { throw "No matching document source in $docs" }

function Find-Exe($candidates, $what) {
    foreach ($c in $candidates) {
        if (Test-Path $c) { return $c }
        $cmd = Get-Command $c -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
    }
    throw "Could not find $what. Looked for: $($candidates -join ', ')"
}

$chrome = Find-Exe @(
    "$env:ProgramFiles\Google\Chrome\Application\chrome.exe",
    "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe",
    "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe",
    'msedge.exe'
) 'Chrome or Edge (needed to render the PDF)'

$python = Find-Exe @('C:\Python312\python.exe', 'python.exe', 'py.exe') 'Python 3'

$built = @()
foreach ($src in $sources) {
    $pdf  = [IO.Path]::ChangeExtension($src.FullName, '.pdf')
    $docx = [IO.Path]::ChangeExtension($src.FullName, '.docx')
    Write-Host ("Building {0}" -f $src.BaseName) -ForegroundColor Cyan

    # A fresh profile per render: Chrome refuses --print-to-pdf against a
    # profile an interactive browser already holds open, and this script must
    # not depend on whether the user happens to be browsing.
    $prof = Join-Path ([IO.Path]::GetTempPath()) ("keel-pdf-" + [Guid]::NewGuid())
    if (Test-Path $pdf) { Remove-Item $pdf -Force }
    try {
        $args = @('--headless', '--disable-gpu', '--no-sandbox',
                  '--no-pdf-header-footer', "--user-data-dir=$prof",
                  "--print-to-pdf=$pdf",
                  ("file:///" + $src.FullName.Replace('\', '/')))
        Start-Process -FilePath $chrome -ArgumentList $args -NoNewWindow -Wait

        # On Windows the chrome.exe you launch hands off to a child and exits,
        # so -Wait returns before the PDF is on disk. Wait for the file to
        # appear AND for its size to stop growing; without the second check a
        # fast machine can validate a half-written PDF.
        $last = -1; $stable = 0; $waited = 0
        while ($waited -lt 90) {
            if (Test-Path $pdf) {
                $len = (Get-Item $pdf).Length
                if ($len -gt 0 -and $len -eq $last) {
                    $stable++
                    if ($stable -ge 3) { break }
                } else { $stable = 0 }
                $last = $len
            }
            Start-Sleep -Milliseconds 400
            $waited += 0.4
        }
        if (-not (Test-Path $pdf) -or (Get-Item $pdf).Length -eq 0) {
            throw "Chrome did not produce $pdf"
        }
    } finally {
        if (Test-Path $prof) {
            Remove-Item $prof -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    & $python (Join-Path $PSScriptRoot 'html2docx.py') $src.FullName $docx
    if ($LASTEXITCODE -ne 0) { throw "Word conversion failed for $($src.Name)" }

    # The converter is silently lossy if a document grows a structure it does
    # not recognise, so the build verifies the package rather than trusting it.
    & $python (Join-Path $PSScriptRoot 'check-docx.py') $docx $src.FullName
    if ($LASTEXITCODE -ne 0) { throw "Word package failed verification: $($src.Name)" }

    $built += $pdf, $docx
}

Write-Host ''
foreach ($f in $built) {
    $i = Get-Item $f
    '{0,-46} {1,7:N0} KB' -f $i.Name, ($i.Length / 1KB) | Write-Host
}
Write-Host ''
Write-Host ("{0} document(s) rebuilt." -f $sources.Count) -ForegroundColor Green

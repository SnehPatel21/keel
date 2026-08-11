# Rebuilds the distributable product specification from its single HTML source.
#
#   .\scripts\build-docs.ps1
#
# Produces docs\Keel-Product-Specification.pdf and .docx. Both come from the
# same docs\Keel-Product-Specification.html, so editing the spec once updates
# every format -- there is no second copy to forget.
#
# Requirements: Google Chrome (PDF) and Python 3 (Word). Neither needs any
# package installed; the Word writer emits OOXML directly.

$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$src  = Join-Path $root 'docs\Keel-Product-Specification.html'
$pdf  = Join-Path $root 'docs\Keel-Product-Specification.pdf'
$docx = Join-Path $root 'docs\Keel-Product-Specification.docx'

if (-not (Test-Path $src)) { throw "Specification source not found: $src" }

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

# --- PDF -------------------------------------------------------------------
# A fresh profile each run: Chrome refuses --print-to-pdf against a profile an
# interactive browser already holds open, and this script must not depend on
# whether the user happens to be browsing.
$profile = Join-Path ([IO.Path]::GetTempPath()) ("keel-pdf-" + [Guid]::NewGuid())
try {
    Write-Host 'Rendering PDF...' -ForegroundColor Cyan
    & $chrome --headless --disable-gpu --no-sandbox --no-pdf-header-footer `
              --user-data-dir="$profile" `
              --print-to-pdf="$pdf" ("file:///" + $src.Replace('\', '/'))
    if (-not (Test-Path $pdf)) { throw 'Chrome exited without writing a PDF.' }
} finally {
    if (Test-Path $profile) { Remove-Item $profile -Recurse -Force -ErrorAction SilentlyContinue }
}

# --- Word ------------------------------------------------------------------
Write-Host 'Rendering Word document...' -ForegroundColor Cyan
& $python (Join-Path $PSScriptRoot 'html2docx.py') $src $docx
if ($LASTEXITCODE -ne 0) { throw 'Word conversion failed.' }

# The converter is silently lossy if the HTML grows a structure it does not
# handle, so the build verifies the package rather than trusting it.
Write-Host 'Verifying Word package...' -ForegroundColor Cyan
& $python (Join-Path $PSScriptRoot 'check-docx.py') $docx $src
if ($LASTEXITCODE -ne 0) { throw 'Word package failed verification.' }

Write-Host ''
foreach ($f in @($pdf, $docx)) {
    $i = Get-Item $f
    '{0,-42} {1,8:N0} KB' -f $i.Name, ($i.Length / 1KB) | Write-Host
}
Write-Host ''
Write-Host 'Documents rebuilt.' -ForegroundColor Green

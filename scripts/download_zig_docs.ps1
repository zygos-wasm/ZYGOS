$ErrorActionPreference = 'Stop'

$docsDir = Join-Path $PSScriptRoot "..\docs"
if (-not (Test-Path $docsDir)) {
    New-Item -ItemType Directory -Path $docsDir | Out-Null
}

function Convert-HtmlToMarkdown([string]$raw) {
    $text = [System.Text.RegularExpressions.Regex]::Replace($raw, '(?s)<script.*?</script>', '')
    $text = [System.Text.RegularExpressions.Regex]::Replace($text, '(?s)<style.*?</style>', '')
    $text = [System.Text.RegularExpressions.Regex]::Replace($text, '(?s)<h1[^>]*>(.*?)</h1>', "# `$1`n`n")
    $text = [System.Text.RegularExpressions.Regex]::Replace($text, '(?s)<h2[^>]*>(.*?)</h2>', "## `$1`n`n")
    $text = [System.Text.RegularExpressions.Regex]::Replace($text, '(?s)<h3[^>]*>(.*?)</h3>', "### `$1`n`n")
    $text = [System.Text.RegularExpressions.Regex]::Replace($text, '(?s)<h4[^>]*>(.*?)</h4>', "#### `$1`n`n")
    $text = [System.Text.RegularExpressions.Regex]::Replace($text, '(?s)<pre[^>]*><code[^>]*>(.*?)</code></pre>', "````zig`n`$1`n````")
    $text = [System.Text.RegularExpressions.Regex]::Replace($text, '(?s)<pre[^>]*>(.*?)</pre>', "````text`n`$1`n````")
    $text = [System.Text.RegularExpressions.Regex]::Replace($text, '(?s)<code[^>]*>(.*?)</code>', "``$1``")
    $text = [System.Text.RegularExpressions.Regex]::Replace($text, '(?s)<li[^>]*>(.*?)</li>', "* `$1`n")
    $text = [System.Text.RegularExpressions.Regex]::Replace($text, '(?s)<p[^>]*>(.*?)</p>', "`$1`n`n")
    $text = [System.Text.RegularExpressions.Regex]::Replace($text, '(?s)<br\s*/?>', "`n")
    $text = [System.Text.RegularExpressions.Regex]::Replace($text, '<[^>]+>', '')
    $text = [System.Net.WebUtility]::HtmlDecode($text)
    $text = [System.Text.RegularExpressions.Regex]::Replace($text, '\n{3,}', "`n`n")
    return $text.Trim()
}

$versions = @(
    @{ Ver = '0.17.1'; Url = 'https://ziglang.org/download/0.17.1/release-notes.html' },
    @{ Ver = '0.17.0'; Url = 'https://ziglang.org/download/0.17.0/release-notes.html' },
    @{ Ver = '0.16.0'; Url = 'https://ziglang.org/download/0.16.0/release-notes.html' }
)

foreach ($v in $versions) {
    $fHtml = Join-Path $docsDir "zig_$($v.Ver -replace '\.','_')_release_notes.html"
    $fMd = Join-Path $docsDir "zig_$($v.Ver -replace '\.','_')_release_notes.md"
    Write-Host "Fetching $($v.Ver) from $($v.Url)..."
    Invoke-WebRequest -Uri $v.Url -OutFile $fHtml -TimeoutSec 30
    $raw = Get-Content -Path $fHtml -Raw -Encoding utf8
    $md = Convert-HtmlToMarkdown -raw $raw
    Set-Content -Path $fMd -Value $md -Encoding utf8
    Write-Host "Done: $($v.Ver) -> HTML ($((Get-Item $fHtml).Length) bytes), MD ($((Get-Item $fMd).Length) bytes)"
}
